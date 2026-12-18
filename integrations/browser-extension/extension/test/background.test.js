const test = require('node:test');
const assert = require('node:assert/strict');
const {
  setupExtension,
  fileNameFromUrl,
  HANDOFF_TIMEOUT_MS,
} = require('../background.js');

function fakePort(name) {
  const messageListeners = [];
  const disconnectListeners = [];
  const port = {
    acknowledgeHandoffHello: true,
    name,
    posted: [],
    disconnected: false,
    onMessage: {
      addListener: (fn) => messageListeners.push(fn),
      removeListener: (fn) => {
        const i = messageListeners.indexOf(fn);
        if (i >= 0) messageListeners.splice(i, 1);
      },
    },
    onDisconnect: {
      addListener: (fn) => disconnectListeners.push(fn),
      removeListener: (fn) => {
        const i = disconnectListeners.indexOf(fn);
        if (i >= 0) disconnectListeners.splice(i, 1);
      },
    },
    postMessage: (msg) => {
      if (msg.type === 'handoff.hello') {
        if (port.acknowledgeHandoffHello) port._emitMessage({id: msg.id, ok: true});
        return;
      }
      port.posted.push(msg);
    },
    disconnect: () => {
      port.disconnected = true;
    },
    _emitMessage: (msg) => {
      [...messageListeners].forEach((fn) => fn(msg));
    },
    _emitDisconnect: () => {
      [...disconnectListeners].forEach((fn) => fn());
    },
  };
  return port;
}

function fakeChrome() {
  const listeners = {
    installed: [],
    clicked: [],
    created: [],
    determiningFilename: [],
    changed: [],
    erased: [],
    message: [],
    tabRemoved: [],
    tabUpdated: [],
    tabActivated: [],
  };
  const ports = [];
  const cookies = [];
  const cookieRequests = [];
  const notifications = [];
  const cancelled = [];
  const erased = [];
  const paused = [];
  const resumed = [];
  const storageValues = {pdmIntercept: true};
  const sessionValues = {};
  const storageChangeListeners = [];
  // Fake clock: setupExtension can take injected timer functions, so
  // a test can run the native-reply timeout without waiting 90 s.
  const timers = [];
  const fakeTimers = {
    setTimeout: (fn, ms) => {
      const handle = {fn, ms, cleared: false};
      timers.push(handle);
      return handle;
    },
    clearTimeout: (handle) => {
      if (handle) handle.cleared = true;
    },
  };
  // Download calls that can be held open or made to fail, so a test
  // can model the real ordering of callbacks and lastError.
  const pauseCallbacks = [];
  const cancelCallbacks = [];
  let pauseAuto = true;
  let pauseSucceeds = true;
  let cancelAuto = true;
  let cancelSucceeds = true;
  const downloadState = (predicate) => {
    const fn = listeners.changed[0];
    if (fn) fn(predicate);
  };
  const erasedState = (id) => {
    const fn = listeners.erased[0];
    if (fn) fn(id);
  };
  let activeTabId = 1;
  let activeTabUrl = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ';
  const chromeApi = {
    runtime: {
      lastError: null,
      onInstalled: {addListener: (fn) => listeners.installed.push(fn)},
      onMessage: {addListener: (fn) => listeners.message.push(fn)},
      connectNative: (name) => {
        const port = fakePort(name);
        ports.push(port);
        return port;
      },
    },
    cookies: {
      getAll: (details, cb) => {
        cookieRequests.push(details.url);
        cb([...cookies]);
      },
    },
    tabs: {
      onRemoved: {addListener: (fn) => listeners.tabRemoved.push(fn)},
      onUpdated: {addListener: (fn) => listeners.tabUpdated.push(fn)},
      onActivated: {addListener: (fn) => listeners.tabActivated.push(fn)},
      query: (queryInfo, cb) => {
        cb([{id: activeTabId, url: activeTabUrl}]);
      },
    },
    contextMenus: {
      created: [],
      create: (item) => {
        chromeApi.contextMenus.created.push(item);
      },
      onClicked: {addListener: (fn) => listeners.clicked.push(fn)},
    },
    notifications: {
      created: notifications,
      create: (opts) => {
        notifications.push(opts);
        return 'notif-1';
      },
    },
    downloads: {
      onCreated: {addListener: (fn) => listeners.created.push(fn)},
      onDeterminingFilename: {
        addListener: (fn) => listeners.determiningFilename.push(fn),
      },
      onChanged: {addListener: (fn) => listeners.changed.push(fn)},
      onErased: {addListener: (fn) => listeners.erased.push(fn)},
      cancel: (id, cb) => {
        cancelled.push(id);
        if (!cancelAuto) {
          cancelCallbacks.push({id, cb});
          return;
        }
        if (!cancelSucceeds) {
          chromeApi.runtime.lastError = {message: 'cancel refused'};
          if (cb) cb();
          chromeApi.runtime.lastError = null;
          return;
        }
        if (cb) cb();
      },
      erase: (query, cb) => {
        erased.push(query);
        if (cb) cb();
      },
      pause: (id, cb) => {
        paused.push(id);
        if (!pauseAuto) {
          pauseCallbacks.push({id, cb});
          return;
        }
        if (!pauseSucceeds) {
          chromeApi.runtime.lastError = {message: 'pause refused'};
          if (cb) cb();
          chromeApi.runtime.lastError = null;
          return;
        }
        if (cb) cb();
      },
      resume: (id, cb) => {
        resumed.push(id);
        if (cb) cb();
      },
    },
    storage: {
      local: {
        get: (defaults, cb) => {
          const result = {...defaults, ...storageValues};
          if (cb) cb(result);
        },
        set: (items, cb) => {
          const changes = {};
          for (const key of Object.keys(items)) {
            changes[key] = {
              oldValue: storageValues[key],
              newValue: items[key],
            };
            storageValues[key] = items[key];
          }
          if (cb) cb();
          for (const fn of storageChangeListeners) {
            fn(changes, 'local');
          }
        },
      },
      session: {
        get: (defaults, cb) => {
          const result = {...defaults, ...sessionValues};
          if (cb) cb(result);
        },
        set: (items, cb) => {
          for (const key of Object.keys(items)) {
            sessionValues[key] = items[key];
          }
          if (cb) cb();
        },
      },
      onChanged: {
        addListener: (fn) => storageChangeListeners.push(fn),
      },
    },
  };
  return {
    chromeApi,
    listeners,
    ports,
    cookies,
    cookieRequests,
    notifications,
    cancelled,
    erased,
    paused,
    resumed,
    storageValues,
    sessionValues,
    timers,
    fakeTimers,
    // True when a timer is registered and still live.
    liveTimer: () => timers.some((t) => !t.cleared),
    liveTimers: () => timers.filter((t) => !t.cleared).length,
    holdPause: () => {
      pauseAuto = false;
    },
    releasePause: (succeeds = true) => {
      while (pauseCallbacks.length > 0) {
        const {cb} = pauseCallbacks.shift();
        chromeApi.runtime.lastError = succeeds
          ? null
          : {message: 'pause refused'};
        if (cb) cb();
        chromeApi.runtime.lastError = null;
      }
    },
    pauseRefused: () => {
      pauseSucceeds = false;
    },
    holdCancel: () => {
      cancelAuto = false;
    },
    releaseCancel: (succeeds = true) => {
      while (cancelCallbacks.length > 0) {
        const {cb} = cancelCallbacks.shift();
        chromeApi.runtime.lastError = succeeds
          ? null
          : {message: 'cancel refused'};
        if (cb) cb();
        chromeApi.runtime.lastError = null;
      }
    },
    emitDownloadChanged: downloadState,
    emitDownloadErased: erasedState,
    setActiveTabId: (id) => {
      activeTabId = id;
      listeners.tabActivated.forEach((fn) => fn({tabId: id, windowId: 1}));
    },
    setActiveTabUrl: (url) => {
      activeTabUrl = url;
    },
    // Runs the oldest live timer and returns the delay it was set with.
    fireTimer: () => {
      const handle = timers.find((t) => !t.cleared);
      assert.ok(handle, 'no live timer');
      handle.cleared = true;
      handle.fn();
      return handle.ms;
    },
  };
}

function emitMessage(listeners, message, sender = {}) {
  assert.equal(listeners.message.length, 1);
  let response;
  let async = false;
  let settle;
  const completed = new Promise((resolve) => { settle = resolve; });
  const sendResponse = (value) => {
    response = value;
    settle(value);
  };
  const result = listeners.message[0](message, sender, sendResponse);
  if (result === true) {
    async = true;
  }
  return {response: () => response, async, completed};
}

const magnetFor = (index) => `magnet:?xt=urn:btih:${index.toString(16).padStart(40, '0')}&tr=https%3A%2F%2Ftracker.test%2Fsecret`;

function withTorrentTab() {
  const f = fakeChrome();
  const scans = [];
  const navigation = {};
  const {chromeApi, listeners} = f;
  chromeApi.webNavigation = Object.fromEntries(['onBeforeNavigate', 'onCommitted',
    'onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onErrorOccurred'].map((key) =>
    [key, {addListener: (fn) => (navigation[key] ??= []).push(fn)}]));
  chromeApi.tabs.sendMessage = (tabId, message, options, reply) => {
    if (message.type !== 'torrent.scan') return reply();
    scans.push({tabId, frameId: options.frameId, generation: message.generation,
      reply: (magnets, generation = message.generation) => reply({type: 'torrent.discovered', generation, magnets})});
  };
  setupExtension(chromeApi, {timers: f.fakeTimers});
  return {...f, scans,
    nav: (kind, frameId = 0) => navigation[kind]?.forEach((fn) => fn({tabId: 1, frameId})),
    list: async () => {
      const call = emitMessage(listeners, {type: 'torrent.list'});
      assert.equal(call.async, true, 'torrent.list must reply asynchronously');
      await Promise.resolve();
      return call.completed;
    },
    startList: async () => {
      const call = emitMessage(listeners, {type: 'torrent.list'});
      assert.equal(call.async, true, 'torrent.list must reply asynchronously');
      await Promise.resolve();
      return call;
    },
    open: (token, sender) => emitMessage(listeners, {type: 'torrent.open', token}, sender),
  };
}

test('torrent list caps and deduplicates top-frame results without exposing magnets', async () => {
  const f = withTorrentTab();
  const call = await f.startList();
  assert.equal(f.scans[0].tabId, 1);
  assert.equal(f.scans[0].frameId, 0);
  f.scans[0].reply([magnetFor(1), magnetFor(1), 'https://example.test',
    ...Array.from({length: 64}, (_, i) => magnetFor(i + 2))]);
  const {items} = await call.completed;
  assert.equal(items.length, 64);
  assert.equal(new Set(items.map(({token}) => token)).size, 64);
  assert.ok(items.every((row) => Object.keys(row).sort().join(',') === 'name,token'));
  assert.doesNotMatch(JSON.stringify(items), /magnet:|tracker|secret/i);
  assert.equal(f.ports.length, 0);
  assert.deepEqual(f.cookieRequests, []);
  assert.doesNotMatch(JSON.stringify(f.sessionValues), /magnet:/i);
});

test('same-URL reload and tab removal fence late torrent discovery and stale tokens', async () => {
  const f = withTorrentTab();
  const initial = await f.startList();
  f.scans[0].reply([magnetFor(1)]);
  const oldToken = (await initial.completed).items[0].token;
  const late = await f.startList();
  f.nav('onBeforeNavigate');
  assert.deepEqual(await f.list(), {items: []});
  f.nav('onCommitted');
  const fresh = await f.startList();
  f.scans[1].reply([magnetFor(2)]);
  assert.deepEqual(await late.completed, {items: []});
  assert.notEqual(f.scans[1].generation, f.scans[2].generation);
  f.scans[2].reply([magnetFor(3)]);
  const freshToken = (await fresh.completed).items[0].token;
  assert.notEqual(oldToken, freshToken);
  assert.equal((await f.open(oldToken).completed).code, 'torrent-link-unavailable');
  const removed = await f.startList();
  f.listeners.tabRemoved[0](1);
  f.scans[3].reply([magnetFor(4)]);
  assert.deepEqual(await removed.completed, {items: []});
  assert.equal((await f.open(freshToken).completed).code, 'torrent-link-unavailable');
  assert.equal(f.ports.length, 0);
});

