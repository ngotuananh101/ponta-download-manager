const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createPlaylistCapture} = require('../playlist_capture.js');

function event() {
  const callbacks = new Set();
  return {
    addListener(fn) { callbacks.add(fn); },
    fire(...args) { for (const fn of callbacks) fn(...args); },
  };
}

function fixture({firefox = false, stored = {}, local = {}, granted = true} = {}) {
  let now = 1000;
  let requestId = 0;
  const chrome = {
    permissions: {
      contains: (_, cb) => queueMicrotask(() => cb(granted)),
      onAdded: event(),
      onRemoved: event(),
    },
    tabs: {
      get: (id, cb) => queueMicrotask(() => cb({id, incognito: id === 9})),
      onRemoved: event(),
      onReplaced: event(),
    },
    webNavigation: Object.fromEntries(['onBeforeNavigate', 'onCommitted',
      'onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onErrorOccurred']
      .map((name) => [name, event()])),
    webRequest: Object.fromEntries(['onBeforeRequest', 'onHeadersReceived',
      'onCompleted', 'onErrorOccurred'].map((name) => [name, event()])),
    storage: {
      local: {
        get: (key, cb) => queueMicrotask(() => cb({[key]: local[key]})),
        set: (values, cb) => queueMicrotask(() => { Object.assign(local, values); cb(); }),
      },
      session: {
        get: (key, cb) => queueMicrotask(() => cb(key == null ? structuredClone(stored)
          : {[key]: structuredClone(stored[key])})),
        set: (values, cb) => queueMicrotask(() => { Object.assign(stored, structuredClone(values)); cb(); }),
        remove: (keys, cb) => queueMicrotask(() => { for (const key of [].concat(keys)) delete stored[key]; cb(); }),
      },
    },
  };
  const page = 'https://page.example/player';
  const capture = createPlaylistCapture(chrome, {now: () => now});
  capture.setup();
  function nav(name, tabId = 7, overrides) {
    chrome.webNavigation[name].fire({tabId, frameId: 0, url: page, timeStamp: now,
      ...(!firefox && {documentId: 'doc-1', documentLifecycle: 'active'}), ...overrides});
  }
  function begin(overrides) {
    const req = {requestId: String(++requestId), tabId: 7, frameId: 0, timeStamp: now,
      method: 'GET', type: 'xmlhttprequest', url: 'https://media.example/manifest?sig=test',
      ...(firefox ? {documentUrl: page} : {documentId: 'doc-1', documentLifecycle: 'active'}),
      ...overrides};
    chrome.webRequest.onBeforeRequest.fire(req);
    return req;
  }
  function headers(req) {
    chrome.webRequest.onHeadersReceived.fire({...req, timeStamp: now, statusCode: 200,
      responseHeaders: [{name: 'Content-Type', value: 'application/vnd.apple.mpegurl'}]});
  }
  return {capture, chrome, nav, begin, headers, tick: (ms) => { now += ms; },
    revoke() { granted = false; chrome.permissions.onRemoved.fire({permissions: ['webRequest']}); },
    grant() { granted = true; chrome.permissions.onAdded.fire({permissions: ['webRequest']}); }};
}

test('capture is permission-gated and starts at a verified top-level navigation', async () => {
  const f = fixture({granted: false});
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.deepEqual(await f.capture.list(7), []);
  f.grant();
  f.headers(f.begin());
  assert.deepEqual(await f.capture.list(7), []);
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
});

test('capture is on at startup and an explicit opt-out clears rows across restarts', async () => {
  const stored = {};
  const local = {};
  const f = fixture({stored, local});
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.equal(await f.capture.status(), true);
  assert.equal((await f.capture.list(7)).length, 1);

  await f.capture.setEnabled(false);
  assert.equal(stored['pdmPlaylists:7'], undefined);
  assert.deepEqual(await f.capture.list(7), []);

  const restarted = fixture({stored, local});
  assert.equal(await restarted.capture.status(), false);
  restarted.nav('onCommitted');
  restarted.headers(restarted.begin());
  assert.deepEqual(await restarted.capture.list(7), []);

  await restarted.capture.setEnabled(true);
  restarted.headers(restarted.begin());
  assert.deepEqual(await restarted.capture.list(7), []);
  restarted.nav('onCommitted');
  restarted.headers(restarted.begin());
  assert.equal((await restarted.capture.list(7)).length, 1);
});

test('re-enabling never reuses a candidate if clearing storage failed on opt-out', async () => {
  const f = fixture();
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
  const session = f.chrome.storage.session;
  const remove = session.remove;
  session.remove = (_, cb) => {
    f.chrome.runtime = {lastError: {message: 'Storage unavailable'}};
    cb();
    delete f.chrome.runtime;
  };

  assert.equal(await f.capture.setEnabled(false), false);
  assert.deepEqual(await f.capture.list(7), []);
  session.remove = remove;
  assert.equal(await f.capture.setEnabled(true), true);
  assert.deepEqual(await f.capture.list(7), []);
});

test('same-document events cannot arm capture after a grant or failed navigation', async () => {
  const f = fixture({granted: false});
  f.nav('onCommitted');
  assert.deepEqual(await f.capture.list(7), []);
  f.grant();
  for (const event of ['onHistoryStateUpdated', 'onReferenceFragmentUpdated']) {
    f.nav(event);
    f.headers(f.begin());
    assert.deepEqual(await f.capture.list(7), []);
  }
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
  f.nav('onErrorOccurred');
  f.nav('onHistoryStateUpdated');
  f.headers(f.begin());
  assert.deepEqual(await f.capture.list(7), []);
});

