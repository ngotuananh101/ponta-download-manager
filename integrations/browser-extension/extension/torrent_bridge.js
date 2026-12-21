const TORRENT_ROW_LIMIT = 64;
const TORRENT_ACTION_LIMIT = 128;
const TORRENT_OFFER_TTL_MS = 120000;
const TORRENT_UNKNOWN = 'torrent-outcome-unknown';
const TORRENT_MISSING = 'torrent-link-unavailable';
const TORRENT_REPLY_CODES = new Set([
  'torrent-busy', 'torrent-not-ready', 'torrent-unavailable',
  'torrent-upgrade-required', 'invalid-params', TORRENT_UNKNOWN,
]);

function isTorrentMagnet(value) {
  if (typeof value !== 'string' || value.length > 16384 || !/^magnet:\?/i.test(value) ||
      /[\x00-\x20\x7f-\x9f#]/.test(value) || new TextEncoder().encode(value).length > 16384) return false;
  try {
    return new URL(value).searchParams.getAll('xt').some((xt) =>
      /^urn:btih:(?:[\da-f]{40}|[a-z2-7]{32})$/i.test(xt));
  } catch {
    return false;
  }
}

function createTorrentBridge(chromeApi, {host, timers, activeTab}) {
  const tabs = new Map();
  let view = 0;
  const nonce = () => crypto.randomUUID().replaceAll('-', '');
  const failure = (code) => ({ok: false, code});
  const empty = () => ({items: []});
  const consumeError = () => chromeApi.runtime.lastError;
  const changed = () => chromeApi.runtime.sendMessage?.({type: 'torrent.changed'}, consumeError);
  const changeView = () => { view++; changed(); };
  const invalidate = (id, pending) => {
    const previous = tabs.get(id);
    if (pending) tabs.set(id, {pending: true});
    else tabs.delete(id);
    previous?.finishScan?.(empty());
    if (previous?.rows?.size || previous?.pending) changed();
  };

  function setup() {
    const nav = chromeApi.webNavigation;
    const watch = (event, pending) => nav?.[event]?.addListener(({tabId, frameId}) => {
      if (frameId === 0 && tabId >= 0) invalidate(tabId, pending);
    });
    watch('onBeforeNavigate', true);
    watch('onCommitted', false);
    watch('onErrorOccurred', false);
    watch('onHistoryStateUpdated', false);
    watch('onReferenceFragmentUpdated', false);
    chromeApi.tabs?.onReplaced?.addListener((_, oldId) => invalidate(oldId, false));
    chromeApi.tabs?.onActivated?.addListener(changeView);
    chromeApi.windows?.onFocusChanged?.addListener(changeView);
  }

  function visibleMagnets(magnets) {
    const present = new Set();
    // Bound both the processed message and the retained distinct rows.
    for (const magnet of magnets.slice(0, TORRENT_ACTION_LIMIT)) {
      if (isTorrentMagnet(magnet)) present.add(magnet);
      if (present.size === TORRENT_ROW_LIMIT) break;
    }
    return present;
  }

  function readRows(state, magnets) {
    const present = visibleMagnets(magnets);
    for (const [magnet, row] of state.rows) {
      row.visible = present.has(magnet);
      if (!row.visible && !row.request && !row.accepted && !row.uncertain) state.rows.delete(magnet);
    }
    const items = [];
    for (const magnet of present) {
      let row = state.rows.get(magnet);
      if (!row) {
        if (state.rows.size >= TORRENT_ACTION_LIMIT) continue;
        row = {token: nonce(), visible: true};
        state.rows.set(magnet, row);
      }
      // Do not regenerate an accepted action during a rescan of this document.
      if (!row.accepted) items.push({token: row.token, name: `Torrent link ${items.length + 1}`});
    }
    return {items};
  }

  function scan(tabId, state) {
    if (state.scan) return state.scan;
    // Only the direct response to this frame-targeted challenge can carry data.
    // Navigation fences reject replies from departed documents even on browsers
    // without documentId, and even if the new document has the same URL.
    const scan = new Promise((resolve) => {
      const finish = (value) => {
        if (state.finishScan !== finish) return;
        timers.clearTimeout(timer);
        state.finishScan = null;
        state.scan = null;
        resolve(value);
      };
      state.finishScan = finish;
      const timer = timers.setTimeout(() => finish(empty()), 2000);
      try {
        chromeApi.tabs.sendMessage(tabId, {type: 'torrent.scan', generation: state.generation}, {frameId: 0}, (reply) => {
          const error = consumeError();
          if (state.finishScan !== finish) return;
          if (error || tabs.get(tabId) !== state || reply?.type !== 'torrent.discovered' ||
              state.generation !== reply.generation || !Array.isArray(reply.magnets)) return finish(empty());
          finish(readRows(state, reply.magnets));
        });
      } catch {
        finish(empty());
      }
    });
    // A callback-based browser wrapper can reply synchronously.
    if (state.finishScan) state.scan = scan;
    return scan;
  }

  async function list() {
    if (!chromeApi.tabs?.sendMessage) return empty();
    const expectedView = view;
    const tab = await activeTab();
    if (view !== expectedView || !Number.isInteger(tab?.id) || tab.incognito) return empty();
    let state = tabs.get(tab.id);
    if (state?.pending) return empty();
    if (!state) {
      state = {generation: nonce(), rows: new Map()};
      tabs.set(tab.id, state);
    }
    const result = await scan(tab.id, state);
    return view === expectedView && tabs.get(tab.id) === state ? result : empty();
  }

  function sendOffer(magnet, id) {
    return new Promise((resolve) => {
      let port, posted = false, settled = false;
      const finish = (result) => {
        if (settled) return;
        settled = true;
        timers.clearTimeout(timer);
        try { port?.disconnect(); } catch { /* Already disconnected. */ }
        resolve(result);
      };
      const transportError = () => finish(failure(posted ? TORRENT_UNKNOWN : 'torrent-unavailable'));
      const timer = timers.setTimeout(transportError, 20000);
      try {
        port = chromeApi.runtime.connectNative(host);
        port.onDisconnect.addListener(() => { consumeError(); transportError(); });
        port.onMessage.addListener((reply) => {
          if (settled || reply?.id !== id) return;
          if (reply.ok === true) return finish({ok: true});
          const code = reply.code === 'invalid-message' ? 'torrent-upgrade-required' : reply.code;
          finish(failure(TORRENT_REPLY_CODES.has(code) ? code : TORRENT_UNKNOWN));
        });
        posted = true;
        port.postMessage({type: 'torrent.offer', id, magnet});
      } catch {
        transportError();
      }
    });
  }

  const offerId = (time) => `t1:${time}:${nonce()}`;
  async function open(token) {
    if (typeof token !== 'string' || !/^[\da-f]{32}$/.test(token)) return failure(TORRENT_MISSING);
    const expectedView = view;
    const tab = await activeTab();
    if (view !== expectedView || tab?.incognito) return failure(TORRENT_MISSING);
    const state = tabs.get(tab?.id);
    for (const [magnet, row] of state?.rows ?? []) {
      if (row.token !== token || !row.visible || row.accepted) continue;
      if (row.uncertain) return failure(TORRENT_UNKNOWN);
      if (row.request) return row.request;
      const now = Date.now();
      row.expiresAt ??= now + TORRENT_OFFER_TTL_MS;
      if (now >= row.expiresAt) return failure(TORRENT_MISSING);
      row.id ??= offerId(now);
      row.request = sendOffer(magnet, row.id).then((result) => {
        row.request = null;
        row.accepted = result.ok;
        // Native host can reconcile a lost IPC acknowledgment with its pinned
        // client. After losing that host, JS cannot prove desktop identity.
        row.uncertain = result.code === TORRENT_UNKNOWN;
        return result;
      });
      return row.request;
    }
    return failure(TORRENT_MISSING);
  }

  function hint(message, sender) {
    const state = tabs.get(sender?.tab?.id);
    if (state?.generation && sender.frameId === 0 && !sender.tab.incognito &&
        state.generation === message.generation) changed();
  }

  return {setup, list, open, hint, removeTab: (id) => invalidate(id, false),
    contextOpen: (magnet) => isTorrentMagnet(magnet)
      ? sendOffer(magnet, offerId(Date.now())) : Promise.resolve(failure('invalid-params'))};
}

if (typeof module !== 'undefined' && module.exports) module.exports = {createTorrentBridge};
else globalThis.createTorrentBridge = createTorrentBridge;