test('torrent open checks active tab and forwards only the typed offer; busy can retry the same ID', async () => {
  const f = withTorrentTab();
  const scan = await f.startList();
  const magnet = magnetFor(1);
  f.scans[0].reply([magnet]);
  const token = (await scan.completed).items[0].token;
  assert.equal(f.open(token, {tab: {id: 1}, frameId: 0}).async, false);
  f.setActiveTabId(2);
  assert.equal((await f.open(token).completed).code, 'torrent-link-unavailable');
  assert.equal(f.ports.length, 0);
  f.setActiveTabId(1);
  const first = f.open(token);
  await Promise.resolve();
  const offer = f.ports[0].posted[0];
  assert.match(offer.id, /^t1:\d{13}:[0-9a-f]{32}$/);
  assert.deepEqual(offer, {type: 'torrent.offer', id: offer.id, magnet});
  f.ports[0]._emitMessage({id: offer.id, ok: false, code: 'torrent-busy', message: magnet});
  assert.deepEqual(await first.completed, {ok: false, code: 'torrent-busy'});
  const retry = f.open(token);
  await Promise.resolve();
  assert.deepEqual(f.ports[1].posted, [offer]);
  f.ports[1]._emitMessage({id: offer.id, ok: true});
  assert.deepEqual(await retry.completed, {ok: true});
  assert.equal((await f.open(token).completed).code, 'torrent-link-unavailable');
  assert.equal(f.ports.length, 2);
  assert.deepEqual(f.cookieRequests, []);
});

test('torrent open keeps an uncertain action but does not replay it through a new native host', async () => {
  const f = withTorrentTab();
  const scan = await f.startList();
  f.scans[0].reply([magnetFor(1)]);
  const token = (await scan.completed).items[0].token;
  const first = f.open(token);
  await Promise.resolve();
  f.ports[0]._emitDisconnect();
  assert.deepEqual(await first.completed, {ok: false, code: 'torrent-outcome-unknown'});
  const refresh = await f.startList();
  f.scans[1].reply([magnetFor(1)]);
  assert.equal((await refresh.completed).items[0].token, token);
  assert.deepEqual(await f.open(token).completed, {ok: false, code: 'torrent-outcome-unknown'});
  assert.equal(f.ports.length, 1);
});

test('magnet context action never uses generic download or referrer forwarding', () => {
  const f = withTorrentTab();
  const magnet = magnetFor(1).replace('magnet:', 'MAGNET:');
  f.listeners.clicked[0]({menuItemId: 'pdm-download-link', linkUrl: magnet, pageUrl: 'https://page.test/private'});
  const [offer] = f.ports[0].posted;
  assert.deepEqual(offer, {type: 'torrent.offer', id: offer.id, magnet});
  assert.deepEqual(f.cookieRequests, []);
  f.ports[0]._emitMessage({id: offer.id, ok: false, code: 'invalid-message', message: magnet});
  return Promise.resolve().then(() => {
    assert.equal(f.ports.length, 1);
    assert.match(f.notifications[0].message, /Update PDM/);
    assert.doesNotMatch(JSON.stringify(f.notifications), /magnet:|secret/i);
  });
});

function withPlaylistCapture({download} = {}) {
  const f = fakeChrome();
  const {chromeApi, sessionValues} = f;
  let granted = true;
  const event = () => ({addListener() {}});
  chromeApi.permissions = {contains: (_, cb) => cb(granted)};
  chromeApi.tabs.get = (id, cb) => cb({id, incognito: false});
  chromeApi.webNavigation = Object.fromEntries(['onBeforeNavigate', 'onCommitted',
    'onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onErrorOccurred'].map((key) => [key, event()]));
  chromeApi.webRequest = Object.fromEntries(['onBeforeRequest', 'onHeadersReceived',
    'onCompleted', 'onErrorOccurred'].map((key) => [key, event()]));
  chromeApi.storage.session.remove = (keys, cb) => {
    for (const key of [].concat(keys)) delete sessionValues[key];
    cb();
  };
  const url = 'https://cdn.example.com/get?b=2&sig=secret-sentinel&a=1';
  sessionValues['pdmPlaylists:1'] = {epoch: 'doc', timeStamp: 0, items: [
    {id: 'pick-1', url, streamKind: 'hls', lastSeenAt: Date.now()},
  ]};
  setupExtension(chromeApi, {timers: f.fakeTimers, playlistDownloadsEnabled: download});
  return {...f, url, revoke: () => { granted = false; }};
}

const drainBrowserCallbacks = () => new Promise((resolve) => setImmediate(resolve));

test('network rows merge with fresh DOM scans without exposing the captured URL', async () => {
  const f = withPlaylistCapture({download: false});
  const update = (items) => emitMessage(f.listeners, {type: 'media.found', items}, {tab: {id: 1}});
  update([{type: 'video', url: 'https://example.com/old.mp4'}]);
  update([{type: 'video', url: f.url + '#player'}, {type: 'video', url: 'https://example.com/new.mp4'}]);
  const reply = emitMessage(f.listeners, {type: 'media.list'});
  await reply.completed;
  assert.deepEqual(reply.response().items, [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls',
      expiresAt: f.sessionValues['pdmPlaylists:1'].items[0].lastSeenAt + 600000,
      domId: reply.response().items[0].domId},
    {type: 'video', url: 'https://example.com/new.mp4'},
  ]);
  assert.equal(f.ports.length, 0);

  update([{type: 'video', url: f.url.replace('secret-sentinel', 'other')}]);
  const separate = emitMessage(f.listeners, {type: 'media.list'});
  await drainBrowserCallbacks();
  assert.equal(separate.response().items.length, 2);
});

for (const [scenario, videoTitle, tabTitle, leaf, expected] of [
  ['prefer the matched player title', '  Bài 3.1  ', 'Course', 'intro.m3u8', 'Bài 3.1'],
  ['prefer the tab title to the playlist basename', undefined, '  Course  ', 'intro.m3u8', 'Course'],
  ['use the playlist basename without its query', undefined, 'https://cdn.example.com/private?sig=secret-sentinel',
    'Lesson%203.1.mpd', 'Lesson 3.1'],
  ['skip generic playlist names', undefined, '', 'master.m3u8', undefined],
  ['use the tab title without a matching player', undefined, 'Recorded lesson', 'index.m3u8', 'Recorded lesson'],
  ['skip URL-shaped tab titles', undefined, 'cdn.example.com/master.m3u8?sig=secret-sentinel',
    'master.m3u8', undefined],
]) {
  test(`playlist display and native download ${scenario}`, async () => {
    const f = withPlaylistCapture();
    const candidate = f.sessionValues['pdmPlaylists:1'].items[0];
    candidate.url = f.url.replace('/get?', `/${leaf}?`);
    candidate.streamKind = leaf.endsWith('.mpd') ? 'dash' : 'hls';
    f.chromeApi.tabs.query = (_, cb) => cb([{id: 1, title: tabTitle}]);
    emitMessage(f.listeners, {type: 'media.found', items: [
      {type: 'video', url: 'https://cdn.example.com/unrelated.m3u8', videoTitle: 'Unrelated player'},
      ...(videoTitle ? [{type: 'video', url: candidate.url + '#player', videoTitle}] : []),
    ]}, {tab: {id: 1}});
    const {items} = await emitMessage(f.listeners, {type: 'media.list'}).completed;
    const row = items.find(({source}) => source === 'network');
    assert.equal(row.title, expected);
    assert.ok(!JSON.stringify(row).includes('secret-sentinel'));
    assert.equal(f.ports.length, 0);

    const download = emitMessage(f.listeners,
      {type: 'playlist.download', candidateId: row.candidateId, title: 'Not trusted'});
    await drainBrowserCallbacks();
    const [port] = f.ports;
    const [request] = port.posted;
    assert.deepEqual(request, {type: 'stream.download', id: request.id,
      url: candidate.url, streamKind: candidate.streamKind, ...(expected && {title: expected})});
    assert.deepEqual(f.cookieRequests, []);
    port._emitMessage({id: request.id, ok: true});
    assert.deepEqual(await download.completed, {ok: true});
  });
}

test('a tab title update refreshes open popups without discarding the playlist', async () => {
  const f = withPlaylistCapture();
  const notifications = [];
  f.chromeApi.runtime.sendMessage = (message) => notifications.push(message);
  f.chromeApi.tabs.query = (_, cb) => cb([{id: 1, title: 'New title'}]);
  f.listeners.tabUpdated[0](1, {title: 'New title'});
  assert.deepEqual(notifications, [{type: 'media.changed'}]);
  const {items: [row]} = await emitMessage(f.listeners, {type: 'media.list'}).completed;
  assert.equal(row.candidateId, 'pick-1');
  assert.equal(row.title, 'New title');
});

test('an opaque DOM download still works after network permission revocation', async () => {
  const f = withPlaylistCapture();
  const url = f.url + '#player';
  emitMessage(f.listeners, {type: 'media.found', items: [{url, type: 'video'}]}, {tab: {id: 1}});
  const list = emitMessage(f.listeners, {type: 'media.list'});
  const {items: [{domId}]} = await list.completed;
  assert.equal(typeof domId, 'string');
  assert.ok(!JSON.stringify(list.response().items).includes('secret-sentinel'));
  f.revoke();
  const connect = f.chromeApi.runtime.connectNative;
  let connected;
  const opened = new Promise((resolve) => { connected = resolve; });
  f.chromeApi.runtime.connectNative = (name) => {
    const port = connect(name);
    connected(port);
    return port;
  };
  const reply = emitMessage(f.listeners, {type: 'media.download', domId});
  const port = await Promise.race([opened, reply.completed.then(() => null)]);
  assert.ok(port, JSON.stringify(reply.response()));
  assert.equal(port.posted[0].url, url);
  assert.equal(port.posted[0].type, 'download.create');
  port._emitMessage({id: port.posted[0].id, ok: true});
  assert.equal(reply.response().ok, true);
});

test('turning off capture removes existing candidates and prevents a stale download', async () => {
  const f = withPlaylistCapture();
  const change = emitMessage(f.listeners, {type: 'playlist.capture.set', enabled: false});
  assert.equal(change.async, true);
  assert.deepEqual(await change.completed, {enabled: false});
  const list = emitMessage(f.listeners, {type: 'media.list'});
  const click = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
  assert.deepEqual(await list.completed, {items: []});
  assert.equal((await click.completed).code, 'stream-candidate-unavailable');
  assert.equal(f.ports.length, 0);
});

test('disabling playlist downloads prevents advertising and dispatch', async () => {
  const f = withPlaylistCapture({download: false});
  const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
  const list = emitMessage(f.listeners, {type: 'media.list'});
  await drainBrowserCallbacks();
  assert.equal(reply.response()?.code, 'stream-download-disabled');
  assert.equal(list.response().items[0].downloadAvailable, undefined);
  assert.equal(f.ports.length, 0);
});

test('default setup advertises and sends a selected playlist without browser credentials', async () => {
  const f = withPlaylistCapture();
  const list = emitMessage(f.listeners, {type: 'media.list'});
  const {items: [candidate]} = await list.completed;
  assert.equal(candidate.downloadAvailable, true);
  assert.equal(f.ports.length, 0);
  const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: candidate.candidateId});
  await drainBrowserCallbacks();
  assert.equal(f.ports.length, 1);
  const port = f.ports[0];
  const [sent] = port.posted;
  assert.deepEqual(sent, {id: sent.id, type: 'stream.download', url: f.url, streamKind: 'hls'});
  assert.deepEqual(f.cookieRequests, []);
  assert.equal(reply.response(), undefined);
  port._emitMessage({id: 'other', ok: true});
  assert.equal(reply.response(), undefined);
  port._emitMessage({id: sent.id, ok: true, downloadId: 'yt-1'});
  assert.deepEqual(reply.response(), {ok: true});
  assert.equal(port.disconnected, true);
});

