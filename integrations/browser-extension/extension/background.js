// PDM browser extension (MV3 service worker).
// Adds a "Download with PDM" context-menu entry and forwards the
// click to the native host, which talks to the running engine.
// All chrome.* access goes through `chromeApi` so tests can
// substitute a fake.

if (typeof importScripts === 'function') {
  importScripts('network_playlist.js', 'playlist_capture.js', 'torrent_bridge.js');
}
const playlistCaptureHelpers = typeof module !== 'undefined' && module.exports
  ? require('./playlist_capture.js') : globalThis;
const torrentBridgeHelpers = typeof module !== 'undefined' && module.exports
  ? require('./torrent_bridge.js') : globalThis;
let playlistCapture;
let activeViewVersion = 0;
// Detected playlists can be downloaded only by selecting a current candidate.
const PLAYLIST_DOWNLOADS_ENABLED_BY_DEFAULT = true;
let playlistDownloadsEnabled = PLAYLIST_DOWNLOADS_ENABLED_BY_DEFAULT;
const STREAM_UPGRADE_MESSAGE = 'Update PDM and its browser host to download detected streams.';

const HOST_NAME = 'com.ponta.pdm';

// Interception is on by default; the popup flips it in storage.
// It starts off until the stored value has loaded: right after a
// cold start the storage callback has not run yet, and intercepting
// in that window would ignore a user who turned it off.
let interceptEnabled = false;
let interceptLoaded = false;
let excludedSites = [];
let exclusionWrites = Promise.resolve();
let pendingEdits = {};
let migrated = false;
let syncRunning = false;
let retrySync = false;
let syncOffline = false;