test('reload, history, and fragment navigation invalidate requests and stored rows', async () => {
  const f = fixture();
  f.nav('onCommitted');
  f.headers(f.begin());
  const late = f.begin();
  f.nav('onBeforeNavigate');
  f.tick(1);
  f.nav('onCommitted', 7, {documentId: 'doc-2'});
  f.headers(late);
  f.headers(f.begin()); // old document starts after commit
  assert.deepEqual(await f.capture.list(7), []);
  f.headers(f.begin({documentId: 'doc-2'}));
  assert.equal((await f.capture.list(7)).length, 1);
  for (const name of ['onHistoryStateUpdated', 'onReferenceFragmentUpdated']) {
    const old = f.begin({documentId: 'doc-2'});
    f.tick(1);
    f.nav(name, 7, {documentId: 'doc-2'});
    f.headers(old);
    assert.deepEqual(await f.capture.list(7), []);
    f.headers(f.begin({documentId: 'doc-2'}));
    assert.equal((await f.capture.list(7)).length, 1);
  }
});

test('a redirect cannot reassign an old request to a new route', async () => {
  const f = fixture();
  f.nav('onCommitted');
  const first = f.begin();
  f.tick(1);
  f.nav('onHistoryStateUpdated');
  const redirected = f.begin({...first, timeStamp: 1001, url: 'https://media.example/redirect'});
  f.headers(redirected);
  assert.deepEqual(await f.capture.list(7), []);
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
});

for (const action of ['navigation', 'revocation']) {
  test(`a list read in progress cannot return candidates after ${action}`, async () => {
    const f = fixture();
    f.nav('onCommitted');
    f.headers(f.begin());
    assert.equal((await f.capture.list(7)).length, 1);
    const storage = f.chrome.storage.session;
    const get = storage.get;
    storage.get = (key, cb) => get(key, (values) => {
      if (key === 'pdmPlaylists:7') {
        storage.get = get;
        if (action === 'navigation') f.nav('onBeforeNavigate');
        else f.revoke();
      }
      cb(values);
    });
    assert.deepEqual(await f.capture.list(7), []);
  });
}

test('persists candidates through restart without accepting orphan headers', async () => {
  const stored = {};
  const f = fixture({stored});
  f.nav('onCommitted');
  f.headers(f.begin());
  const first = await f.capture.list(7);
  const r = fixture({stored});
  r.headers({...f.begin({url: 'https://media.example/old'}), requestId: 'orphan'});
  assert.equal(first.length, 1);
  assert.deepEqual(await r.capture.list(7), first);
  assert.deepEqual(await r.capture.list(8), []);
});

test('ignores subframes, private tabs, inactive documents, and unattributed Firefox requests', async () => {
  const f = fixture({firefox: true});
  f.nav('onCommitted');
  f.nav('onCommitted', 9);
  for (const overrides of [{frameId: 1}, {tabId: 9}, {documentUrl: undefined},
    {documentUrl: 'https://page.example/other'}, {documentLifecycle: 'prerender'}]) {
    f.headers(f.begin(overrides));
  }
  assert.deepEqual(await f.capture.list(7), []);
  assert.deepEqual(await f.capture.list(9), []);
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
});

test('a blocked storage callback cannot enqueue an unbounded observation burst', async () => {
  const f = fixture();
  f.nav('onCommitted');
  await f.capture.list(7);
  const storage = f.chrome.storage.session;
  const get = storage.get;
  let release;
  let blocked;
  const ready = new Promise((resolve) => { blocked = resolve; });
  let reads = 0;
  storage.get = (key, cb) => {
    if (++reads === 1) {
      release = () => get(key, cb);
      blocked();
    } else get(key, cb);
  };
  f.begin();
  await ready;
  for (let i = 0; i < 1024; i++) f.begin();
  const list = f.capture.list(7);
  release();
  assert.deepEqual(await list, []);
  assert.ok(reads <= 129, `${reads} storage reads queued ahead of the popup`);
});

test('keeps the latest twenty, refreshes duplicate IDs, and expires old rows', async () => {
  const f = fixture();
  f.nav('onCommitted');
  for (let i = 0; i < 21; i++) {
    f.tick(1);
    f.headers(f.begin({url: `https://media.example/${i}`}));
  }
  const rows = await f.capture.list(7);
  assert.equal(rows.length, 20);
  assert.equal(rows.at(-1).url, 'https://media.example/1');
  f.tick(10);
  f.headers(f.begin({url: rows.at(-1).url}));
  assert.equal((await f.capture.list(7))[0].id, rows.at(-1).id);
  f.tick(600000);
  assert.deepEqual(await f.capture.list(7), []);
});

test('revocation, failed navigation, and tab removal or replacement discard capture', async () => {
  const stored = {mediaByTab: {7: [{type: 'video'}]}};
  const f = fixture({stored});
  for (const invalidate of [() => f.nav('onErrorOccurred'),
    () => f.chrome.tabs.onRemoved.fire(7), () => f.chrome.tabs.onReplaced.fire(8, 7)]) {
    f.nav('onCommitted');
    f.headers(f.begin());
    invalidate(); // before the asynchronous store write completes
    assert.deepEqual(await f.capture.list(7), []);
  }
  f.nav('onCommitted');
  f.headers(f.begin());
  assert.equal((await f.capture.list(7)).length, 1);
  f.revoke();
  assert.deepEqual(await f.capture.list(7), []);
  assert.deepEqual(Object.keys(stored), ['mediaByTab']);
});