test('a stale, revoked, expired, or cross-tab candidate opens no port', async () => {
  for (const invalidate of [
    (f) => delete f.sessionValues['pdmPlaylists:1'],
    (f) => f.revoke(),
    (f) => { f.sessionValues['pdmPlaylists:1'].items[0].lastSeenAt -= 600001; },
    (f) => f.setActiveTabId(2),
  ]) {
    const f = withPlaylistCapture({download: true});
invalidate(f);
    const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
    await drainBrowserCallbacks();
    assert.equal(reply.response()?.code, 'stream-candidate-unavailable');
    assert.equal(f.ports.length, 0);
  }
});

test('switching tabs during the last candidate read prevents native dispatch', async () => {
  const f = withPlaylistCapture({download: true});
  const store = f.chromeApi.storage.session;
  const get = store.get;
  let reads = 0;
  store.get = (key, cb) => get(key, (values) => {
    if (key === 'pdmPlaylists:1' && ++reads === 2) f.setActiveTabId(2);
    cb(values);
  });
  const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
  await drainBrowserCallbacks();
  assert.equal(reply.response()?.code, 'stream-candidate-unavailable');
  assert.equal(f.ports.length, 0);
});

test('an old desktop peer requires an update without retry or leaking diagnostics', async () => {
  for (const code of ['invalid-message', 'stream-upgrade-required', 'invalid-params']) {
    const f = withPlaylistCapture({download: true});
    f.chromeApi.tabs.query = (_, cb) => cb([{id: 1, title: 'Course'}]);
    const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
    await drainBrowserCallbacks();
    const [port] = f.ports;
    port._emitMessage({id: port.posted[0].id, ok: false, code, message: f.url});
    assert.deepEqual(reply.response(), {ok: false, code: 'stream-upgrade-required',
      message: 'Update PDM and its browser host to download detected streams.'});
    assert.equal(f.ports.length, 1);
    assert.equal(port.posted.length, 1);
    assert.ok(!JSON.stringify(f.notifications).includes('secret-sentinel'));
  }
});

test('typed stream unconfirmed outcomes are not reported as failures or retried', async () => {
  for (const reason of ['timeout', 'connection-closed', 'native-ack']) {
    const f = withPlaylistCapture({download: true});
    const reply = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1'});
    await drainBrowserCallbacks();
    const [port] = f.ports;
    if (reason === 'timeout') f.fireTimer();
    else if (reason === 'connection-closed') port._emitDisconnect();
    else port._emitMessage({id: port.posted[0].id, ok: false, code: 'stream-outcome-unknown',
      message: f.url});
    assert.deepEqual(reply.response(), {ok: false, code: 'stream-outcome-unknown',
      message: 'PDM did not confirm whether the stream was added.'});
    assert.equal(f.ports.length, 1);
    assert.equal(port.posted.length, 1);
    assert.ok(!JSON.stringify(f.notifications).includes('PDM download failed'));
    assert.ok(!JSON.stringify(f.notifications).includes('secret-sentinel'));
  }
});

function emitDownloadCreated(listeners, item) {
  assert.equal(listeners.created.length, 1);
  listeners.created[0](item);
}

function emitDeterminingFilename(listeners, item) {
  assert.equal(listeners.determiningFilename.length, 1);
  // Chrome may call suggest asynchronously, long after the listener
  // returned, so the helper reports its calls through getters.
  const state = {
    deferred: false,
    suggested: false,
    suggestCount: 0,
    suggestion: null,
  };
  const suggest = (details) => {
    state.suggested = true;
    state.suggestCount += 1;
    state.suggestion = details || null;
  };
  state.deferred = listeners.determiningFilename[0](item, suggest);
  return state;
}

function installed(chromeApi, listeners, options) {
  setupExtension(chromeApi, options);
  assert.equal(listeners.installed.length, 1);
  listeners.installed[0]();
}

test('fileNameFromUrl takes the last path segment', () => {
  assert.equal(fileNameFromUrl('http://example.com/a/b.zip'), 'b.zip');
  assert.equal(fileNameFromUrl('http://example.com/'), undefined);
  assert.equal(fileNameFromUrl('not a url'), undefined);
});

test('install creates the link and media menu items', () => {
  const {chromeApi, listeners} = fakeChrome();
  installed(chromeApi, listeners);
  assert.equal(chromeApi.contextMenus.created.length, 2);
  assert.deepEqual(chromeApi.contextMenus.created[0], {
    id: 'pdm-download-link',
    title: 'Download with PDM',
    contexts: ['link'],
  });
  assert.deepEqual(chromeApi.contextMenus.created[1], {
    id: 'pdm-download-media',
    title: 'Download with PDM',
    contexts: ['image', 'video', 'audio'],
  });
});

test('a link click posts a download.create message', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  assert.equal(ports.length, 1);
  assert.equal(ports[0].name, 'com.ponta.pdm');
  assert.equal(ports[0].posted.length, 1);
  const message = ports[0].posted[0];
  assert.equal(message.type, 'download.create');
  assert.equal(message.url, 'http://example.com/a/b.zip');
  assert.equal(message.fileName, 'b.zip');
  assert.equal(typeof message.id, 'string');
});

test('a link click sends the cookies for the url and the page as referrer', () => {
  const {chromeApi, listeners, ports, cookies, cookieRequests} = fakeChrome();
  cookies.push({name: 'session', value: 'abc'}, {name: 'pref', value: 'x'});
  installed(chromeApi, listeners);
  listeners.clicked[0]({
    linkUrl: 'http://example.com/a/b.zip',
    pageUrl: 'http://example.com/page',
  });
  assert.equal(ports.length, 1);
  assert.deepEqual(cookieRequests, ['http://example.com/a/b.zip']);
  const message = ports[0].posted[0];
  assert.equal(message.cookie, 'session=abc; pref=x');
  assert.equal(message.referrer, 'http://example.com/page');
});

test('an empty cookie list omits the cookie field', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  assert.equal(ports.length, 1);
  assert.equal('cookie' in ports[0].posted[0], false);
});

test('a download still posts when the cookies API is absent', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  delete chromeApi.cookies;
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].type, 'download.create');
  assert.equal('cookie' in ports[0].posted[0], false);
});

test('a success reply shows a notification and disconnects', () => {
  const {chromeApi, listeners, ports, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  const message = ports[0].posted[0];
  ports[0]._emitMessage({id: message.id, ok: true, downloadId: 'dl-1'});
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'Download added');
  assert.match(notifications[0].message, /b\.zip/);
  assert.equal(ports[0].disconnected, true);
});

test('a failure reply shows the error', () => {
  const {chromeApi, listeners, ports, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  const message = ports[0].posted[0];
  ports[0]._emitMessage({
    id: message.id,
    ok: false,
    code: 'connection-closed',
    message: 'Engine is not running',
  });
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.equal(notifications[0].message, 'Engine is not running');
});

test('a reply with a different id is ignored', () => {
  const {chromeApi, listeners, ports, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  ports[0]._emitMessage({id: 'someone-else', ok: true, downloadId: 'dl-9'});
  assert.equal(notifications.length, 0);
  assert.equal(ports[0].disconnected, false);
});

test('a port disconnect with lastError shows the install hint', () => {
  const {chromeApi, listeners, ports, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({linkUrl: 'http://example.com/a/b.zip'});
  chromeApi.runtime.lastError = {message: 'No such native host'};
  ports[0]._emitDisconnect();
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.match(notifications[0].message, /install\.sh/);
});

test('a click with no url posts nothing', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  listeners.clicked[0]({});
  assert.equal(ports.length, 0);
});

test('an accepted handoff cancels and erases only after the native reply', () => {
  const {chromeApi, listeners, ports, cancelled, erased, paused,
    notifications} = fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 7,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
  });
  // Created only pauses and holds the download; the cancel happens
  // once PDM accepts it, so a rejected handoff can keep the browser's
  // own download.
  assert.deepEqual(paused, [7]);
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.equal(ports.length, 0);
  const state = emitDeterminingFilename(listeners, {
    id: 7,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
  });
  assert.equal(state.deferred, true);
  assert.equal(state.suggested, false);
  // Deferred but nothing cancelled: PDM has not answered yet.
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted.length, 1);
  const message = ports[0].posted[0];
  assert.equal(message.type, 'handoff.create');
  const idParts = /^h1:(\d{13}):[\w-]+$/.exec(message.id);
  assert.ok(idParts, 'handoff ID must carry its issuance time');
  assert.ok(Math.abs(Date.now() - Number(idParts[1])) < 60000);
  assert.equal(message.url, 'https://example.com/files/setup.exe');
  assert.equal(message.fileName, 'setup.exe');

  ports[0]._emitMessage({id: message.id, ok: true, downloadId: 'dl-1'});
  assert.deepEqual(cancelled, [7]);
  assert.deepEqual(erased, [{id: 7}]);
  // The accepted download is PDM's: Chrome's Save As stays cancelled,
  // so suggest is never called.
  assert.equal(state.suggested, false);
  assert.equal(ports[0].disconnected, true);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'Download added');
});

test('handoff uses the browser filename learned after the download was created', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  const item = {id: 50, url: 'https://example.test/download?token=opaque', state: 'in_progress'};
  emitDownloadCreated(listeners, item);
  assert.equal(ports.length, 0);
  const state = emitDeterminingFilename(listeners, {...item, filename: '/tmp/Project archive.zip'});
  assert.equal(state.deferred, true);
  assert.equal(ports[0].posted[0].fileName, 'Project archive.zip');
});

test('handoff keeps the early browser filename when the later event has no name', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  const item = {id: 51, url: 'https://example.test/download', state: 'in_progress'};
  emitDownloadCreated(listeners, {...item, filename: 'Early name.zip'});
  emitDeterminingFilename(listeners, item);
  assert.equal(ports[0].posted[0].fileName, 'Early name.zip');
});

test('a rejected handoff resumes the browser download and suggests its name', () => {
  const {chromeApi, listeners, ports, cancelled, erased, paused, resumed,
    notifications} = fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 8,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
  });
  const state = emitDeterminingFilename(listeners, {
    id: 8,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
  });
  assert.equal(state.deferred, true);
  assert.equal(state.suggested, false);
  const message = ports[0].posted[0];
  ports[0]._emitMessage({id: message.id, ok: false, message: 'Engine is not running'});
  // The browser keeps its own download: nothing was cancelled or
  // erased, the paused download is resumed and the deferred Save As
  // is released exactly once.
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(paused, [8]);
  assert.deepEqual(resumed, [8]);
  assert.equal(state.suggestCount, 1);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.equal(notifications[0].message, 'Engine is not running');
});

test('a handoff disconnect keeps the browser download', () => {
  const {chromeApi, listeners, ports, cancelled, erased, resumed, notifications} =
    fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 9,
    url: 'https://example.com/a.zip',
    filename: 'a.zip',
    state: 'in_progress',
  });
  const state = emitDeterminingFilename(listeners, {
    id: 9,
    url: 'https://example.com/a.zip',
    filename: 'a.zip',
    state: 'in_progress',
  });
  ports[0]._emitDisconnect();
  assert.deepEqual(resumed, []);
  const id = ports[0].posted[0].id;
  assert.deepEqual(ports[1].posted, [{type: 'handoff.resolve', id}]);
  ports[1]._emitMessage({id, ok: true, downloadId: null});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(resumed, [9]);
  assert.equal(state.suggestCount, 1);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
});

