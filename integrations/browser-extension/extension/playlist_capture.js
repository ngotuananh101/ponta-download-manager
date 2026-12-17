const playlistClassifier = typeof module !== 'undefined' && module.exports
  ? require('./network_playlist.js') : globalThis;
const PLAYLIST_PERMISSIONS = ['webRequest', 'webNavigation'];
const CAPTURE_SETTING = 'pdmPlaylistCaptureEnabled';
const PLAYLIST_KEY_PREFIX = 'pdmPlaylists:';
const PLAYLIST_TTL_MS = 600000;
const TICKET_TTL_MS = 60000;
const MAX_PENDING_OBSERVATIONS = 128;

function createPlaylistCapture(chromeApi, {now = Date.now, onChange = () => {}} = {}) {
  const store = chromeApi.storage?.session;
  const preferences = chromeApi.storage?.local;
  const memory = new Map();
  const tickets = new Map();
  let queue = Promise.resolve();
  let generation = 0;
  let wired = false;
  let enabled;
  let ready = Promise.resolve();
  let pendingObservations = 0;
  const pendingRequests = new Set();
  const tabVersions = new Map();

  function guard(tabId) {
    const current = generation;
    let version = tabVersions.get(tabId);
    if (!version) {
      version = {};
      tabVersions.set(tabId, version);
    }
    return () => current === generation && tabVersions.get(tabId) === version;
  }

  function call(owner, method, ...args) {
    return new Promise((resolve, reject) => {
      owner[method](...args, (value) => {
        if (chromeApi.runtime?.lastError) reject(new Error('Browser API unavailable'));
        else resolve(value);
      });
    });
  }

  // Background events and storage callbacks can interleave. Keep navigation,
  // observation and revocation in their original order, including writes.
  function serialize(work) {
    const result = queue.then(work);
    queue = result.catch(() => {});
    return result;
  }
  function gated(work) {
    const current = generation;
    return serialize(async () => {
      if (current !== generation || !await status() || current !== generation) return;
      return work();
    }).catch(() => undefined);
  }

  function observe(work) {
    pendingObservations++;
    void gated(work).finally(() => pendingObservations--);
  }

  async function status() {
    await ready;
    if (!enabled || !wired || !chromeApi.permissions?.contains) return false;
    try {
      const granted = await call(chromeApi.permissions, 'contains', {permissions: PLAYLIST_PERMISSIONS});
      return enabled && granted;
    } catch {
      return false;
    }
  }
  const keyFor = (tabId) => PLAYLIST_KEY_PREFIX + tabId;
  async function read(tabId) {
    const key = keyFor(tabId);
    return store ? (await call(store, 'get', key))[key] : memory.get(key);
  }
  async function write(tabId, value) {
    const key = keyFor(tabId);
    if (store) await call(store, 'set', {[key]: value});
    else memory.set(key, value);
  }
  async function deletePage(tabId) {
    // Keep request ownership across redirects; the next page has a new epoch.
    const key = keyFor(tabId);
    if (store) await call(store, 'remove', key);
    else memory.delete(key);
  }
  function removeTab(tabId) {
    tabVersions.delete(tabId);
    return serialize(() => deletePage(tabId)).then(onChange).catch(() => {});
  }
  function invalidateAll() {
    generation++;
    tabVersions.clear();
  }
  async function discardAll() {
    tickets.clear();
    memory.clear();
    if (store) {
      const values = await call(store, 'get', null);
      const keys = Object.keys(values).filter((key) => key.startsWith(PLAYLIST_KEY_PREFIX));
      if (keys.length) await call(store, 'remove', keys);
    }
  }
  function clear() {
    invalidateAll();
    return serialize(discardAll).then(onChange);
  }
  function setEnabled(next) {
    return serialize(async () => {
      if (!preferences || !wired) throw new Error('Playlist capture unavailable');
      await ready;
      // Do not expose leftover candidates if opt-out cleanup failed earlier.
      if (next && !enabled) await discardAll();
      await call(preferences, 'set', {[CAPTURE_SETTING]: next});
      enabled = next;
      invalidateAll();
      if (!next) await discardAll().catch(() => {});
    }).finally(onChange).then(status);
  }

  const top = (d) => d.tabId >= 0 && d.frameId === 0;
  const active = (d) => d.documentLifecycle == null || d.documentLifecycle === 'active';
  const web = (url) => typeof url === 'string' && /^https?:\/\//i.test(url);
  const fresh = (items) => items.filter((item) => now() - item.lastSeenAt < PLAYLIST_TTL_MS);

  function invalidate(d) {
    if (top(d) && active(d)) void removeTab(d.tabId);
  }
  function navigate(d, sameDocument = false) {
    if (!top(d) || !active(d)) return;
    tabVersions.delete(d.tabId);
    if (!sameDocument || !web(d.url)) void removeTab(d.tabId);
    if (!web(d.url)) return;
    void gated(async () => {
      if (sameDocument) {
        const page = await read(d.tabId);
        if (!page || d.documentId !== page.documentId || d.timeStamp < page.timeStamp) return;
      } else {
        const tab = await call(chromeApi.tabs, 'get', d.tabId);
        if (tab?.incognito !== false) return;
      }
      await write(d.tabId, {
        epoch: crypto.randomUUID(), timeStamp: d.timeStamp,
        // Chromium carries a document ID; Firefox uses documentUrl.
        documentId: d.documentId, documentUrl: d.documentId == null ? d.url : undefined,
        items: [],
      });
      if (sameDocument) onChange();
    });
  }

  function attributable(d, page) {
    if (!page || !active(d)) return false;
    if (!Number.isFinite(d.timeStamp) || !Number.isFinite(page.timeStamp) || d.timeStamp < page.timeStamp) return false;
    return page.documentId != null ? d.documentId === page.documentId
      : web(d.documentUrl) && d.documentUrl === page.documentUrl;
  }
  function beforeRequest(d) {
    if (enabled === false || !top(d) || !active(d) || d.type === 'main_frame' || d.method !== 'GET' ||
        (d.documentId == null && !web(d.documentUrl))) return;
    if (tickets.has(d.requestId) || pendingRequests.has(d.requestId) ||
        pendingObservations >= MAX_PENDING_OBSERVATIONS) return;
    pendingRequests.add(d.requestId);
    pendingObservations++;
    void gated(async () => {
      const page = await read(d.tabId);
      for (const [id, ticket] of tickets) {
        if (now() - ticket.createdAt >= TICKET_TTL_MS) tickets.delete(id);
      }
      if (tickets.size >= 1024) tickets.delete(tickets.keys().next().value);
      tickets.set(d.requestId, {tabId: d.tabId, createdAt: now(),
        epoch: attributable(d, page) ? page.epoch : null});
    }).finally(() => {
      pendingRequests.delete(d.requestId);
      pendingObservations--;
    });
  }
  function headers(d) {
    if (enabled === false || !top(d) || !active(d)) return;
    // Never put raw headers in the queue; only carry a classified candidate.
    const candidate = playlistClassifier.classifyPlaylistResponse(d);
    if (!candidate) return;
    const {requestId, tabId, documentId, documentUrl, timeStamp} = d;
    if (pendingObservations >= MAX_PENDING_OBSERVATIONS ||
        (!pendingRequests.has(requestId) && !tickets.has(requestId))) return;
    observe(async () => {
      const ticket = tickets.get(requestId);
      if (!ticket || ticket.tabId !== tabId || now() - ticket.createdAt >= TICKET_TTL_MS) return;
      const page = await read(tabId);
      if (page?.epoch !== ticket.epoch || !attributable({documentId, documentUrl, timeStamp}, page)) return;
      const items = fresh(page.items);
      const old = items.find(({url}) => url === candidate.url);
      await write(tabId, {...page, items: [
        {...candidate, id: old?.id ?? crypto.randomUUID(), lastSeenAt: now()},
        ...items.filter(({url}) => url !== candidate.url),
      ].slice(0, 20)});
    });
  }

  function wire() {
    if (wired) return;
    const nav = chromeApi.webNavigation;
    const request = chromeApi.webRequest;
    if (!nav?.onCommitted || !request?.onHeadersReceived || !chromeApi.tabs?.get) return;
    // Match existing browser requests on HTTP(S); this filter does not send requests or downgrade HTTPS.
    const filter = {urls: ['http://*/*', 'https://*/*']};
    const forget = ({requestId}) => {
      if (pendingRequests.has(requestId) || tickets.has(requestId)) {
        void serialize(() => tickets.delete(requestId));
      }
    };
    nav.onBeforeNavigate.addListener(invalidate);
    nav.onCommitted.addListener((d) => navigate(d));
    nav.onHistoryStateUpdated.addListener((d) => navigate(d, true));
    nav.onReferenceFragmentUpdated.addListener((d) => navigate(d, true));
    nav.onErrorOccurred.addListener(invalidate);
    request.onBeforeRequest.addListener(beforeRequest, filter);
    request.onHeadersReceived.addListener(headers, filter, ['responseHeaders']);
    request.onCompleted.addListener(forget, filter);
    request.onErrorOccurred.addListener(forget, filter);
    wired = true;
  }
  function setup() {
    if (!chromeApi.permissions?.contains) return;
    wire(); // Register synchronously so a cold worker receives the first navigation.
    ready = (async () => {
      try {
        enabled = !!preferences && (await call(preferences, 'get', CAPTURE_SETTING))[CAPTURE_SETTING] !== false;
      } catch {
        enabled = false;
      }
    })();
    chromeApi.tabs?.onRemoved?.addListener(removeTab);
    chromeApi.tabs?.onReplaced?.addListener((added, removed) => {
      void removeTab(removed);
      void removeTab(added);
    });
    chromeApi.permissions.onAdded?.addListener(wire);
    chromeApi.permissions.onRemoved?.addListener(({permissions}) => {
      if (permissions?.some((name) => PLAYLIST_PERMISSIONS.includes(name))) void clear().catch(() => {});
    });
    // Discard stale state before handling queued events if capture was disabled.
    const current = generation;
    void serialize(async () => {
      if (!await status() && generation === current) await discardAll();
    }).catch(() => {});
  }
  async function list(tabId) {
    const current = guard(tabId);
    const items = await gated(async () => {
      const page = await read(tabId);
      if (!page || !current()) return [];
      const items = fresh(page.items);
      if (items.length !== page.items.length) await write(tabId, {...page, items});
      return items;
    });
    return current() ? (items ?? []).map((item) => ({...item,
      expiresAt: item.lastSeenAt + PLAYLIST_TTL_MS})) : [];
  }
  return {setup, status, setEnabled, list, guard};
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {createPlaylistCapture};
}