// Persist hostnames only, never paths, query strings or credentials from pasted URLs.
function siteHostname(input) {
  if (typeof input !== 'string') return null;
  const text = input.trim();
  if (!text || /[\\\r\n\t]/.test(text)) return null;
  const isUrl = /^https?:\/\//i.test(text);
  if (!isUrl && /[/?#]/.test(text)) return null;
  const address = isUrl ? text : `https://${text}`;
  const authority = address.split('/')[2].split(/[?#]/)[0];
  if (!authority || /[@%*]/.test(authority)) return null;
  try {
    const host = new URL(address).hostname.replace(/\.$/, '');
    if (host.startsWith('[')) return host; // URL already validated the IPv6 literal.
    if (host.length > 253 || !host.split('.').every((label) =>
      /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return null;
    return host;
  } catch {
    return null;
  }
}

function downloadHosts(item) {
  const hosts = [];
  for (const value of [item.url, item.finalUrl, item.referrer]) {
    if (!value) continue;
    try {
      const url = new URL(value);
      if (url.protocol === 'http:' || url.protocol === 'https:') {
        hosts.push(url.hostname.replace(/\.$/, ''));
      }
    } catch {
      // A missing or malformed referrer must not hide a valid download host.
    }
  }
  return hosts;
}

function isExcluded(hosts) {
  return hosts.some((host) => excludedSites.some((site) =>
    host === site || host.endsWith(`.${site}`)));
}

// Media found on each tab, by tab id. Filled by content scripts,
// cleared when a tab closes or navigates.
//
// It lives in chrome.storage.session, not an in-memory Map: an MV3
// service worker is evicted when idle, and a Map would lose every
// tab's media with it. The Map below is only a fallback for browsers
// without storage.session (older Firefox); the session store is the
// source of truth whenever it exists.
const MEDIA_KEY = 'mediaByTab';
const mediaByTab = new Map();

function mediaStore(chromeApi) {
  return chromeApi.storage?.session ?? null;
}

function getMediaForTab(chromeApi, tabId, callback) {
  const store = mediaStore(chromeApi);
  if (store == null) {
    callback(mediaByTab.get(tabId) || []);
    return;
  }
  store.get({[MEDIA_KEY]: {}}, (items) => {
    const byTab = items?.[MEDIA_KEY] || {};
    callback(byTab[tabId] || []);
  });
}

function notifyMediaChanged(chromeApi) {
  chromeApi.runtime.sendMessage?.({type: 'media.changed'}, () => consumeLastError(chromeApi));
}

function setMediaForTab(chromeApi, tabId, items) {
  const store = mediaStore(chromeApi);
  if (store == null) {
    mediaByTab.set(tabId, items);
    notifyMediaChanged(chromeApi);
    return;
  }
  store.get({[MEDIA_KEY]: {}}, (stored) => {
    const byTab = {...stored?.[MEDIA_KEY]};
    byTab[tabId] = items;
    store.set({[MEDIA_KEY]: byTab}, () => notifyMediaChanged(chromeApi));
  });
}

function clearMediaForTab(chromeApi, tabId, onCleared = () => {}) {
  const store = mediaStore(chromeApi);
  if (store == null) {
    mediaByTab.delete(tabId);
    onCleared();
    return;
  }
  store.get({[MEDIA_KEY]: {}}, (stored) => {
    if (consumeLastError(chromeApi)) return;
    const byTab = {...stored?.[MEDIA_KEY]};
    if (!(tabId in byTab)) {
      onCleared();
      return;
    }
    delete byTab[tabId];
    store.set({[MEDIA_KEY]: byTab}, () => {
      if (!consumeLastError(chromeApi)) onCleared();
    });
  });
}

// Downloads we have decided to intercept, by download id. The entry
// holds the browser's deferred suggest callback (two-stage browsers)
// and the handoff state. The browser download is paused in onCreated
// and is only cancelled and erased once PDM accepts the handoff; on a
// confirmed rejection it is resumed and its Save As dialog is released.
const pendingIntercept = new Map();
const HANDOFF_KEY_PREFIX = 'pdmHandoff:';

function saveHandoff(chromeApi, entry, callback = () => {}) {
  const store = mediaStore(chromeApi);
  if (!store) return callback(true);
  const key = HANDOFF_KEY_PREFIX + entry.id;
  try {
    store.set({[key]: {handoffId: entry.handoffId, pauseOwned: entry.pauseOwned}},
      () => callback(!consumeLastError(chromeApi)));
  } catch {
    callback(false);
  }
}

function forgetHandoff(chromeApi, entry) {
  const store = mediaStore(chromeApi);
  if (!store || !entry.recording) return;
  const key = HANDOFF_KEY_PREFIX + entry.id;
  try {
    if (store.remove) store.remove(key, () => consumeLastError(chromeApi));
    else store.set({[key]: null}, () => consumeLastError(chromeApi));
  } catch {
    // A stale receipt can be reconciled on the next worker start.
  }
}

function recoverHandoffs(chromeApi) {
  const store = mediaStore(chromeApi);
  if (!store || !chromeApi.downloads) return;
  store.get(null, (values) => {
    if (consumeLastError(chromeApi)) return;
    for (const [key, saved] of Object.entries(values || {})) {
      if (!key.startsWith(HANDOFF_KEY_PREFIX) || !saved?.handoffId) continue;
      const id = Number(key.slice(HANDOFF_KEY_PREFIX.length));
      if (!Number.isSafeInteger(id) || pendingIntercept.has(id)) continue;
      const entry = {id, handoffId: saved.handoffId, pauseOwned: saved.pauseOwned === true,
        recording: true};
      pendingIntercept.set(id, entry);
      reconcileHandoff(chromeApi, entry);
    }
  });
}

// How long a send may go unanswered. It covers both windows: the
// hold between onCreated and Chrome's filename stage (a Chromium
// download can miss that event, for example when it was already
// paused), and PDM's answer to the create request, which may first
// auto-launch the app.
const HANDOFF_TIMEOUT_MS = 60000;

const defaultTimers = {
  // unref keeps a pending send timeout from holding a Node test
  // process open; browsers return a number, where this is a no-op.
  setTimeout: (fn, ms) => {
    const handle = setTimeout(fn, ms);
    if (handle && typeof handle.unref === 'function') {
      handle.unref();
    }
    return handle;
  },
  clearTimeout: (handle) => clearTimeout(handle),
};

// Injected timer functions, so tests can drive the handoff timeout
// without waiting. Reset on every setupExtension.
let handoffTimers = defaultTimers;

// Reads and thereby consumes chrome.runtime.lastError. Chrome logs an
// unchecked lastError, and a failed downloads call leaves the browser
// download in a state the caller must not assume. Returns it so
// callers can tell success from failure.
function consumeLastError(chromeApi) {
  const error = chromeApi.runtime?.lastError;
  return error || null;
}

function fileNameFromUrl(url) {
  try {
    const segments = new URL(url).pathname.split('/');
    for (let index = segments.length - 1; index >= 0; index--) {
      if (segments[index]) return segments[index];
    }
  } catch {
    return undefined;
  }
  return undefined;
}

// Only http(s) can be handed to PDM. blob: and data: URLs live only
// in the browser's memory, so the browser keeps downloading those.
function isInterceptableUrl(url) {
  return (
    typeof url === 'string' &&
    (url.startsWith('http://') || url.startsWith('https://'))
  );
}

// A browser filename may carry a directory; only keep the last segment.
function browserFileName(item) {
  return item.filename?.split('/').pop().split('\\').pop() || undefined;
}

function fileNameFromDownloadItem(item) {
  return browserFileName(item) ?? fileNameFromUrl(item.url);
}

function randomId() {
  return crypto.randomUUID();
}

function showError(chromeApi, message) {
  chromeApi.notifications.create({
    type: 'basic',
    iconUrl: 'icons/icon48.png',
    title: 'PDM download failed',
    message,
  });
}

function streamDownloadMessage(id, url, {streamKind, height, title}) {
  const message = {type: 'stream.download', id, url, streamKind};
  if (height !== undefined) message.height = height;
  if (title) message.title = title;
  return message;
}

// Sends one download to PDM through the native host. Shared by the
// context menu, the download interceptor, and the yt-dlp format picker.
// `referrer` is the page the download came from, when known. The cookies
// the browser would send for the URL go along too, so login-walled
// downloads work; public links are unaffected. Both are omitted when
// absent. `ytDlpFormat` forces the yt-dlp branch for the download and is
// omitted for ordinary downloads.
function sendDownload(
  chromeApi,
  url,
  fileName,
  referrer,
  ytDlpFormat,
  onResult,
  options,
) {
  const clock = options?.timers || handoffTimers;
  const timeoutMessage =
    options?.timeoutMessage ||
    'PDM did not respond in time — the download was not added';
  const id = options?.id || randomId();
  const resolving = options?.type === 'handoff.resolve';
  const directStream = options?.type === 'stream.download';
  const unconfirmedStream = {ok: false, code: 'stream-outcome-unknown',
    message: 'PDM did not confirm whether the stream was added.'};
  const helloId = options?.type === 'handoff.create' ? randomId() : null;
  let ready = helloId === null;
  let port;
  let settled = false;
  let posted = false;
  // Every send is bounded, not only the intercepted handoff: a caller
  // waiting on popup/context actions must not wait forever for a host
  // that never answers.
  let timer = clock.setTimeout(() => {
    timer = null;
    finish(directStream ? unconfirmedStream : {
      ok: false,
      code: 'timeout',
      message: timeoutMessage,
    });
  }, HANDOFF_TIMEOUT_MS);
  function closePort() {
    if (!port) {
      return;
    }
    try {
      port.onMessage.removeListener(onMessage);
      port.onDisconnect.removeListener(onDisconnect);
      port.disconnect();
    } catch {
      // A port that already vanished needs no cleanup; the result is
      // settled and nothing else runs.
    }
  }
  function finish(result) {
    if (settled) {
      return;
    }
    settled = true;
    clock.clearTimeout(timer);
    timer = null;
    closePort();
    if (result.ok) retryPendingExclusions(chromeApi);
    if (options?.quiet) {
      onResult({...result, posted});
      return;
    }
    if (result.ok) {
      chromeApi.notifications.create({
        type: 'basic',
        iconUrl: 'icons/icon48.png',
        title: 'Download added',
        message: fileName ? `${fileName} — download started` : 'Download started',
      });
    } else if (!directStream || result.code !== 'stream-outcome-unknown') {
      showError(chromeApi, result.message || 'Download failed');
    }
    if (onResult) {
      onResult(result);
    }
  }
  function streamFailure(reply) {
    if (['stream-outcome-unknown', 'timeout', 'connection-closed'].includes(reply.code)) return unconfirmedStream;
    const upgrade = ['invalid-message', 'stream-upgrade-required'].includes(reply.code) ||
      (reply.code === 'invalid-params' && options.title);
    return {ok: false, code: upgrade ? 'stream-upgrade-required' : 'stream-download-failed',
      message: upgrade ? STREAM_UPGRADE_MESSAGE : 'PDM could not add the stream.'};
  }
  function onMessage(reply) {
    if (!reply || settled) return;
    if (!ready) {
      if (reply.id !== helloId) return;
      if (!reply.ok) {
        finish({ok: false, code: reply.code, message: reply.message || 'Update the PDM native host'});
        return;
      }
      ready = true;
      sendWithCookies();
      return;
    }
    if (reply.id !== id) return;
    if (reply.ok) finish({ok: true, downloadId: reply.downloadId});
    else if (directStream) finish(streamFailure(reply));
    else finish({ok: false, code: reply.code, message: reply.message || 'Download failed'});
  }
  function onDisconnect() {
    if (settled) {
      return;
    }
    const error = consumeLastError(chromeApi);
    finish(directStream && posted ? unconfirmedStream : {
      ok: false,
      code: 'connection-closed',
      message: error
        ? 'PDM native host is not installed — run install.sh'
        : 'Connection to PDM closed',
    });
  }
  try {
    port = chromeApi.runtime.connectNative(HOST_NAME);
  } catch {
    finish({
      ok: false,
      code: 'native-host-missing',
      message: 'PDM native host is not installed — run install.sh',
    });
    return {close: () => {}};
  }
  port.onMessage.addListener(onMessage);
  port.onDisconnect.addListener(onDisconnect);
  function post(cookie) {
    if (settled) {
      return;
    }
    const message = directStream
      ? streamDownloadMessage(id, url, options)
      : {type: options?.type || 'download.create', id};
    if (!directStream) {
      if (!resolving) Object.assign(message, {url, fileName});
      if (cookie) message.cookie = cookie;
      if (referrer) message.referrer = referrer;
      if (ytDlpFormat) message.ytDlpFormat = ytDlpFormat;
    }
    try {
      port.postMessage(message);
      posted = true;
    } catch {
      // postMessage can throw synchronously (host gone between
      // connect and send); treat it as a closed connection.
      finish({
        ok: false,
        code: 'connection-closed',
        message: 'Connection to PDM closed',
      });
    }
  }
  function sendWithCookies() {
    const cookiesApi = chromeApi.cookies?.getAll;
    if (resolving || typeof cookiesApi !== 'function') {
      post();
    } else {
      try {
        cookiesApi.call(chromeApi.cookies, {url}, (cookies) => {
          let cookie;
          if (Array.isArray(cookies) && cookies.length > 0) {
            cookie = cookies.map((c) => `${c.name}=${c.value}`).join('; ');
          }
          post(cookie);
        });
      } catch {
        // A cookies API that throws (no permission, bad url) must not
        // strand the send: fall back to posting without cookies.
        post();
      }
    }
  }
  if (directStream) {
    post();
  } else if (ready) {
    sendWithCookies();
  } else {
    try {
      // connectNative can return a port before the host starts. Only
      // send a create once a compatible host actually answers.
      port.postMessage({type: 'handoff.hello', id: helloId});
    } catch {
      finish({ok: false, code: 'connection-closed', message: 'Connection to PDM closed'});
    }
  }
  return {
    get posted() { return posted; },
    close: () => {
      if (settled) {
        return;
      }
      settled = true;
      clock.clearTimeout(timer);
      timer = null;
      closePort();
    },
  };
}

// yt-dlp probes in flight, keyed by tab URL. A second popup opened
// while a probe is running joins the same reply list instead of
// starting another yt-dlp run.
const pendingProbes = new Map();

// Probes one tab URL with yt-dlp through the native host and answers
// every waiting popup with the result. The tab URL is both the probed
// URL and the referrer; the browser's cookies for the URL go along so
// login-walled pages probe as supported.
function probeYtDlp(chromeApi, url, sendResponse) {
  const pending = pendingProbes.get(url);
  if (pending) {
    pending.push(sendResponse);
    return;
  }
  const waiters = [sendResponse];
  pendingProbes.set(url, waiters);
  const clock = handoffTimers;
  let settled = false;
  let port;
  const timer = clock.setTimeout(() => finish({
    ok: false, code: 'timeout', message: 'PDM did not finish probing in time',
  }), HANDOFF_TIMEOUT_MS);
  const finish = (response) => {
    if (settled) return;
    settled = true;
    clock.clearTimeout(timer);
    pendingProbes.delete(url);
    if (port) {
      try {
        port.onMessage.removeListener(onMessage);
        port.onDisconnect.removeListener(onDisconnect);
        port.disconnect();
      } catch {
        // The native port may already be closed.
      }
    }
    for (const respond of waiters) {
      try { respond(response); } catch { /* The popup may be closed. */ }
    }
  };
  const id = randomId();
  try {
    port = chromeApi.runtime.connectNative(HOST_NAME);
  } catch {
    finish({
      ok: false,
      code: 'native-host-missing',
      message: 'PDM native host is not installed — run install.sh',
    });
    return;
  }
  const onMessage = (reply) => {
    if (reply?.id !== id) {
      return;
    }
    if (reply.ok) {
      retryPendingExclusions(chromeApi);
      finish({ok: true, probe: reply.probe});
    } else {
      finish({
        ok: false,
        code: reply.code || 'probe-failed',
        message: reply.message || 'Probe failed',
      });
    }
  };
  const onDisconnect = () => {
    if (settled) return;
    const error = consumeLastError(chromeApi);
    finish({
      ok: false,
      code: 'connection-closed',
      message: error
        ? 'PDM native host is not installed — run install.sh'
        : 'Connection to PDM closed',
    });
  };
  port.onMessage.addListener(onMessage);
  port.onDisconnect.addListener(onDisconnect);
  const post = (cookie) => {
    if (settled) return;
    const message = {type: 'ytdlp.probe', id, url, referrer: url};
    if (cookie) message.cookie = cookie;
    try {
      port.postMessage(message);
    } catch {
      finish({ok: false, code: 'connection-closed', message: 'Connection to PDM closed'});
    }
  };
  const cookiesApi = chromeApi.cookies?.getAll;
  if (typeof cookiesApi !== 'function') {
    post();
    return;
  }
  try {
    cookiesApi.call(chromeApi.cookies, {url}, (cookies) => {
      const error = consumeLastError(chromeApi);
      post(!error && Array.isArray(cookies)
        ? cookies.map((c) => `${c.name}=${c.value}`).join('; ')
        : undefined);
    });
  } catch {
    post();
  }
}

// Cancels a download PDM accepted, and erases only once the cancel
// succeeded: a failed cancel means the browser still owns the entry,
// and erasing it would hide what is left behind. lastError is read so
// Chrome does not log it as unchecked.
function cancelAndErase(chromeApi, entry) {
  const cancel = chromeApi.downloads.cancel;
  if (!cancel) {
    return;
  }
  try {
    cancel(entry.id, () => {
      if (consumeLastError(chromeApi)) {
        return;
      }
      forgetHandoff(chromeApi, entry);
      const erase = chromeApi.downloads.erase;
      if (!erase) {
        return;
      }
      try {
        erase({id: entry.id}, () => {
          consumeLastError(chromeApi);
        });
      } catch {
        // The cancel already removed the browser download; a failed
        // erase only leaves a history row.
      }
    });
  } catch {
    // Nothing was cancelled, so nothing is erased either.
  }
}

// Resumes a paused browser download only when our own pause succeeded.
// A download the user had already paused stays paused: resuming it
// would start a download they deliberately stopped.
function resumeOwnedDownload(chromeApi, entry) {
  if (!entry.pauseOwned) {
    forgetHandoff(chromeApi, entry);
    return;
  }
  const resume = chromeApi.downloads.resume;
  if (!resume) {
    forgetHandoff(chromeApi, entry);
    return;
  }
  try {
    resume(entry.id, () => {
      if (!consumeLastError(chromeApi)) forgetHandoff(chromeApi, entry);
    });
  } catch {
    // The browser download no longer exists; nothing to resume.
  }
}

// Releases a deferred Save As so the browser download can continue.
// Called with no details on purpose: Chrome then keeps the file name
// it already determined instead of having it rewritten.
function releaseSuggest(entry) {
  if (!entry.suggest || entry.suggested) {
    return;
  }
  entry.suggested = true;
  entry.suggest();
}

// Acceptance cancels the browser download. Only a confirmed rejection
// releases it; an unknown outcome keeps it paused rather than starting
// a second copy. Release the deferred filename callback either way.
function settleHandoff(chromeApi, entry, result) {
  if (entry.settled) {
    return;
  }
  entry.settled = true;
  entry.unknown = Boolean(result.unknown);
  entry.accepted = Boolean(result.ok || result.unknown);
  pendingIntercept.delete(entry.id);
  handoffTimers.clearTimeout(entry.timer);
  entry.timer = null;
  if (entry.port) {
    const port = entry.port;
    entry.port = null;
    port.close();
  }
  if (result.ok) {
    cancelAndErase(chromeApi, entry);
    return;
  }
  if (!result.unknown) resumeOwnedDownload(chromeApi, entry);
  releaseSuggest(entry);
}

// Bounds the hold between onCreated and Chrome's filename stage. On
// Chromium that stage can be skipped (for example when the download
// was already paused, or the event is unavailable to the worker), and
// a hold with no send would strand the paused download forever.
function armHoldBoundary(chromeApi, entry) {
  handoffTimers.clearTimeout(entry.timer);
  entry.timer = handoffTimers.setTimeout(() => {
    entry.timer = null;
    if (entry.settled) {
      return;
    }
    showError(
      chromeApi,
      'The browser kept the download: PDM never received it',
    );
    settleHandoff(chromeApi, entry, {
      ok: false,
      code: 'hold-timeout',
      message: 'The browser kept the download: PDM never received it',
    });
  }, HANDOFF_TIMEOUT_MS);
}

// Starts the handoff for one held download: sends it to PDM, bounded
// by the send's timeout. `sendDownload` handles the notifications and
// the answer; this only maps it onto the held browser download.
function startHandoff(chromeApi, entry, item) {
  // The send has its own timeout; keeping the hold timer too would
  // bound the same download twice.
  handoffTimers.clearTimeout(entry.timer);
  entry.timer = null;
  // The timestamp lets the desktop expire receipts without treating a
  // delayed create with a pruned receipt as a brand-new handoff.
  entry.handoffId = `h1:${Date.now()}:${randomId()}`;
  entry.recording = true;
  armHoldBoundary(chromeApi, entry);
  saveHandoff(chromeApi, entry, (saved) => {
    if (entry.settled) {
      forgetHandoff(chromeApi, entry);
      return;
    }
    handoffTimers.clearTimeout(entry.timer);
    entry.timer = null;
    if (!saved) {
      reportHandoff(chromeApi, entry, {ok: false, message: 'Could not record the PDM handoff'});
      return;
    }
    sendHandoff(chromeApi, entry, item);
  });
}

function sendHandoff(chromeApi, entry, item) {
  const port = sendDownload(
    chromeApi, item.url, entry.fileName, item.referrer, undefined,
    (result) => {
      entry.port = null;
      if (result.posted && [
        'timeout', 'connection-closed', 'handoff-unknown', 'handoff-expired',
        'invalid-handoff-id', 'internal',
      ].includes(result.code)) {
        reconcileHandoff(chromeApi, entry);
        return;
      }
      reportHandoff(chromeApi, entry, result);
    },
    {type: 'handoff.create', id: entry.handoffId, quiet: true},
  );
  if (!entry.settled && !entry.reconciling) entry.port = port;
}

function reportHandoff(chromeApi, entry, result) {
  if (entry.settled) return;
  if (result.ok) {
    chromeApi.notifications.create({
      type: 'basic', iconUrl: 'icons/icon48.png', title: 'Download added',
      message: entry.fileName ? `${entry.fileName} — download started` : 'Download started',
    });
  } else {
    showError(chromeApi, result.message || 'Download failed');
  }
  settleHandoff(chromeApi, entry, result);
}

function reconcileHandoff(chromeApi, entry) {
  if (entry.settled || entry.reconciling) return;
  entry.reconciling = true;
  entry.port?.close();
  entry.port = null;
  const port = sendDownload(
    chromeApi, undefined, undefined, undefined, undefined,
    (result) => {
      if (result.ok && typeof result.downloadId === 'string') {
        reportHandoff(chromeApi, entry, result);
      } else if (result.ok && result.downloadId === null) {
        reportHandoff(chromeApi, entry, {
          ok: false, message: 'PDM did not accept the download — the browser kept it',
        });
      } else {
        reportHandoff(chromeApi, entry, {
          ok: false, unknown: true,
          message: 'Could not confirm PDM’s response. Check PDM before resuming the browser download.',
        });
      }
    },
    {type: 'handoff.resolve', id: entry.handoffId, quiet: true},
  );
  if (!entry.settled) entry.port = port;
}

// Holds one download and hands it to PDM without a Save As to defer:
// browsers without onDeterminingFilename (Firefox) still get the same
// rule, the browser download is cancelled only once PDM accepts it.
function holdAndHandoff(chromeApi, item) {
  if (!holdForIntercept(chromeApi, item)) {
    return false;
  }
  startHandoff(chromeApi, pendingIntercept.get(item.id), item);
  return true;
}

// Marks a download for interception and pauses it, so the URL the
// handoff sends is the one the browser chose and no data moves before
// onDeterminingFilename decides. Returns true when the download is
// held for interception.
function holdForIntercept(chromeApi, item) {
  if (!interceptLoaded || !interceptEnabled || !isInterceptableUrl(item?.url)) return false;
  const hosts = downloadHosts(item);
  if (isExcluded(hosts)) return false;
  const entry = {
    hosts,
    id: item.id,
    url: item.url,
    fileName: fileNameFromDownloadItem(item),
    referrer: item.referrer,
    suggest: null,
    suggested: false,
    port: null,
    timer: null,
    settled: false,
    accepted: false,
    // Whether our own pause succeeded, so a failure only resumes what
    // this extension paused.
    pauseOwned: false,
  };
  pendingIntercept.set(item.id, entry);
  armHoldBoundary(chromeApi, entry);
  // A download the user had already paused needs no pause of ours, and
  // must never be resumed by us either: it was their choice.
  if (item.paused) {
    return true;
  }
  if (chromeApi.downloads.pause) {
    try {
      chromeApi.downloads.pause(item.id, () => {
        if (consumeLastError(chromeApi)) {
          return;
        }
        entry.pauseOwned = true;
        if (entry.recording && (!entry.settled || entry.unknown)) {
          saveHandoff(chromeApi, entry);
        }
        if (entry.settled && !entry.accepted) {
          // The handoff failed or was turned off before our pause
          // landed. Settling it already skipped the resume because the
          // pause had not taken effect; resume now so the browser is
          // not left stopped.
          resumeOwnedDownload(chromeApi, entry);
        }
      });
    } catch {
      // The download is already gone; the hold boundary releases the
      // entry like any other failed hold.
    }
  }
  return true;
}

// Runs when Chrome determines a download's file name. Returning true
// defers the Save As dialog until suggest() is called. The dialog is
// held while PDM decides: on acceptance it never opens, on failure it
// is released so the browser download continues.
function handleDeterminingFilename(chromeApi, item, suggest) {
  const entry = pendingIntercept.get(item.id);
  if (!entry) {
    return false;
  }
  // Redirect and referrer information may arrive only at this stage.
  entry.hosts = [...new Set([...(entry.hosts || []), ...downloadHosts(item)])];
  if (!interceptEnabled || isExcluded(entry.hosts)) {
    releaseIntercept(chromeApi, entry);
    return false;
  }
  if (entry.suggest) {
    // Chrome asked twice for the same download: it is already being
    // handed off, so defer again but send nothing new. The Save As
    // stays deferred until the handoff settles.
    entry.suggest = suggest;
    return true;
  }
  // The response filename may only be known at this stage, after onCreated.
  entry.fileName = browserFileName(item) ?? entry.fileName;
  entry.suggest = suggest;
  startHandoff(chromeApi, entry, item);
  return true;
}

// Do not resume a browser download until we know PDM did not accept it.
function releaseIntercept(chromeApi, entry) {
  if (entry.reconciling || entry.port?.posted) {
    reconcileHandoff(chromeApi, entry);
  } else {
    settleHandoff(chromeApi, entry, {ok: false});
  }
}

function applyExclusions(chromeApi, sites) {
  if (!Array.isArray(sites)) return;
  excludedSites = [...new Set(sites.map(siteHostname).filter(Boolean))];
  for (const entry of pendingIntercept.values()) {
    if (entry.hosts && isExcluded(entry.hosts)) releaseIntercept(chromeApi, entry);
  }
}

let settingsWaiters = [];
function interceptSettings() {
  return interceptLoaded ? {enabled: interceptEnabled, excludedSites,
    ...(syncOffline || Object.keys(pendingEdits).length ? {syncPending: true} : {})}
    : {ok: false, code: 'storage-unavailable'};
}

function loadInterceptSetting(chromeApi) {
  const defaults = {pdmIntercept: true, pdmExcludedSites: [],
    pdmPendingExclusionEdits: {}, pdmExclusionsMigrated: false};
  pendingEdits = {};
  migrated = syncRunning = retrySync = syncOffline = false;
  settingsWaiters = [];
  excludedSites = [];
  let finishStartup;
  exclusionWrites = new Promise((resolve) => { finishStartup = resolve; });
  const changedDuringLoad = new Set();
  const loaded = (items) => {
    if (!consumeLastError(chromeApi) && Array.isArray(items?.pdmExcludedSites)) {
      if (!changedDuringLoad.has('pdmExcludedSites')) applyExclusions(chromeApi, items.pdmExcludedSites);
      if (!changedDuringLoad.has('pdmIntercept')) interceptEnabled = items.pdmIntercept !== false;
      migrated = items.pdmExclusionsMigrated === true;
      pendingEdits = Object.fromEntries(Object.entries(items.pdmPendingExclusionEdits || {})
        .filter(([host, value]) => siteHostname(host) === host && typeof value === 'boolean')
        .map(([host, add]) => [host, {add}]));
      interceptLoaded = true;
    }
    const waiting = settingsWaiters;
    settingsWaiters = null;
    for (const send of waiting) send(interceptSettings());
    finishStartup();
  };
  if (!chromeApi.storage?.local) return loaded(defaults);
  chromeApi.storage.onChanged?.addListener((changes, area) => {
    if (area !== 'local') return;
    if (changes.pdmIntercept) {
      if (settingsWaiters) changedDuringLoad.add('pdmIntercept');
      interceptEnabled = changes.pdmIntercept.newValue !== false;
    }
    if (changes.pdmExcludedSites) {
      const next = changes.pdmExcludedSites.newValue === undefined ? [] : changes.pdmExcludedSites.newValue;
      if (Array.isArray(next)) {
        if (settingsWaiters) changedDuringLoad.add('pdmExcludedSites');
        applyExclusions(chromeApi, next);
      }
    }
  });
  try {
    chromeApi.storage.local.get(defaults, loaded);
  } catch {
    loaded(null);
  }
}

function exclusionValues(edits) {
  return Object.fromEntries(Object.entries(edits).map(([site, {add}]) => [site, add]));
}

// Only local commits share this queue. Never block a local edit on desktop IO.
function saveExclusions(chromeApi, sites, edits, didMigrate) {
  return new Promise((resolve, reject) => {
    chromeApi.storage.local.set({pdmExcludedSites: sites, pdmPendingExclusionEdits: exclusionValues(edits),
      pdmExclusionsMigrated: didMigrate}, () => {
      if (consumeLastError(chromeApi)) return reject(new Error('Could not save exclusions'));
      pendingEdits = edits;
      migrated = didMigrate;
      applyExclusions(chromeApi, sites);
      resolve();
    });
  });
}

function updateExclusions(chromeApi, action, site) {
  const save = async () => {
    if (!interceptLoaded || !chromeApi.storage?.local) throw new Error('Storage unavailable');
    const next = new Set(excludedSites);
    if (action === 'add') next.add(site);
    else next.delete(site);
    // A fresh object distinguishes a later edit even if its boolean is unchanged.
    await saveExclusions(chromeApi, [...next], {...pendingEdits, [site]: {add: action === 'add'}}, migrated);
    notifyExclusions(chromeApi);
    syncExclusions(chromeApi);
    return {ok: true, excludedSites, syncPending: true};
  };
  exclusionWrites = exclusionWrites.then(save).catch(() => ({ok: false, code: 'storage-unavailable'}));
  return exclusionWrites;
}

function notifyExclusions(chromeApi) {
  try {
    chromeApi.runtime.sendMessage?.({type: 'exclusions.changed', ...interceptSettings()},
      () => consumeLastError(chromeApi));
  } catch {
    // Broadcasting is best effort and must not fail a committed edit.
  }
}

function retryPendingExclusions(chromeApi) {
  if (!migrated || syncOffline || Object.keys(pendingEdits).length) syncExclusions(chromeApi, true);
}

function syncExclusions(chromeApi, reconnect = false) {
  if (!chromeApi.runtime.sendNativeMessage) return;
  if (syncRunning) {
    retrySync ||= reconnect;
    return;
  }
  syncRunning = true;
  const finishSync = () => {
    const retry = retrySync && syncOffline;
    syncRunning = false;
    retrySync = false;
    notifyExclusions(chromeApi);
    if (retry) syncExclusions(chromeApi);
  };
  exclusionWrites.then(() => {
    if (!interceptLoaded) {
      syncRunning = false;
      retrySync = false;
      return;
    }
    // Before the first confirmed merge, seed additions from legacy storage.
    // Explicit removals (including ones made offline) always take priority.
    const snapshot = pendingEdits;
    const snapshotValues = exclusionValues(snapshot);
    const edits = migrated ? snapshotValues : {
      ...Object.fromEntries(excludedSites.map((site) => [site, true])), ...snapshotValues,
    };
    const id = randomId();
    const finish = async (reply) => {
      const hasNewEdits = snapshot !== pendingEdits;
      retrySync ||= hasNewEdits;
      const sites = reply?.excludedSites;
      if (reply?.id !== id || reply.ok !== true || !Array.isArray(sites) ||
          sites.some((site) => typeof site !== 'string' || siteHostname(site) !== site)) return;
      const unique = new Set(sites);
      if (Object.entries(edits).some(([site, add]) => unique.has(site) !== add)) return;
      // Retire acknowledged edits without replaying them over newer desktop changes.
      // Overlay newer local edits on the reply; only a successful write retires edits.
      const remaining = Object.fromEntries(Object.entries(pendingEdits)
        .filter(([site, edit]) => !Object.hasOwn(snapshot, site) || snapshot[site] !== edit));
      for (const [site, {add}] of Object.entries(remaining)) {
        if (add) unique.add(site);
        else unique.delete(site);
      }
      const merged = [...unique];
      if (!migrated || Object.keys(snapshot).length || merged.length !== excludedSites.length ||
          merged.some((site, i) => excludedSites[i] !== site)) {
        await saveExclusions(chromeApi, merged, remaining, true);
      }
      syncOffline = hasNewEdits;
    };
    let settled = false;
    const done = (reply) => {
      const error = consumeLastError(chromeApi);
      if (settled) return;
      settled = true;
      handoffTimers.clearTimeout(timer);
      exclusionWrites = exclusionWrites.then(() => {
        syncOffline = true;
        return finish(error ? null : reply);
      }).catch(() => { syncOffline = true; }).then(finishSync);
    };
    // Leave room for the IPC handshake and request timeouts. A hung host
    // must not permanently suppress retries or commit a late response.
    const timer = handoffTimers.setTimeout(() => done(null), 20000);
    try {
      chromeApi.runtime.sendNativeMessage(HOST_NAME, {type: 'settings.exclusions.sync', id, edits}, done);
    } catch {
      done(null);
    }
  }).catch(() => {
    // No acknowledgement was committed; keep pending edits for retry.
    syncOffline = true;
    finishSync();
  });
}

function setInterceptEnabled(chromeApi, enabled) {
  interceptEnabled = enabled;
  if (!enabled) {
    for (const entry of pendingIntercept.values()) releaseIntercept(chromeApi, entry);
  }
  if (chromeApi.storage?.local) {
    chromeApi.storage.local.set({pdmIntercept: enabled}, () => {});
  }
}

const withoutFragment = (url) => typeof url === 'string' ? url.split('#', 1)[0] : null;

function activeTab(chromeApi) {
  return new Promise((resolve) => {
    if (!chromeApi.tabs?.query) return resolve(null);
    chromeApi.tabs.query({active: true, currentWindow: true}, (tabs) => {
      resolve(consumeLastError(chromeApi) ? null : tabs?.[0] ?? null);
    });
  });
}

async function domMediaId(tabId, url) {
  const data = new TextEncoder().encode(`${tabId}\n${url}`);
  const hash = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

function textTitle(value) {
  if (typeof value !== 'string') return undefined;
  // A browser may return its address as the title of a document without one.
  const title = value.replace(/[\u0000-\u001f\u007f-\u009f\u{202a}-\u{202e}\u{2066}-\u{2069}]/gu, ' ')
    .replace(/\s+/g, ' ').trim();
  const looksLikeAddress = !title.includes(' ') && /[/?#]/.test(title.slice(1, -1));
  if (!title || looksLikeAddress || /\b(?:https?:\/\/|blob:|data:)/i.test(title)) return undefined;
  return title.slice(0, 512);
}

function playlistTitle(candidate, videoTitle, tabTitle) {
  const title = textTitle(videoTitle) || textTitle(tabTitle);
  if (title) return title;
  try {
    // Only the final path component, never the query or a decoded URL.
    const leaf = decodeURIComponent(new URL(candidate.url).pathname.split('/').pop());
    if (!/\.(?:m3u8|mpd)$/i.test(leaf) || /[/\\?#=&]/.test(leaf)) return undefined;
    const stem = textTitle(leaf.replace(/\.(?:m3u8|mpd)$/i, ''));
    if (stem && /[\p{L}\p{N}]/u.test(stem) &&
        !/^(?:index|playlist|master|manifest|main|media|stream|video|live|chunklist)$/i.test(stem)) return stem;
  } catch { /* Ignore malformed path escapes. */ }
  return undefined;
}

async function mergeMediaItems(tab, dom, captured) {
  const remaining = new Map(captured.map((item) => [item.url, item]));
  const capturedUrls = new Set(remaining.keys());
  const publicRow = (item, videoTitle) => {
    const title = playlistTitle(item, videoTitle, tab.title);
    return {
      source: 'network', candidateId: item.id, streamKind: item.streamKind, expiresAt: item.expiresAt,
      ...(title && {title}),
      ...(playlistDownloadsEnabled && {downloadAvailable: true}),
    };
  };
  const result = [];
  for (const item of dom) {
    const url = withoutFragment(item.url);
    const match = remaining.get(url);
    if (match) {
      remaining.delete(url);
      result.push({...publicRow(match, item.videoTitle), domId: await domMediaId(tab.id, item.url)});
    } else if (!capturedUrls.has(url)) {
      result.push(item);
    }
  }
  return [...result, ...Array.from(remaining.values(), (item) => publicRow(item))];
}

async function currentPlaylist(chromeApi, candidateId, withTitle = false) {
  const view = activeViewVersion;
  const tab = await activeTab(chromeApi);
  if (typeof tab?.id !== 'number' || tab.incognito) return null;
  const valid = playlistCapture.guard(tab.id);
  const items = await playlistCapture.list(tab.id);
  if (!items.some(({id}) => id === candidateId)) return null;
  const dom = withTitle ? await new Promise((resolve) => getMediaForTab(chromeApi, tab.id, resolve)) : [];
  const current = await activeTab(chromeApi);
  if (current?.id !== tab.id || current.url !== tab.url) return null;
  // Re-read after checking the active tab; same-URL reloads invalidate IDs too.
  const candidate = (await playlistCapture.list(tab.id)).find(({id}) => id === candidateId);
  if (!candidate) return null;
  const title = withTitle ? playlistTitle(candidate,
    dom.find(({url}) => withoutFragment(url) === candidate.url)?.videoTitle, current.title) : undefined;
  return {candidate, title, valid: () => view === activeViewVersion && valid() && candidate.expiresAt > Date.now()};
}

const streamRequests = new Map();
const streamCache = new Map();

function requestHeights(chromeApi, {url, streamKind}) {
  const id = randomId();
  return new Promise((resolve) => {
    let port, settled = false;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      handoffTimers.clearTimeout(timer);
      try { port?.disconnect(); } catch { /* Already disconnected. */ }
      resolve(result);
    };
    const timer = handoffTimers.setTimeout(() => finish(null), 30000);
    try {
      port = chromeApi.runtime.connectNative(HOST_NAME);
      port.onDisconnect.addListener(() => {
        consumeLastError(chromeApi);
        finish(null);
      });
      port.onMessage.addListener((reply) => {
        if (settled || reply?.id !== id) return;
        if (reply.ok !== true || !Array.isArray(reply.heights)) return finish(null);
        retryPendingExclusions(chromeApi);
        const heights = reply.heights.filter((h) => Number.isInteger(h) && h > 0 && h <= 16384);
        finish([...new Set(heights)].sort((a, b) => b - a));
      });
      port.postMessage({type: 'stream.probe', id, url, streamKind});
    } catch {
      finish(null);
    }
  });
}

async function playlistHeights(chromeApi, candidateId) {
  const match = await currentPlaylist(chromeApi, candidateId);
  if (!match?.valid() || !['hls', 'dash'].includes(match.candidate.streamKind)) return null;
  for (const [key, entry] of streamCache) {
    if (!entry.valid()) streamCache.delete(key);
  }
  if (streamCache.has(candidateId)) return streamCache.get(candidateId).heights;
  if (streamRequests.has(candidateId)) return streamRequests.get(candidateId);
  if (streamRequests.size >= 2) return null;
  const request = requestHeights(chromeApi, match.candidate).then(async (heights) => {
    if (!heights || !match.valid()) return null;
    const current = await currentPlaylist(chromeApi, candidateId);
    if (!match.valid() || !current?.valid() || current.candidate.url !== match.candidate.url) return null;
    if (heights.length) streamCache.set(candidateId, {heights, valid: match.valid});
    return heights;
  }).finally(() => streamRequests.delete(candidateId));
  streamRequests.set(candidateId, request);
  return request;
}

// Answers messages from the popup and from content scripts.
function isSettingsSender(chromeApi, sender) {
  // Top-level options pages can carry sender.tab. Content scripts still
  // cannot read or change settings, even on a similarly named URL.
  return !sender?.tab || (typeof sender.url === 'string' &&
    sender.url === chromeApi.runtime.getURL?.('options.html'));
}

function handleMediaList(chromeApi, sendResponse) {
  if (!chromeApi.tabs?.query) {
    sendResponse({items: []});
    return false;
  }
  chromeApi.tabs.query({active: true, currentWindow: true}, (tabs) => {
    const tab = tabs?.[0];
    if (typeof tab?.id !== 'number') {
      sendResponse({items: []});
      return;
    }
    getMediaForTab(chromeApi, tab.id, (items) => {
      if (!chromeApi.permissions?.contains || tab.incognito) {
        sendResponse({items});
        return;
      }
      const valid = playlistCapture.guard(tab.id);
      playlistCapture.list(tab.id)
        .then((captured) => mergeMediaItems(tab, items, captured))
        .then((merged) => sendResponse({items: valid() ? merged : items}),
          () => sendResponse({items}))
        .catch(() => { /* The popup may have closed. */ });
    });
  });
  return true;
}

async function isAvailableHeight(chromeApi, candidateId, height) {
  return Number.isInteger(height) && height >= 1 && height <= 16384 &&
    (await playlistHeights(chromeApi, candidateId))?.includes(height);
}

function handlePlaylistDownload(chromeApi, message, sendResponse) {
  if (!playlistDownloadsEnabled) {
    sendResponse({ok: false, code: 'stream-download-disabled', message: 'Stream downloads are not enabled.'});
    return false;
  }
  const {candidateId, height} = message;
  const unavailable = () => sendResponse({ok: false, code: 'stream-candidate-unavailable',
    message: 'This playlist is no longer available.'});
  if (typeof candidateId !== 'string') {
    unavailable();
    return false;
  }
  const download = async () => {
    if ('height' in message && !await isAvailableHeight(chromeApi, candidateId, height)) {
      return sendResponse({ok: false, code: 'invalid-height', message: 'Select Auto or refresh qualities.'});
    }
    const match = await currentPlaylist(chromeApi, candidateId, true);
    const kind = match?.candidate.streamKind;
    if ((kind !== 'hls' && kind !== 'dash') || !match.valid()) return unavailable();
    sendDownload(chromeApi, match.candidate.url, undefined, undefined, undefined,
      ({ok, code, message}) => sendResponse(ok ? {ok} : {ok, code, message}),
      {type: 'stream.download', streamKind: kind, height, title: match.title});
  };
  download().catch(unavailable);
  return true;
}

function sendDownloadRequest(chromeApi, message, format, sendResponse) {
  if (typeof message.url !== 'string') {
    sendResponse({ok: false, code: 'bad-request', message: 'No URL'});
    return false;
  }
  // Report the native host's result, not just whether the message was sent.
  sendDownload(chromeApi, message.url, message.fileName, message.referrer, format, (result) => {
    const {ok, code, message} = result;
    sendResponse({ok, ...(code && {code}), ...(message && {message})});
  });
  return true;
}

function handleMediaDownload(chromeApi, message, sendResponse) {
  if (typeof message.domId !== 'string') return sendDownloadRequest(chromeApi, message, undefined, sendResponse);
  const unavailable = () => sendResponse({ok: false, code: 'media-unavailable',
    message: 'This media item is no longer available.'});
  const download = async () => {
    const tab = await activeTab(chromeApi);
    if (typeof tab?.id !== 'number') return unavailable();
    const items = await new Promise((resolve) => getMediaForTab(chromeApi, tab.id, resolve));
    const ids = await Promise.all(items.map(({url}) => domMediaId(tab.id, url)));
    const item = items[ids.indexOf(message.domId)];
    const current = await activeTab(chromeApi);
    if (!item || current?.id !== tab.id || current.url !== tab.url) return unavailable();
    sendDownload(chromeApi, item.url, item.fileName, item.referrer, undefined, sendResponse);
  };
  download().catch(unavailable);
  return true;
}

function handleYtDlpProbe(chromeApi, sendResponse) {
  const unavailable = () => sendResponse({ok: false, code: 'no-active-tab', message: 'No active tab'});
  if (!chromeApi.tabs?.query) {
    unavailable();
    return false;
  }
  chromeApi.tabs.query({active: true, currentWindow: true}, (tabs) => {
    const tabUrl = tabs?.[0]?.url;
    if (typeof tabUrl !== 'string' || !tabUrl) return unavailable();
    probeYtDlp(chromeApi, tabUrl, sendResponse);
  });
  return true;
}

function handleInterceptMessage(chromeApi, message, sender, sendResponse) {
  if (!isSettingsSender(chromeApi, sender)) return false;
  if (message.type === 'intercept.get') {
    syncExclusions(chromeApi);
    if (settingsWaiters) {
      settingsWaiters.push(sendResponse);
      return true;
    }
    sendResponse(interceptSettings());
    return false;
  }
  if (message.type === 'intercept.set') {
    setInterceptEnabled(chromeApi, message.enabled !== false);
    sendResponse({ok: true});
    return false;
  }

  const site = siteHostname(message.site);
  if (!site || !['add', 'remove'].includes(message.action)) {
    sendResponse({ok: false, code: 'invalid-site'});
    return false;
  }
  updateExclusions(chromeApi, message.action, site).then(sendResponse).catch(() => {
    // The settings page may have closed after the edit was saved.
  });
  return true;
}

function handleTorrentPopup(chromeApi, torrent, message, sender, sendResponse) {
  const isOpen = message.type === 'torrent.open';
  const popupUrl = chromeApi.runtime.getURL?.('popup.html');
  if (sender?.tab || (popupUrl && sender?.url !== popupUrl) ||
      Object.keys(message).length !== (isOpen ? 2 : 1)) return false;
  const action = isOpen ? torrent.open(message.token) : torrent.list();
  action.then(sendResponse, () => sendResponse(isOpen ? {ok: false, code: 'torrent-outcome-unknown'} : {items: []}))
    .catch(() => { /* The popup may have closed. */ });
  return true;
}

function handleMessage(chromeApi, torrent, message, sender, sendResponse) {
  if (!message || typeof message.type !== 'string') {
    return false;
  }
  switch (message.type) {
    case 'torrent.changed':
      torrent.hint(message, sender);
      return false;
    case 'torrent.list':
    case 'torrent.open':
      return handleTorrentPopup(chromeApi, torrent, message, sender, sendResponse);
    case 'playlist.capture.status': {
      playlistCapture.status().then((enabled) => sendResponse({enabled}));
      return true;
    }
    case 'playlist.capture.set': {
      if (!isSettingsSender(chromeApi, sender) || typeof message.enabled !== 'boolean') return false;
      playlistCapture.setEnabled(message.enabled)
        .then((enabled) => sendResponse({enabled}), () => sendResponse({ok: false}));
      return true;
    }
    case 'media.found': {
      const tabId = sender?.tab?.id;
      if (typeof tabId === 'number' && Array.isArray(message.items)) {
        setMediaForTab(chromeApi, tabId, message.items);
      }
      return false;
    }
    case 'media.list':
      return handleMediaList(chromeApi, sendResponse);
    case 'playlist.probe': {
      if (sender?.tab || !playlistDownloadsEnabled || typeof message.candidateId !== 'string') return false;
      playlistHeights(chromeApi, message.candidateId).then(
        (heights) => sendResponse(heights ? {ok: true, heights} : {ok: false}),
        () => sendResponse({ok: false}));
      return true;
    }
    case 'playlist.download':
      return !sender?.tab && handlePlaylistDownload(chromeApi, message, sendResponse);
    case 'media.download':
      return handleMediaDownload(chromeApi, message, sendResponse);
    case 'ytdlp.probe':
      return handleYtDlpProbe(chromeApi, sendResponse);
    case 'ytdlp.download':
      return sendDownloadRequest(chromeApi, message, message.formatId, sendResponse);
    case 'intercept.get':
    case 'intercept.exclusions.update':
    case 'intercept.set':
      return handleInterceptMessage(chromeApi, message, sender, sendResponse);
    default:
      return false;
  }
}

function setupExtension(chromeApi, options) {
  // A fresh worker start: the stored setting has not loaded yet.
  // (setupExtension runs once per worker lifetime in production;
  // resetting here also keeps repeated setups independent.)
  interceptEnabled = false;
  interceptLoaded = false;
  pendingProbes.clear();
  pendingIntercept.clear();
  handoffTimers = options?.timers || defaultTimers;
  const torrent = torrentBridgeHelpers.createTorrentBridge(chromeApi, {
    host: HOST_NAME, timers: handoffTimers, activeTab: () => activeTab(chromeApi),
  });
  torrent.setup();
  loadInterceptSetting(chromeApi);
  recoverHandoffs(chromeApi);
  playlistDownloadsEnabled = options?.playlistDownloadsEnabled ?? PLAYLIST_DOWNLOADS_ENABLED_BY_DEFAULT;
  const mediaChanged = () => notifyMediaChanged(chromeApi);
  streamCache.clear();
  streamRequests.clear();
  playlistCapture = playlistCaptureHelpers.createPlaylistCapture(chromeApi, {onChange: mediaChanged});
  playlistCapture.setup();
  const changedView = () => { activeViewVersion++; mediaChanged(); };
  chromeApi.tabs?.onActivated?.addListener(changedView);
  chromeApi.windows?.onFocusChanged?.addListener(changedView);
  chromeApi.runtime.onStartup?.addListener(() => syncExclusions(chromeApi));
  chromeApi.runtime.onInstalled.addListener(() => {
    syncExclusions(chromeApi);
    chromeApi.contextMenus.create({
      id: 'pdm-download-link',
      title: 'Download with PDM',
      contexts: ['link'],
    });
    chromeApi.contextMenus.create({
      id: 'pdm-download-media',
      title: 'Download with PDM',
      contexts: ['image', 'video', 'audio'],
    });
  });

  chromeApi.contextMenus.onClicked.addListener((info, tab) => {
    const url = info.linkUrl || info.srcUrl;
    if (/^magnet:/i.test(url)) {
      if (info.menuItemId !== 'pdm-download-link' || !info.linkUrl || tab?.incognito) return;
      torrent.contextOpen(url).then(({ok, code}) => {
        if (ok) return;
        const messages = {
          'torrent-upgrade-required': 'Update PDM and its browser host to open torrents.',
          'torrent-busy': 'Close the current PDM download prompt and try again.',
          'torrent-outcome-unknown': 'PDM did not confirm whether the torrent prompt opened. Check PDM before trying again.',
          'invalid-params': 'This magnet link is not supported.',
        };
        showError(chromeApi, messages[code] ?? 'Could not open the torrent prompt in PDM.');
      });
      return;
    }
    if (!url) {
      return;
    }
    sendDownload(chromeApi, url, fileNameFromUrl(url), info.pageUrl);
  });

  if (chromeApi.downloads?.onCreated) {
    chromeApi.downloads.onCreated.addListener((item) => {
      if (chromeApi.downloads.onDeterminingFilename) {
        // Two-stage: pause now, defer the Save As dialog and settle
        // the handoff in onDeterminingFilename.
        holdForIntercept(chromeApi, item);
      } else {
        // No onDeterminingFilename (Firefox): pause and hand off now;
        // the browser download is only cancelled once PDM accepts.
        holdAndHandoff(chromeApi, item);
      }
    });
  }

  if (chromeApi.downloads?.onDeterminingFilename) {
    chromeApi.downloads.onDeterminingFilename.addListener(
      (item, suggest) => {
        return handleDeterminingFilename(chromeApi, item, suggest);
      },
    );
  }

  if (chromeApi.runtime.onMessage) {
    chromeApi.runtime.onMessage.addListener((message, sender, sendResponse) => {
      return handleMessage(chromeApi, torrent, message, sender, sendResponse);
    });
  }

  if (chromeApi.tabs) {
    if (chromeApi.tabs.onRemoved) {
      chromeApi.tabs.onRemoved.addListener((tabId) => {
        torrent.removeTab(tabId);
        clearMediaForTab(chromeApi, tabId);
      });
    }
    if (chromeApi.tabs.onUpdated) {
      chromeApi.tabs.onUpdated.addListener((tabId, changeInfo) => {
        if (!changeInfo.url) {
          if (typeof changeInfo.title === 'string') mediaChanged();
          return;
        }
        const url = changeInfo.url;
        clearMediaForTab(chromeApi, tabId, () => {
          mediaChanged();
          // A same-document navigation keeps its content script and may not mutate the DOM.
          // On a full navigation the new content script also scans when it loads.
          chromeApi.tabs.sendMessage?.(tabId, {type: 'media.rescan', url}, {frameId: 0},
            () => consumeLastError(chromeApi));
        });
      });
    }
  }
}

// In the real extension, `chrome` is the global API object.
if (typeof chrome !== 'undefined' && chrome.runtime?.id) {
  setupExtension(chrome);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    setupExtension,
    fileNameFromUrl,
    isInterceptableUrl,
    fileNameFromDownloadItem,
    HOST_NAME,
    HANDOFF_TIMEOUT_MS,
  };
}