test('an expired create reply is treated as unconfirmed, not as a release', () => {
  const {chromeApi, listeners, ports, cancelled, resumed, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  const item = {id: 9, url: 'https://example.com/a.zip', filename: 'a.zip', state: 'in_progress'};
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  const id = ports[0].posted[0].id;
  ports[0]._emitMessage({id, ok: false, code: 'handoff-expired'});
  assert.deepEqual(ports[1].posted, [{type: 'handoff.resolve', id}]);
  ports[1]._emitMessage({id, ok: false, code: 'handoff-unknown'});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(resumed, []);
  assert.match(notifications[0].message, /could not confirm/i);
});

test('a handoff that times out keeps the browser download', () => {
  const {chromeApi, listeners, ports, cancelled, erased, resumed, notifications,
    fakeTimers, fireTimer} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 10,
    url: 'https://example.com/b.zip',
    filename: 'b.zip',
    state: 'in_progress',
  });
  const state = emitDeterminingFilename(listeners, {
    id: 10,
    url: 'https://example.com/b.zip',
    filename: 'b.zip',
    state: 'in_progress',
  });
  assert.equal(ports.length, 1);
  const ms = fireTimer();
  assert.equal(ms, HANDOFF_TIMEOUT_MS);
  const id = ports[0].posted[0].id;
  assert.deepEqual(resumed, []);
  ports[1]._emitMessage({id, ok: true, downloadId: null});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(resumed, [10]);
  assert.equal(state.suggestCount, 1);
  assert.equal(ports[0].disconnected, true);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.match(notifications[0].message, /did not accept/i);
});

test('a lost acceptance is recovered without resuming the browser', () => {
  const {chromeApi, listeners, ports, cancelled, erased, resumed, notifications,
    fakeTimers, fireTimer} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 18,
    url: 'https://example.com/late.zip',
    filename: 'late.zip',
    state: 'in_progress',
  });
  emitDeterminingFilename(listeners, {
    id: 18,
    url: 'https://example.com/late.zip',
    filename: 'late.zip',
    state: 'in_progress',
  });
  fireTimer();
  const id = ports[0].posted[0].id;
  ports[0]._emitMessage({id, ok: true, downloadId: 'dl-2'});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(resumed, []);
  assert.deepEqual(ports[1].posted, [{type: 'handoff.resolve', id}]);
  ports[1]._emitMessage({id, ok: true, downloadId: 'dl-2'});
  assert.deepEqual(cancelled, [18]);
  assert.deepEqual(erased, [{id: 18}]);
  assert.deepEqual(resumed, []);
  assert.equal(notifications.length, 1);
});

test('determiningFilename twice for the held download sends once', () => {
  const {chromeApi, listeners, ports, cancelled, erased} = fakeChrome();
  installed(chromeApi, listeners);
  const item = {
    id: 19,
    url: 'https://example.com/c.zip',
    filename: 'c.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  const first = emitDeterminingFilename(listeners, item);
  const second = emitDeterminingFilename(listeners, item);
  assert.equal(first.deferred, true);
  assert.equal(second.deferred, true);
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted.length, 1);
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, downloadId: 'dl-3'});
  assert.deepEqual(cancelled, [19]);
  assert.deepEqual(erased, [{id: 19}]);
});

test('an intercepted download sends the item referrer', () => {
  const {chromeApi, listeners, ports, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 11,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
    referrer: 'https://example.com/page',
  });
  emitDeterminingFilename(listeners, {
    id: 11,
    url: 'https://example.com/files/setup.exe',
    filename: 'setup.exe',
    state: 'in_progress',
    referrer: 'https://example.com/page',
  });
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].referrer, 'https://example.com/page');
});

test('a blob download is not intercepted', () => {
  const {chromeApi, listeners, ports, cancelled, erased} = fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 8,
    url: 'blob:https://example.com/1234-5678',
    filename: 'video.mp4',
    state: 'in_progress',
  });
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.equal(ports.length, 0);
});

test('interception off does nothing on download created', () => {
  const {chromeApi, listeners, ports, cancelled, storageValues} = fakeChrome();
  storageValues.pdmIntercept = false;
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 9,
    url: 'https://example.com/a.zip',
    filename: 'a.zip',
    state: 'in_progress',
  });
  assert.deepEqual(cancelled, []);
  assert.equal(ports.length, 0);
});

test('the intercepted file name comes from the browser filename', () => {
  const {chromeApi, listeners, ports, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 10,
    url: 'https://example.com/download?id=42',
    filename: 'report-2026.pdf',
    state: 'in_progress',
  });
  emitDeterminingFilename(listeners, {
    id: 10,
    url: 'https://example.com/download?id=42',
    filename: 'report-2026.pdf',
    state: 'in_progress',
  });
  assert.equal(ports[0].posted[0].fileName, 'report-2026.pdf');
});

test('an intercepted download that PDM rejects shows the error', () => {
  const {chromeApi, listeners, ports, notifications} = fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 11,
    url: 'https://example.com/a.zip',
    filename: 'a.zip',
    state: 'in_progress',
  });
  emitDeterminingFilename(listeners, {
    id: 11,
    url: 'https://example.com/a.zip',
    filename: 'a.zip',
    state: 'in_progress',
  });
  const message = ports[0].posted[0];
  ports[0]._emitMessage({id: message.id, ok: false, message: 'Engine is not running'});
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.equal(notifications[0].message, 'Engine is not running');
});

test('a hold whose filename stage never comes releases the download', () => {
  const {chromeApi, listeners, ports, resumed, notifications, fakeTimers,
    fireTimer} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  // Chromium can skip determiningFilename entirely (for example when
  // the download is already paused): the hold must not strand it.
  emitDownloadCreated(listeners, {
    id: 30,
    url: 'https://example.com/stuck.zip',
    filename: 'stuck.zip',
    state: 'in_progress',
  });
  assert.deepEqual(resumed, []);
  assert.equal(fireTimer(), HANDOFF_TIMEOUT_MS);
  assert.deepEqual(resumed, [30]);
  assert.equal(ports.length, 0);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
});

test('a handoff that starts clears the hold timer', () => {
  const {chromeApi, listeners, ports, resumed, fakeTimers, liveTimers} =
    fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  const item = {
    id: 31,
    url: 'https://example.com/one.zip',
    filename: 'one.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  assert.equal(ports.length, 1);
  // The send's own timeout now bounds the download; the hold timer
  // would release a download PDM is still working on.
  assert.equal(liveTimers(), 1);
  assert.deepEqual(resumed, []);
});

test("a context action that PDM never answers times out and reports it", () => {
  const {chromeApi, listeners, ports, notifications, fakeTimers, fireTimer} =
    fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  listeners.clicked[0]({linkUrl: 'https://example.com/slow.zip'});
  assert.equal(ports.length, 1);
  assert.equal(fireTimer(), HANDOFF_TIMEOUT_MS);
  assert.equal(ports[0].disconnected, true);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  assert.match(notifications[0].message, /respond/i);
});

test('a context action whose postMessage throws reports it once', () => {
  const {chromeApi, listeners, ports, notifications, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  chromeApi.runtime.connectNative = () => {
    const port = fakePort('com.ponta.pdm');
    port.postMessage = () => {
      throw new Error('port closed');
    };
    return port;
  };
  listeners.clicked[0]({linkUrl: 'https://example.com/throw.zip'});
  assert.equal(ports.length, 0);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
});

test('a cookies API that throws still posts the download', () => {
  const {chromeApi, listeners, ports, notifications, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  chromeApi.cookies.getAll = () => {
    throw new Error('no permission');
  };
  listeners.clicked[0]({linkUrl: 'https://example.com/no-cookie.zip'});
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted.length, 1);
  assert.equal(ports[0].posted[0].type, 'download.create');
  assert.equal(notifications.length, 0);
});

test('an accepted handoff erases only after the cancel succeeded', () => {
  const {chromeApi, listeners, ports, cancelled, erased, fakeTimers,
    holdCancel, releaseCancel} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  const item = {
    id: 32,
    url: 'https://example.com/two.zip',
    filename: 'two.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  holdCancel();
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, downloadId: 'dl-9'});
  assert.deepEqual(cancelled, [32]);
  // The cancel has not answered: erasing now would drop a download
  // the browser may still have.
  assert.deepEqual(erased, []);
  releaseCancel(true);
  assert.deepEqual(erased, [{id: 32}]);
});

test('a failed cancel leaves the entry in place instead of erasing it', () => {
  const {chromeApi, listeners, ports, erased, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  chromeApi.downloads.cancel = (id, cb) => {
    chromeApi.runtime.lastError = {message: 'cancel refused'};
    if (cb) cb();
    chromeApi.runtime.lastError = null;
  };
  const item = {
    id: 33,
    url: 'https://example.com/three.zip',
    filename: 'three.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, downloadId: 'dl-10'});
  assert.deepEqual(erased, []);
});

test('a download the user already paused is not paused again', () => {
  const {chromeApi, listeners, paused, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 34,
    url: 'https://example.com/four.zip',
    filename: 'four.zip',
    state: 'in_progress',
    paused: true,
  });
  assert.deepEqual(paused, []);
});

test('a failed handoff does not resume a download the user had paused', () => {
  const {chromeApi, listeners, ports, resumed, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  const item = {
    id: 35,
    url: 'https://example.com/five.zip',
    filename: 'five.zip',
    state: 'in_progress',
    paused: true,
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: false,
    message: 'Engine is not running',
  });
  assert.deepEqual(resumed, []);
});

test('a failed handoff before our pause answered still resumes the download', () => {
  const {chromeApi, listeners, ports, paused, resumed, fakeTimers,
    holdPause, releasePause} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  holdPause();
  const item = {
    id: 36,
    url: 'https://example.com/six.zip',
    filename: 'six.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  assert.deepEqual(paused, [36]);
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: false,
    message: 'Engine is not running',
  });
  assert.deepEqual(resumed, []);
  // The handoff failed before our own pause landed; the late pause
  // must not leave the browser download stopped.
  releasePause(true);
  assert.deepEqual(resumed, [36]);
});

test('a failed pause during a failed handoff does not resume anything', () => {
  const {chromeApi, listeners, ports, paused, resumed, fakeTimers,
    holdPause, releasePause} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  holdPause();
  const item = {
    id: 37,
    url: 'https://example.com/seven.zip',
    filename: 'seven.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: false,
    message: 'Engine is not running',
  });
  // Our pause never took effect, so there is nothing to resume.
  releasePause(false);
  assert.deepEqual(paused, [37]);
  assert.deepEqual(resumed, []);
});

test('a failed handoff before our pause answered with interception off still resumes', () => {
  const {chromeApi, listeners, paused, resumed, fakeTimers, holdPause,
    releasePause} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  holdPause();
  emitDownloadCreated(listeners, {
    id: 38,
    url: 'https://example.com/eight.zip',
    filename: 'eight.zip',
    state: 'in_progress',
  });
  emitMessage(listeners, {type: 'intercept.set', enabled: false});
  assert.deepEqual(paused, [38]);
  assert.deepEqual(resumed, []);
  releasePause(true);
  assert.deepEqual(resumed, [38]);
});

test('an accepted handoff that resolved before our pause answered is not resumed', () => {
  const {chromeApi, listeners, ports, paused, resumed, fakeTimers,
    holdPause, releasePause} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  holdPause();
  const item = {
    id: 39,
    url: 'https://example.com/nine.zip',
    filename: 'nine.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  emitDeterminingFilename(listeners, item);
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, downloadId: 'dl-11'});
  assert.deepEqual(paused, [39]);
  releasePause(true);
  assert.deepEqual(resumed, []);
});

test('a receipt remains recoverable while browser cancellation is pending', () => {
  const first = fakeChrome();
  installed(first.chromeApi, first.listeners, {timers: first.fakeTimers});
  first.holdCancel();
  const item = {id: 20, url: 'https://example.com/i.zip', state: 'in_progress'};
  emitDownloadCreated(first.listeners, item);
  emitDeterminingFilename(first.listeners, item);
  const id = first.ports[0].posted[0].id;
  first.ports[0]._emitMessage({id, ok: true, downloadId: 'dl-1'});
  assert.ok(Object.values(first.sessionValues).some((saved) => saved?.handoffId === id));
  first.releaseCancel();
  assert.ok(!Object.values(first.sessionValues).some((saved) => saved?.handoffId === id));
});

test('a restarted worker reconciles a sent handoff rather than posting it again', () => {
  const first = fakeChrome();
  installed(first.chromeApi, first.listeners, {timers: first.fakeTimers});
  const item = {id: 20, url: 'https://example.com/i.zip', state: 'in_progress'};
  emitDownloadCreated(first.listeners, item);
  emitDeterminingFilename(first.listeners, item);
  const id = first.ports[0].posted[0].id;
  const second = fakeChrome();
  Object.assign(second.sessionValues, first.sessionValues);
  installed(second.chromeApi, second.listeners, {timers: second.fakeTimers});
  assert.deepEqual(second.ports.flatMap((port) => port.posted), [{type: 'handoff.resolve', id}]);
  second.ports[0]._emitMessage({id, ok: true, downloadId: null});
  assert.deepEqual(second.resumed, [20]);
  assert.deepEqual(second.cancelled, []);
});

test('an asynchronous native host startup failure gives the download back', () => {
  const {chromeApi, listeners, ports, resumed, fakeTimers} = fakeChrome();
  const connect = chromeApi.runtime.connectNative;
  chromeApi.runtime.connectNative = (name) => {
    const port = connect(name);
    port.acknowledgeHandoffHello = false;
    return port;
  };
  installed(chromeApi, listeners, {timers: fakeTimers});
  const item = {id: 20, url: 'https://example.com/i.zip', state: 'in_progress'};
  emitDownloadCreated(listeners, item);
  const state = emitDeterminingFilename(listeners, item);
  chromeApi.runtime.lastError = {message: 'Specified native messaging host not found.'};
  ports[0]._emitDisconnect();
  chromeApi.runtime.lastError = null;
  assert.deepEqual(ports[0].posted, []);
  assert.deepEqual(resumed, [20]);
  assert.equal(state.suggestCount, 1);
  assert.equal(ports.length, 1);
});

test('a handoff the native host cannot start gives the download back', () => {
  const {chromeApi, listeners, cancelled, erased, resumed, notifications,
    fakeTimers, liveTimer} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  chromeApi.runtime.connectNative = () => {
    throw new Error('native host missing');
  };
  emitDownloadCreated(listeners, {
    id: 20,
    url: 'https://example.com/i.zip',
    filename: 'i.zip',
    state: 'in_progress',
  });
  const state = emitDeterminingFilename(listeners, {
    id: 20,
    url: 'https://example.com/i.zip',
    filename: 'i.zip',
    state: 'in_progress',
  });
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(resumed, [20]);
  assert.equal(state.suggestCount, 1);
  assert.equal(notifications.length, 1);
  assert.equal(notifications[0].title, 'PDM download failed');
  // Nothing is left pending to fire on a download PDM never heard of.
  assert.equal(liveTimer(), false);
});

test('a handoff in flight when interception is turned off gives the download back', () => {
  const {chromeApi, listeners, ports, ports: allPorts, cancelled, erased,
    resumed, notifications, fakeTimers} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  const item = {
    id: 21,
    url: 'https://example.com/j.zip',
    filename: 'j.zip',
    state: 'in_progress',
  };
  emitDownloadCreated(listeners, item);
  const state = emitDeterminingFilename(listeners, item);
  assert.equal(ports.length, 1);
  emitMessage(listeners, {type: 'intercept.set', enabled: false});
  assert.deepEqual(resumed, []);
  const id = ports[0].posted[0].id;
  assert.deepEqual(ports[1].posted, [{type: 'handoff.resolve', id}]);
  ports[1]._emitMessage({id, ok: true, downloadId: null});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(resumed, [21]);
  assert.equal(state.suggestCount, 1);
  assert.equal(notifications.length, 1);
  assert.equal(allPorts[0].disconnected, true);
  // PDM answering late must not cancel the browser download now.
  allPorts[0]._emitMessage({id: allPorts[0].posted[0].id, ok: true, downloadId: 'dl-7'});
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
});

test('determiningFilename is not deferred for a download that was never held', () => {
  const {chromeApi, listeners, ports, cancelled} = fakeChrome();
  installed(chromeApi, listeners);
  const {deferred, suggested} = emitDeterminingFilename(listeners, {
    id: 12,
    url: 'https://example.com/b.zip',
    filename: 'b.zip',
    state: 'in_progress',
  });
  assert.equal(deferred, false);
  assert.equal(suggested, false);
  assert.deepEqual(cancelled, []);
  assert.equal(ports.length, 0);
});

test('turning interception off after the hold releases the download', () => {
  const {chromeApi, listeners, ports, cancelled, paused, resumed} =
    fakeChrome();
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 13,
    url: 'https://example.com/c.zip',
    filename: 'c.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, [13]);
  // The user flips interception off before the filename is
  // determined.
  emitMessage(listeners, {type: 'intercept.set', enabled: false});
  const {deferred} = emitDeterminingFilename(listeners, {
    id: 13,
    url: 'https://example.com/c.zip',
    filename: 'c.zip',
    state: 'in_progress',
  });
  assert.equal(deferred, false);
  assert.deepEqual(cancelled, []);
  assert.deepEqual(resumed, [13]);
  assert.equal(ports.length, 0);
});

test('without onDeterminingFilename, created hands off before cancelling', () => {
  const {chromeApi, listeners, ports, paused, cancelled, erased, resumed,
    fakeTimers} = fakeChrome();
  // Firefox has no determiningFilename event: the two-stage flow is
  // unavailable, so the handoff starts in onCreated. The browser
  // download is still paused first and only cancelled once PDM
  // accepts it.
  delete chromeApi.downloads.onDeterminingFilename;
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 14,
    url: 'https://example.com/d.zip',
    filename: 'd.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, [14]);
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].type, 'handoff.create');
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, downloadId: 'dl-8'});
  assert.deepEqual(cancelled, [14]);
  assert.deepEqual(erased, [{id: 14}]);
  assert.deepEqual(resumed, []);
});

test('without onDeterminingFilename, a rejected handoff keeps the download', () => {
  const {chromeApi, listeners, ports, paused, cancelled, erased, resumed,
    fakeTimers} = fakeChrome();
  delete chromeApi.downloads.onDeterminingFilename;
  installed(chromeApi, listeners, {timers: fakeTimers});
  emitDownloadCreated(listeners, {
    id: 15,
    url: 'https://example.com/e.zip',
    filename: 'e.zip',
    state: 'in_progress',
  });
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: false,
    message: 'Engine is not running',
  });
  assert.deepEqual(paused, [15]);
  assert.deepEqual(cancelled, []);
  assert.deepEqual(erased, []);
  assert.deepEqual(resumed, [15]);
});

test('media.found stores items per tab and media.list returns them', () => {
  const {chromeApi, listeners, setActiveTabId} = fakeChrome();
  installed(chromeApi, listeners);
  emitMessage(
    listeners,
    {
      type: 'media.found',
      items: [{url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'}],
    },
    {tab: {id: 3}},
  );
  emitMessage(
    listeners,
    {
      type: 'media.found',
      items: [{url: 'https://cdn.example.com/song.mp3', fileName: 'song.mp3', type: 'audio'}],
    },
    {tab: {id: 4}},
  );
  setActiveTabId(3);
  const reply = emitMessage(listeners, {type: 'media.list'});
  assert.deepEqual(reply.response(), {
    items: [{url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'}],
  });
});

test('media.list returns an empty list when the tab has no media', () => {
  const {chromeApi, listeners} = fakeChrome();
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {type: 'media.list'});
  assert.deepEqual(reply.response(), {items: []});
});

test('media.download posts a download.create to PDM', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {
    type: 'media.download',
    url: 'https://cdn.example.com/clip.mp4',
    fileName: 'clip.mp4',
  });
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].type, 'download.create');
  assert.equal(ports[0].posted[0].url, 'https://cdn.example.com/clip.mp4');
  assert.equal(ports[0].posted[0].fileName, 'clip.mp4');
  // The popup must wait for PDM, not for the forward: the answer
  // arrives only when the native host answers.
  assert.equal(reply.async, true);
  assert.equal(reply.response(), undefined);
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: true,
    downloadId: 'dl-5',
  });
  assert.deepEqual(reply.response(), {ok: true});
});

test('media.download forwards a native failure to the popup', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {
    type: 'media.download',
    url: 'https://cdn.example.com/clip.mp4',
    fileName: 'clip.mp4',
  });
  ports[0]._emitMessage({
    id: ports[0].posted[0].id,
    ok: false,
    code: 'internal',
    message: 'Engine is not running',
  });
  assert.equal(reply.async, true);
  assert.deepEqual(reply.response(), {
    ok: false,
    code: 'internal',
    message: 'Engine is not running',
  });
});

test('media.download answers a disconnect so the popup does not wait forever', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {
    type: 'media.download',
    url: 'https://cdn.example.com/clip.mp4',
    fileName: 'clip.mp4',
  });
  chromeApi.runtime.lastError = {message: 'No such native host'};
  ports[0]._emitDisconnect();
  const response = reply.response();
  assert.equal(response.ok, false);
  assert.equal(response.code, 'connection-closed');
});

test('media.download forwards the referrer', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  emitMessage(listeners, {
    type: 'media.download',
    url: 'https://cdn.example.com/clip.mp4',
    fileName: 'clip.mp4',
    referrer: 'https://example.com/watch',
  });
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].referrer, 'https://example.com/watch');
});

test('closing a tab clears its stored media', () => {
  const {chromeApi, listeners, setActiveTabId} = fakeChrome();
  installed(chromeApi, listeners);
  emitMessage(
    listeners,
    {
      type: 'media.found',
      items: [{url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'}],
    },
    {tab: {id: 5}},
  );
  assert.equal(listeners.tabRemoved.length, 1);
  listeners.tabRemoved[0](5);
  setActiveTabId(5);
  const reply = emitMessage(listeners, {type: 'media.list'});
  assert.deepEqual(reply.response(), {items: []});
});

test('same-document navigation repopulates unchanged media after the tab cache is cleared', () => {
  const {chromeApi, listeners, sessionValues, setActiveTabUrl} = fakeChrome();
  const first = 'https://example.com/watch/1';
  const next = 'https://example.com/watch/2';
  const video = {tagName: 'VIDEO', getAttribute: (name) => name === 'src' ? 'movie.mp4' : null,
    querySelectorAll: () => [], videoWidth: 1280, videoHeight: 720};
  const document = {baseURI: 'https://example.com/', location: {href: first}, addEventListener() {},
    querySelectorAll: (selector) => selector === 'video, audio' ? [video] : []};
  const contentListeners = [];
  const contentRuntime = {id: 'test', onMessage: {addListener: (fn) => contentListeners.push(fn)},
    sendMessage: (message) => emitMessage(listeners, message, {tab: {id: 1}})};
  const requests = [];
  chromeApi.tabs.sendMessage = (tabId, message, options, callback) => {
    requests.push({tabId, message, options});
    assert.deepEqual(sessionValues.mediaByTab, {});
    for (const listener of contentListeners) listener(message, {id: 'test'});
    callback();
  };
  installed(chromeApi, listeners);
  setActiveTabUrl(first);
  require('node:vm').runInNewContext(require('node:fs').readFileSync(require.resolve('../content.js'), 'utf8'), {
    document, URL, chrome: {runtime: contentRuntime},
  });
  assert.equal(emitMessage(listeners, {type: 'media.list'}).response().items[0].height, 720);
  let commitClear;
  const setSession = chromeApi.storage.session.set;
  chromeApi.storage.session.set = (items, done) => {
    chromeApi.storage.session.set = setSession;
    commitClear = () => setSession(items, done);
  };
  setActiveTabUrl(next);
  document.location.href = next;
  for (const listener of listeners.tabUpdated) listener(1, {url: next});
  assert.ok(commitClear);
  assert.deepEqual(requests, []);
  commitClear();
  assert.deepEqual(requests, [{tabId: 1, message: {type: 'media.rescan', url: next}, options: {frameId: 0}}]);
  const {items} = emitMessage(listeners, {type: 'media.list'}).response();
  assert.equal(items.length, 1);
  assert.equal(items[0].url, 'https://example.com/movie.mp4');
  assert.equal(items[0].height, 720);
});

test('media.found persists items in chrome.storage.session', () => {
  const {chromeApi, listeners, sessionValues} = fakeChrome();
  installed(chromeApi, listeners);
  const items = [
    {url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'},
  ];
  emitMessage(listeners, {type: 'media.found', items}, {tab: {id: 3}});
  assert.deepEqual(sessionValues.mediaByTab, {'3': items});
});

test('media.list reads items stored before the worker started', () => {
  const {chromeApi, listeners, sessionValues, setActiveTabId} = fakeChrome();
  // A previous worker run stored media; this run starts with an
  // empty in-memory state, like a service worker waking from sleep.
  sessionValues.mediaByTab = {
    '7': [
      {url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'},
    ],
  };
  installed(chromeApi, listeners);
  setActiveTabId(7);
  const reply = emitMessage(listeners, {type: 'media.list'});
  assert.deepEqual(reply.response(), {
    items: [
      {url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'},
    ],
  });
});

test('closing a tab clears its media from chrome.storage.session', () => {
  const {chromeApi, listeners, sessionValues} = fakeChrome();
  installed(chromeApi, listeners);
  emitMessage(
    listeners,
    {
      type: 'media.found',
      items: [
        {url: 'https://cdn.example.com/clip.mp4', fileName: 'clip.mp4', type: 'video'},
      ],
    },
    {tab: {id: 5}},
  );
  assert.equal(listeners.tabRemoved.length, 1);
  listeners.tabRemoved[0](5);
  assert.deepEqual(sessionValues.mediaByTab, {});
});

test('a download created before the stored setting loads is not intercepted', () => {
  const {chromeApi, listeners, ports, cancelled, paused, storageValues} =
    fakeChrome();
  storageValues.pdmIntercept = false;
  // The storage callback has not run yet: the worker just woke up.
  let pendingGet = null;
  chromeApi.storage.local.get = (defaults, cb) => {
    pendingGet = () => cb({...defaults, ...storageValues});
  };
  installed(chromeApi, listeners);
  assert.notEqual(pendingGet, null);
  emitDownloadCreated(listeners, {
    id: 21,
    url: 'https://example.com/e.zip',
    filename: 'e.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, []);
  assert.deepEqual(cancelled, []);
  assert.equal(ports.length, 0);
  // Once the stored value arrives, interception stays off.
  pendingGet();
  emitDownloadCreated(listeners, {
    id: 22,
    url: 'https://example.com/f.zip',
    filename: 'f.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, []);
  assert.equal(ports.length, 0);
});

test('a download created before the stored setting loads waits for the stored value', () => {
  const {chromeApi, listeners, ports, paused, storageValues} = fakeChrome();
  storageValues.pdmIntercept = true;
  let pendingGet = null;
  chromeApi.storage.local.get = (defaults, cb) => {
    pendingGet = () => cb({...defaults, ...storageValues});
  };
  installed(chromeApi, listeners);
  emitDownloadCreated(listeners, {
    id: 23,
    url: 'https://example.com/g.zip',
    filename: 'g.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, []);
  assert.equal(ports.length, 0);
  pendingGet();
  emitDownloadCreated(listeners, {
    id: 24,
    url: 'https://example.com/h.zip',
    filename: 'h.zip',
    state: 'in_progress',
  });
  assert.deepEqual(paused, [24]);
});

test('intercept.get answers from storage while the setting is still loading', () => {
  const {chromeApi, listeners, storageValues} = fakeChrome();
  storageValues.pdmIntercept = false;
  let pendingGet = null;
  chromeApi.storage.local.get = (defaults, cb) => {
    pendingGet = () => cb({...defaults, ...storageValues});
  };
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {type: 'intercept.get'});
  assert.equal(reply.async, true);
  assert.equal(reply.response(), undefined);
  pendingGet();
  assert.deepEqual(reply.response(), {enabled: false, excludedSites: []});
});

test('intercept get and set round-trip through storage', () => {
  const {chromeApi, listeners, storageValues} = fakeChrome();
  installed(chromeApi, listeners);
  let reply = emitMessage(listeners, {type: 'intercept.get'});
  assert.deepEqual(reply.response(), {enabled: true, excludedSites: []});
  reply = emitMessage(listeners, {type: 'intercept.set', enabled: false});
  assert.deepEqual(reply.response(), {ok: true});
  assert.equal(storageValues.pdmIntercept, false);
  reply = emitMessage(listeners, {type: 'intercept.get'});
  assert.deepEqual(reply.response(), {enabled: false, excludedSites: []});
});

test('the extension options tab can read and write settings without gaining download access', async () => {
  const f = withPlaylistCapture();
  const optionsUrl = 'chrome-extension://pdm/options.html';
  f.chromeApi.runtime.getURL = (file) => `chrome-extension://pdm/${file}`;
  const sender = {url: optionsUrl, tab: {id: 5}};
  const send = (message) => emitMessage(f.listeners, message, sender);
  assert.equal(send({type: 'intercept.get'}).response()?.enabled, true);
  assert.deepEqual(send({type: 'intercept.set', enabled: false}).response(), {ok: true});
  assert.equal((await send({type: 'playlist.capture.set', enabled: false}).completed).enabled, false);
  assert.deepEqual((await send({type: 'intercept.exclusions.update', action: 'add', site: 'example.test'}).completed).excludedSites,
    ['example.test']);
  assert.equal(send({type: 'playlist.download', candidateId: 'opaque'}).response(), undefined);
  assert.equal(emitMessage(f.listeners, {type: 'intercept.get'}, {
    tab: {id: 6}, url: 'https://example.test/options.html',
  }).response(), undefined);
});

const updateSite = (listeners, action, site, sender) => emitMessage(listeners,
  {type: 'intercept.exclusions.update', action, site}, sender);

test('a closed exclusion reply channel does not reject the saved edit or send a second reply', async () => {
  const f = fakeChrome();
  installed(f.chromeApi, f.listeners);
  const replies = [];
  const asyncReply = f.listeners.message[0](
    {type: 'intercept.exclusions.update', action: 'add', site: 'closed.test'}, {}, (reply) => {
      replies.push(reply);
      throw new Error('Reply channel closed');
    },
  );
  assert.equal(asyncReply, true);
  await drainBrowserCallbacks();
  assert.deepEqual(replies, [{ok: true, excludedSites: ['closed.test'], syncPending: true}]);
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['closed.test']);
});

function exclusionDownload(id, url, extra) {
  return {id, url, filename: 'file.zip', state: 'in_progress', ...extra};
}

test('exclusions normalize, deduplicate, persist across startup and can be removed', async () => {
  const f = fakeChrome();
  installed(f.chromeApi, f.listeners);
  const first = updateSite(f.listeners, 'add', ' https://Files.Example.COM.:8443/docs?q=1 ');
  const second = updateSite(f.listeners, 'add', 'another.example');
  assert.equal(first.async, true);
  assert.equal(second.async, true);
  assert.deepEqual(await first.completed, {ok: true, syncPending: true, excludedSites: ['files.example.com']});
  assert.deepEqual(await second.completed, {ok: true, syncPending: true, excludedSites: ['files.example.com', 'another.example']});
  assert.deepEqual(await updateSite(f.listeners, 'add', 'FILES.example.com').completed,
    {ok: true, syncPending: true, excludedSites: ['files.example.com', 'another.example']});

  const restarted = fakeChrome();
  Object.assign(restarted.storageValues, f.storageValues);
  installed(restarted.chromeApi, restarted.listeners);
  const info = emitMessage(restarted.listeners, {type: 'intercept.get'}).response();
  assert.deepEqual(info, {enabled: true, syncPending: true, excludedSites: ['files.example.com', 'another.example']});
  const item = exclusionDownload(1, 'https://files.example.com/file.zip');
  emitDownloadCreated(restarted.listeners, item);
  assert.deepEqual(restarted.paused, []);
  assert.deepEqual(await updateSite(restarted.listeners, 'remove', 'files.example.com').completed,
    {ok: true, syncPending: true, excludedSites: ['another.example']});
  emitDownloadCreated(restarted.listeners, exclusionDownload(2, item.url));
  assert.deepEqual(restarted.paused, [2]);
});

test('exclusions reject malformed input and updates from content scripts', async () => {
  const {chromeApi, listeners, storageValues} = fakeChrome();
  installed(chromeApi, listeners);
  for (const site of ['', 'https://', '*.example.com', 'ftp://example.com', 'bad host',
    'https://example.com@other.example', 'https://@other.example', 'file:///etc/hosts']) {
    const reply = updateSite(listeners, 'add', site);
    assert.deepEqual(reply.response(), {ok: false, code: 'invalid-site'}, site);
  }
  assert.equal(updateSite(listeners, 'add', 'example.com', {tab: {id: 2}}).response(), undefined);
  assert.equal(storageValues.pdmExcludedSites, undefined);
});

test('excluded sources and download hosts stay in Chromium and Firefox', () => {
  for (const twoStage of [true, false]) {
    const f = fakeChrome();
    f.storageValues.pdmExcludedSites = ['files.example.com'];
    if (!twoStage) delete f.chromeApi.downloads.onDeterminingFilename;
    installed(f.chromeApi, f.listeners);
    const items = [
      exclusionDownload(1, 'https://files.example.com/d.zip'),
      exclusionDownload(2, 'https://cdn.files.example.com./d.zip'),
      exclusionDownload(3, 'https://cdn.other.example/d.zip', {referrer: 'https://files.example.com/page'}),
      exclusionDownload(4, 'https://cdn.other.example/redirect', {finalUrl: 'https://files.example.com/d.zip'}),
    ];
    for (const item of items) {
      emitDownloadCreated(f.listeners, item);
      if (twoStage) assert.equal(emitDeterminingFilename(f.listeners, item).deferred, false);
    }
    assert.deepEqual(f.paused, []);
    assert.deepEqual(f.cancelled, []);
    assert.deepEqual(f.ports, []);

    f.setActiveTabUrl('https://files.example.com/');
    const other = exclusionDownload(5, 'https://fake-files.example.com/d.zip');
    emitDownloadCreated(f.listeners, other);
    if (twoStage) assert.equal(emitDeterminingFilename(f.listeners, other).deferred, true);
    assert.deepEqual(f.paused, [5]);
    assert.equal(f.ports[0].posted[0].type, 'handoff.create');
  }
});

test('a final URL known at the filename stage releases the held download without sending', () => {
  const f = fakeChrome();
  f.storageValues.pdmExcludedSites = ['files.example.com'];
  installed(f.chromeApi, f.listeners);
  const item = exclusionDownload(1, 'https://other.example/d.zip');
  emitDownloadCreated(f.listeners, item);
  assert.deepEqual(f.paused, [1]);
  const state = emitDeterminingFilename(f.listeners, {...item, finalUrl: 'https://files.example.com/d.zip'});
  assert.equal(state.deferred, false);
  assert.deepEqual(f.resumed, [1]);
  assert.deepEqual(f.ports, []);
});

test('adding an exclusion releases an unsent hold and reconciles a posted handoff', async () => {
  const f = fakeChrome();
  installed(f.chromeApi, f.listeners);
  const item = exclusionDownload(1, 'https://files.example.com/d.zip');
  const unsent = {...item, id: 2};
  emitDownloadCreated(f.listeners, item);
  const state = emitDeterminingFilename(f.listeners, item);
  emitDownloadCreated(f.listeners, unsent);
  const id = f.ports[0].posted[0].id;
  const update = updateSite(f.listeners, 'add', 'files.example.com');
  assert.equal(update.async, true);
  await update.completed;
  assert.deepEqual(f.resumed, [2]);
  assert.equal(emitDeterminingFilename(f.listeners, unsent).deferred, false);
  assert.deepEqual(f.ports[1].posted, [{type: 'handoff.resolve', id}]);
  f.ports[1]._emitMessage({id, ok: true, downloadId: null});
  assert.deepEqual(f.resumed, [2, 1]);
  assert.equal(state.suggestCount, 1);
});

test('a failed exclusion save does not enable an unsaved rule', async () => {
  const f = fakeChrome();
  installed(f.chromeApi, f.listeners);
  f.chromeApi.storage.local.set = (_, cb) => {
    f.chromeApi.runtime.lastError = {message: 'write denied'};
    cb();
    f.chromeApi.runtime.lastError = null;
  };
  const result = updateSite(f.listeners, 'add', 'files.example.com');
  assert.equal(result.async, true);
  assert.deepEqual(await result.completed, {ok: false, code: 'storage-unavailable'});
  emitDownloadCreated(f.listeners, exclusionDownload(1, 'https://files.example.com/d.zip'));
  assert.deepEqual(f.paused, [1]);
});

test('a failed startup settings read leaves automatic downloads in the browser', () => {
  const f = fakeChrome();
  f.chromeApi.storage.local.get = (_, cb) => {
    f.chromeApi.runtime.lastError = {message: 'read denied'};
    cb();
    f.chromeApi.runtime.lastError = null;
  };
  installed(f.chromeApi, f.listeners);
  emitDownloadCreated(f.listeners, exclusionDownload(1, 'https://files.example.com/d.zip'));
  assert.deepEqual(f.paused, []);
  assert.deepEqual(f.ports, []);
});

test('a manual context-menu download remains available on an excluded site', () => {
  const f = fakeChrome();
  f.storageValues.pdmExcludedSites = ['files.example.com'];
  installed(f.chromeApi, f.listeners);
  f.listeners.clicked[0]({linkUrl: 'https://files.example.com/d.zip', pageUrl: 'https://files.example.com/'});
  assert.equal(f.ports[0].posted[0].type, 'download.create');
});

test('exclusion updates during worker wake-up wait for startup storage load', async () => {
  const f = fakeChrome();
  f.storageValues.pdmExcludedSites = ['existing.example'];
  let finishGet;
  f.chromeApi.storage.local.get = (defaults, cb) => {
    finishGet = () => cb({...defaults, ...f.storageValues});
  };
  installed(f.chromeApi, f.listeners);
  const update = updateSite(f.listeners, 'add', 'files.example.com');
  assert.equal(update.async, true);
  // Let microtasks run before storage.local.get returns on a later tick.
  await Promise.resolve();
  finishGet();
  assert.deepEqual(await update.completed, {
    ok: true, syncPending: true,
    excludedSites: ['existing.example', 'files.example.com'],
  });
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['existing.example', 'files.example.com']);
});

test('storage changes during startup load win over stale snapshot and ignore corrupt non-array values', () => {
  const f = fakeChrome();
  const staleSnapshot = {pdmIntercept: true, pdmExcludedSites: ['old.example']};
  let finishGet;
  let onStorageChanged;
  f.chromeApi.storage.local.get = (_defaults, cb) => {
    finishGet = () => cb(staleSnapshot);
  };
  const origAdd = f.chromeApi.storage.onChanged.addListener;
  f.chromeApi.storage.onChanged.addListener = (fn) => {
    onStorageChanged = fn;
    origAdd(fn);
  };
  installed(f.chromeApi, f.listeners);
  onStorageChanged({
    pdmIntercept: {newValue: false},
    pdmExcludedSites: {newValue: ['newer.example']},
  }, 'local');
  finishGet();
  assert.deepEqual(emitMessage(f.listeners, {type: 'intercept.get'}).response(), {
    enabled: false,
    excludedSites: ['newer.example'],
  });
  assert.doesNotThrow(() => {
    onStorageChanged({pdmExcludedSites: {newValue: 'corrupt'}}, 'local');
  });
  assert.deepEqual(emitMessage(f.listeners, {type: 'intercept.get'}).response(), {
    enabled: false,
    excludedSites: ['newer.example'],
  });
});

test('ytdlp.probe posts a probe message with the tab cookies and the tab url as referrer', () => {
  const {chromeApi, listeners, ports, cookies, cookieRequests, setActiveTabUrl} = fakeChrome();
  cookies.push({name: 'session', value: 'abc'}, {name: 'pref', value: 'x'});
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe1');
  const reply = emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(reply.async, true);
  assert.equal(reply.response(), undefined);
  assert.equal(ports.length, 1);
  assert.equal(ports[0].name, 'com.ponta.pdm');
  assert.deepEqual(cookieRequests, ['https://www.youtube.com/watch?v=probe1']);
  assert.equal(ports[0].posted.length, 1);
  const message = ports[0].posted[0];
  assert.equal(message.type, 'ytdlp.probe');
  assert.equal(message.url, 'https://www.youtube.com/watch?v=probe1');
  assert.equal(message.cookie, 'session=abc; pref=x');
  assert.equal(message.referrer, 'https://www.youtube.com/watch?v=probe1');
  assert.equal(typeof message.id, 'string');
});

test('ytdlp.probe forwards the host reply to the popup', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl} = fakeChrome();
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe2');
  const reply = emitMessage(listeners, {type: 'ytdlp.probe'});
  const message = ports[0].posted[0];
  const probe = {
    supported: true,
    title: 'Some video',
    formats: [{formatId: '18', ext: 'mp4', vcodec: 'avc1', acodec: 'mp4a'}],
  };
  ports[0]._emitMessage({id: message.id, ok: true, probe});
  assert.deepEqual(reply.response(), {ok: true, probe});
  assert.equal(ports[0].disconnected, true);
});

test('ytdlp.probe forwards a host error as ok false', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl} = fakeChrome();
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe3');
  const reply = emitMessage(listeners, {type: 'ytdlp.probe'});
  const message = ports[0].posted[0];
  ports[0]._emitMessage({
    id: message.id,
    ok: false,
    code: 'yt-dlp-unsupported',
    message: 'Unsupported URL',
  });
  assert.deepEqual(reply.response(), {
    ok: false,
    code: 'yt-dlp-unsupported',
    message: 'Unsupported URL',
  });
});

test('two concurrent probes for the same url post once', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl} = fakeChrome();
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe4');
  const first = emitMessage(listeners, {type: 'ytdlp.probe'});
  const second = emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted.length, 1);
  const probe = {supported: false, errorCode: 'yt-dlp-unsupported'};
  ports[0]._emitMessage({id: ports[0].posted[0].id, ok: true, probe});
  assert.deepEqual(first.response(), {ok: true, probe});
  assert.deepEqual(second.response(), {ok: true, probe});
});

test('a silent probe times out for every waiter and can be retried', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl, fakeTimers, fireTimer} = fakeChrome();
  installed(chromeApi, listeners, {timers: fakeTimers});
  setActiveTabUrl('https://www.youtube.com/watch?v=silent');
  const first = emitMessage(listeners, {type: 'ytdlp.probe'});
  const second = emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(ports.length, 1);
  fireTimer();
  assert.equal(first.response()?.code, 'timeout');
  assert.deepEqual(first.response(), second.response());
  assert.equal(ports[0].disconnected, true);
  emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(ports.length, 2);
});

test('ytdlp.download posts download.create with ytDlpFormat', () => {
  const {chromeApi, listeners, ports, cookies, cookieRequests} = fakeChrome();
  cookies.push({name: 'session', value: 'abc'});
  installed(chromeApi, listeners);
  const reply = emitMessage(listeners, {
    type: 'ytdlp.download',
    url: 'https://www.youtube.com/watch?v=probe5',
    formatId: '137',
    fileName: 'Some video.mp4',
    referrer: 'https://www.youtube.com/watch?v=probe5',
  });
  assert.equal(ports.length, 1);
  assert.deepEqual(cookieRequests, ['https://www.youtube.com/watch?v=probe5']);
  const message = ports[0].posted[0];
  assert.equal(message.type, 'download.create');
  assert.equal(message.url, 'https://www.youtube.com/watch?v=probe5');
  assert.equal(message.fileName, 'Some video.mp4');
  assert.equal(message.referrer, 'https://www.youtube.com/watch?v=probe5');
  assert.equal(message.ytDlpFormat, '137');
  assert.equal(message.cookie, 'session=abc');
  assert.equal(reply.async, true);
  assert.equal(reply.response(), undefined);
  ports[0]._emitMessage({id: message.id, ok: true, downloadId: 'dl-6'});
  assert.deepEqual(reply.response(), {ok: true});
});

test('ytdlp.probe without an active tab answers ok false', () => {
  const {chromeApi, listeners, ports} = fakeChrome();
  installed(chromeApi, listeners);
  chromeApi.tabs.query = (queryInfo, cb) => cb([]);
  const reply = emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(reply.async, true);
  assert.deepEqual(reply.response(), {
    ok: false,
    code: 'no-active-tab',
    message: 'No active tab',
  });
  assert.equal(ports.length, 0);
});

test('ytdlp.probe still posts when the cookies API is absent', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl} = fakeChrome();
  delete chromeApi.cookies;
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe7');
  emitMessage(listeners, {type: 'ytdlp.probe'});
  assert.equal(ports.length, 1);
  assert.equal(ports[0].posted[0].type, 'ytdlp.probe');
  assert.equal('cookie' in ports[0].posted[0], false);
});

test('a probe reply with a different id is ignored', () => {
  const {chromeApi, listeners, ports, setActiveTabUrl} = fakeChrome();
  installed(chromeApi, listeners);
  setActiveTabUrl('https://www.youtube.com/watch?v=probe8');
  const reply = emitMessage(listeners, {type: 'ytdlp.probe'});
  const message = ports[0].posted[0];
  ports[0]._emitMessage({id: 'someone-else', ok: true, probe: {supported: true}});
  assert.equal(reply.response(), undefined);
  assert.equal(ports[0].disconnected, false);
  const probe = {supported: true, title: 'Some video', formats: []};
  ports[0]._emitMessage({id: message.id, ok: true, probe});
  assert.deepEqual(reply.response(), {ok: true, probe});
});

function syncBrowser(values = {}) {
  const f = fakeChrome();
  Object.assign(f.storageValues, values);
  const requests = [];
  const events = [];
  f.chromeApi.runtime.sendMessage = (message) => events.push(message);
  f.chromeApi.runtime.onStartup = {addListener: (fn) => { f.startBrowser = fn; }};
  f.chromeApi.runtime.sendNativeMessage = (_, message, done) => {
    requests.push({message, answer: (reply) => done({id: message.id, ...reply})});
  };
  setupExtension(f.chromeApi, {timers: f.fakeTimers});
  return {...f, requests, events, open: () => emitMessage(f.listeners, {type: 'intercept.get'})};
}

test('migration merges legacy sites once; desktop-only changes affect local interception', async () => {
  const f = syncBrowser({pdmExcludedSites: ['legacy.test']});
  f.open();
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 1);
  const {message, answer} = f.requests[0];
  assert.deepEqual(message, {type: 'settings.exclusions.sync', id: message.id, edits: {'legacy.test': true}});
  answer({ok: true, excludedSites: ['desktop.test', 'legacy.test']});
  await drainBrowserCallbacks();
  assert.equal(f.storageValues.pdmExclusionsMigrated, true);
  emitDownloadCreated(f.listeners, exclusionDownload(71, 'https://desktop.test/d.zip'));
  assert.deepEqual(f.paused, []);
  f.open();
  await drainBrowserCallbacks();
  assert.deepEqual(f.requests[1].message.edits, {});
  f.requests[1].answer({ok: true, excludedSites: []});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmExcludedSites, []);
});

test('offline deltas survive worker restart and retry on a successful connection', async () => {
  const f = syncBrowser({pdmExcludedSites: ['removed.test']});
  await updateSite(f.listeners, 'remove', 'removed.test').completed;
  await updateSite(f.listeners, 'add', 'new.test').completed;
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['new.test']);
  const edits = {'new.test': true, 'removed.test': false};
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, edits);
  const next = syncBrowser(f.storageValues);
  next.open();
  await drainBrowserCallbacks();
  assert.deepEqual(next.requests[0].message.edits, edits);
  next.requests[0].answer({ok: false, code: 'settings-unavailable'});
  await drainBrowserCallbacks();
  emitMessage(next.listeners, {type: 'media.download', url: 'https://a.test/song.mp3'});
  const port = next.ports[0];
  port._emitMessage({id: port.posted[0].id, ok: true});
  await drainBrowserCallbacks();
  assert.deepEqual(next.requests[1].message.edits, edits);
  next.requests[1].answer({ok: true, excludedSites: ['new.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(next.storageValues.pdmPendingExclusionEdits, {});
});

test('stale ack cannot undo a removal; failed persistence cannot acknowledge it', async () => {
  const f = syncBrowser();
  await updateSite(f.listeners, 'add', 'a.test').completed;
  await drainBrowserCallbacks();
  await updateSite(f.listeners, 'remove', 'a.test').completed;
  assert.equal(f.requests.length, 1);
  f.requests[0].answer({ok: true, excludedSites: ['a.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmExcludedSites, []);
  assert.deepEqual(f.requests[1].message.edits, {'a.test': false});
  f.chromeApi.storage.local.set = (_, cb) => {
    f.chromeApi.runtime.lastError = {message: 'quota'};
    cb();
    f.chromeApi.runtime.lastError = null;
  };
  f.requests[1].answer({ok: true, excludedSites: []});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'a.test': false});
  f.open();
  await drainBrowserCallbacks();
  assert.deepEqual(f.requests[2].message.edits, {'a.test': false});
});

test('an overlapping edit does not replay additions already acknowledged by desktop', async () => {
  const f = syncBrowser({pdmExcludedSites: ['legacy.test']});
  await updateSite(f.listeners, 'add', 'a.test').completed;
  await drainBrowserCallbacks();
  assert.deepEqual(f.requests[0].message.edits, {'legacy.test': true, 'a.test': true});
  await updateSite(f.listeners, 'add', 'b.test').completed;

  // Desktop accepted the first request, then removed both sites before the retry.
  f.requests[0].answer({ok: true, excludedSites: ['legacy.test', 'a.test', 'desktop.test']});
  await drainBrowserCallbacks();
  assert.equal(f.storageValues.pdmExclusionsMigrated, true);
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'b.test': true});
  assert.deepEqual(f.requests[1].message.edits, {'b.test': true});
  f.requests[1].answer({ok: true, excludedSites: ['b.test', 'desktop.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['b.test', 'desktop.test']);
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {});
});

test('an acknowledgement does not clear a newer edit with the same boolean value', async () => {
  const f = syncBrowser({pdmExclusionsMigrated: true});
  await updateSite(f.listeners, 'add', 'a.test').completed;
  await drainBrowserCallbacks();
  await updateSite(f.listeners, 'remove', 'a.test').completed;
  await updateSite(f.listeners, 'add', 'a.test').completed;
  f.requests[0].answer({ok: true, excludedSites: ['a.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'a.test': true});
  assert.deepEqual(f.requests[1].message.edits, {'a.test': true});
  f.requests[1].answer({ok: true, excludedSites: ['a.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {});
});

test('old host or inconsistent ack keeps pending sites; content scripts cannot change settings', async () => {
  const f = syncBrowser();
  for (const type of ['intercept.set', 'intercept.get', 'settings.exclusions.sync']) {
    assert.equal(emitMessage(f.listeners, {type, enabled: false}, {tab: {id: 3}}).response(), undefined);
  }
  await updateSite(f.listeners, 'add', 'local.test').completed;
  await drainBrowserCallbacks();
  f.requests[0].answer({ok: true, excludedSites: []});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'local.test': true});
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['local.test']);
});

test('updated HTML5 metadata notifies open popups after media is stored', async () => {
  const f = fakeChrome();
  const sent = [];
  f.chromeApi.runtime.sendMessage = (msg) => sent.push(msg.type);
  setupExtension(f.chromeApi);
  emitMessage(f.listeners, {type: 'media.found', items: [{type: 'video', height: 720}]}, {tab: {id: 1}});
  assert.ok(sent.includes('media.changed'));
  assert.equal((await emitMessage(f.listeners, {type: 'media.list'}).completed).items[0].height, 720);
});

const probeStream = (f, candidateId = 'pick-1', sender) => emitMessage(f.listeners,
  {type: 'playlist.probe', candidateId}, sender);

test('stream qualities are shared, private, validated and required for explicit selection', async () => {
  const f = withPlaylistCapture();
  assert.equal(probeStream(f, 'pick-1', {tab: {id: 1}}).async, false);
  const first = probeStream(f), second = probeStream(f);
  await drainBrowserCallbacks();
  assert.equal(f.ports.length, 1);
  const port = f.ports[0], {id} = port.posted[0];
  assert.deepEqual(port.posted, [{type: 'stream.probe', url: f.url, streamKind: 'hls', id}]);
  port._emitMessage({id, ok: true, heights: [720, 1080, 720, -1, 3.5, 16385, '480'], diagnostics: f.url});
  for (const request of [first, second, probeStream(f)]) {
    assert.deepEqual(await request.completed, {ok: true, heights: [1080, 720]});
  }
  for (const height of [480, '720', null, 720.5, 0]) {
    const result = await emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1', height}).completed;
    assert.equal(result.ok, false);
  }
  assert.equal(f.ports.length, 1);
  const sent = emitMessage(f.listeners, {type: 'playlist.download', candidateId: 'pick-1', height: 720});
  await drainBrowserCallbacks();
  const download = f.ports[1], request = download.posted[0];
  assert.deepEqual(request, {type: 'stream.download', id: request.id, url: f.url, streamKind: 'hls', height: 720});
  assert.deepEqual(f.cookieRequests, []);
  download._emitMessage({id: request.id, ok: true});
  assert.deepEqual(await sent.completed, {ok: true});
});

for (const reason of ['expiry', 'tab', 'permission', 'capture', 'disconnect', 'timeout', 'failure']) {
  test(`stream probe drops private or stale results after ${reason}`, async () => {
    const f = withPlaylistCapture();
    const read = probeStream(f);
    await drainBrowserCallbacks();
    assert.equal(f.ports.length, 1);
    const port = f.ports[0];
    if (reason === 'expiry') f.sessionValues['pdmPlaylists:1'].items[0].lastSeenAt = 0;
    if (reason === 'tab') { f.setActiveTabId(2); f.setActiveTabId(1); }
    if (reason === 'permission') f.revoke();
    if (reason === 'capture') await emitMessage(f.listeners, {type: 'playlist.capture.set', enabled: false}).completed;
    if (reason === 'disconnect') port._emitDisconnect();
    if (reason === 'timeout') f.fireTimer();
    port._emitMessage({id: port.posted[0].id, ok: reason !== 'failure', heights: [480], message: f.url});
    assert.deepEqual(await read.completed, {ok: false});
  });
}

test('DASH empty results can be retried; bound simultaneous probes', async () => {
  const f = withPlaylistCapture();
  const items = f.sessionValues['pdmPlaylists:1'].items;
  items[0].streamKind = 'dash';
  for (const id of ['two', 'three']) items.push({...items[0], id, url: f.url + id});
  const results = ['pick-1', 'two', 'three'].map((id) => probeStream(f, id));
  await drainBrowserCallbacks();
  assert.equal(f.ports.length, 2);
  assert.equal(f.ports[0].posted[0].streamKind, 'dash');
  for (const port of f.ports) port._emitMessage({id: port.posted[0].id, ok: true, heights: []});
  assert.deepEqual(await results[0].completed, {ok: true, heights: []});
  const retry = probeStream(f);
  await drainBrowserCallbacks();
  const port = f.ports.at(-1);
  port._emitMessage({id: port.posted[0].id, ok: true, heights: [720]});
  assert.deepEqual(await retry.completed, {ok: true, heights: [720]});
});

test('a silent host cannot block future sync or apply an expired acknowledgement', async () => {
  const f = syncBrowser();
  await updateSite(f.listeners, 'add', 'pending.test').completed;
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 1);
  f.fireTimer();
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'pending.test': true});
  f.open();
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 2);
  f.requests[1].answer({ok: true, excludedSites: ['pending.test', 'new.test']});
  await drainBrowserCallbacks();
  f.requests[0].answer({ok: true, excludedSites: ['pending.test', 'old.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['pending.test', 'new.test']);
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {});
});

test('an exclusion sync setup failure leaves edits available for the next sync', async () => {
  const f = syncBrowser();
  const setTimeout = f.fakeTimers.setTimeout;
  f.fakeTimers.setTimeout = () => {
    f.fakeTimers.setTimeout = setTimeout;
    throw new Error('Could not schedule reply timeout');
  };
  await updateSite(f.listeners, 'add', 'pending.test').completed;
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 0);
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {'pending.test': true});

  f.open();
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 1);
  assert.deepEqual(f.requests[0].message.edits, {'pending.test': true});
  f.requests[0].answer({ok: true, excludedSites: ['pending.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {});
});

test('failed exclusion notifications do not block saved edits or their acknowledgements', async () => {
  const f = syncBrowser();
  f.chromeApi.runtime.sendMessage = () => { throw new Error('Could not notify settings pages'); };
  const reply = await updateSite(f.listeners, 'add', 'first.test').completed;
  assert.deepEqual(reply, {ok: true, excludedSites: ['first.test'], syncPending: true});
  await drainBrowserCallbacks();
  f.requests[0].answer({ok: true, excludedSites: ['first.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmPendingExclusionEdits, {});

  assert.equal((await updateSite(f.listeners, 'add', 'second.test').completed).ok, true);
  await drainBrowserCallbacks();
  assert.deepEqual(f.requests[1].message.edits, {'second.test': true});
});

test('browser startup reads desktop even when no browser rules exist', async () => {
  const f = syncBrowser();
  f.startBrowser();
  await drainBrowserCallbacks();
  assert.deepEqual(f.requests[0].message.edits, {});
  f.requests[0].answer({ok: true, excludedSites: ['desktop.test']});
  await drainBrowserCallbacks();
  assert.deepEqual(f.storageValues.pdmExcludedSites, ['desktop.test']);
});

test('other popups receive local edits immediately even if the desktop is silent', async () => {
  const f = syncBrowser();
  await updateSite(f.listeners, 'add', 'local.test').completed;
  await drainBrowserCallbacks();
  assert.ok(f.events.some((event) => event.type === 'exclusions.changed' &&
    event.syncPending && event.excludedSites.includes('local.test')));
});

test('a successful connection retries a legacy migration after worker restart', async () => {
  const f = syncBrowser({pdmExcludedSites: ['legacy.test']});
  emitMessage(f.listeners, {type: 'media.download', url: 'https://example.test/song.mp3'});
  const port = f.ports[0];
  port._emitMessage({id: port.posted[0].id, ok: true});
  await drainBrowserCallbacks();
  assert.equal(f.requests.length, 1);
  assert.deepEqual(f.requests[0].message.edits, {'legacy.test': true});
});
