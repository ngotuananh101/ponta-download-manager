const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {
  formatBytes,
  formatBadge,
  formatLabel,
  sanitizeFileName,
  fileNameForProbe,
  probeState,
  probeView,
} = require('../popup_probe.js');
const {initPopup} = require('../popup.js');

function fakeEl(tag) {
  const listeners = {};
  const el = {
    tagName: tag.toUpperCase(),
    children: [],
    textContent: '',
    className: '',
    hidden: false,
    disabled: false,
    checked: false,
    title: '',
    value: '',
    addEventListener: (type, fn) => {
      (listeners[type] = listeners[type] || []).push(fn);
    },
    fire: (type, event = {preventDefault: () => {}}) => {
      (listeners[type] || []).forEach((fn) => fn(event));
    },
    append: (...nodes) => {
      el.children.push(...nodes);
    },
    click: () => {
      if (el.disabled) return;
      if (el.tagName === 'INPUT') el.checked = !el.checked;
      (listeners.click || []).forEach((fn) => fn());
      if (el.tagName === 'INPUT') (listeners.change || []).forEach((fn) => fn());
    },
  };
  Object.defineProperty(el, 'innerHTML', {
    get: () => '',
    set: (value) => {
      if (value === '') {
        el.children = [];
      }
    },
  });
  return el;
}

function fakeDoc() {
  const byId = {
    list: fakeEl('ul'),
    empty: fakeEl('p'),
    intercept: fakeEl('input'),
    'playlist-capture': fakeEl('input'),
    'playlist-hint': fakeEl('p'),
    'probe-status': fakeEl('p'),
    'probe-title': fakeEl('h2'),
    'excluded-form': fakeEl('form'),
    'excluded-site': fakeEl('input'),
    'excluded-add': fakeEl('button'),
    'excluded-list': fakeEl('ul'),
    'excluded-status': fakeEl('p'),
    'excluded-sync': fakeEl('p'),
  };
  // Mirror the initial hidden state of popup.html.
  byId['excluded-status'].hidden = true;
  byId.empty.hidden = true;
  byId['probe-status'].hidden = true;
  byId['probe-title'].hidden = true;
  byId['playlist-hint'].hidden = true;
  return {
    byId,
    getElementById: (id) => byId[id] || null,
    createElement: (tag) => fakeEl(tag),
  };
}

const TAB_URL = 'https://www.youtube.com/watch?v=abc123';

const CLIP = {
  url: 'https://cdn.example.com/clip.mp4',
  fileName: 'clip.mp4',
  type: 'video',
  referrer: TAB_URL,
};

const SONG = {
  url: 'https://cdn.example.com/song.mp3',
  fileName: 'song.mp3',
  type: 'audio',
  referrer: TAB_URL,
};

/// A fake chrome API. [media] is what media.list answers; the yt-dlp
/// probe stays pending until [replyProbe] is called. The download
/// messages stay pending until [replyDownload] is called, like the
/// background's native round-trip.
function fakeChrome({media = [], tabUrl = TAB_URL, excludedSites = [], settingsReply} = {}) {
  const sent = [];
  const probeCallbacks = [];
  const downloadCallbacks = [];
  const exclusionCallbacks = [];
  let sites = [...excludedSites];
  const chromeApi = {
    sent,
    /// Answers the oldest pending exclusion save: with [reply] when
    /// given, otherwise as the background would on success.
    replyExclusion: (reply) => {
      const {message, cb} = exclusionCallbacks.shift();
      if (reply === undefined) {
        sites = message.action === 'add' ? [...new Set([...sites, message.site])]
          : sites.filter((site) => site !== message.site);
        reply = {ok: true, excludedSites: sites};
      }
      cb(reply);
    },
    pendingExclusions: () => exclusionCallbacks.length,
    replyProbe: (reply) => {
      probeCallbacks.forEach((cb) => cb(reply));
    },
    replyDownload: (reply) => {
      downloadCallbacks.forEach((cb) => cb(reply));
    },
    tabs: {
      query: (query, cb) => {
        cb(tabUrl == null ? [] : [{url: tabUrl}]);
      },
    },
    runtime: {
      sendMessage: (message, cb) => {
        sent.push(message);
        if (message.type === 'ytdlp.probe') {
          probeCallbacks.push(cb);
        } else if (
          message.type === 'media.download' ||
          message.type === 'ytdlp.download' || message.type === 'playlist.download'
        ) {
          downloadCallbacks.push(cb);
        } else if (message.type === 'media.list') {
          cb({items: media});
        } else if (message.type === 'intercept.get') {
          cb(settingsReply ?? {enabled: true, excludedSites: sites});
        } else if (message.type === 'intercept.exclusions.update') {
          exclusionCallbacks.push({message, cb});
        } else if (cb) {
          cb({});
        }
      },
    },
  };
  return chromeApi;
}

test('popup shows automatic capture and changes saved preference without asking for permissions', () => {
  const doc = fakeDoc();
  const chromeApi = fakeChrome();
  const send = chromeApi.runtime.sendMessage;
  const changes = [];
  chromeApi.runtime.sendMessage = (message, cb) => {
    if (message.type === 'playlist.capture.status') cb({enabled: true});
    else if (message.type === 'playlist.capture.set') {
      changes.push(message.enabled);
      cb({enabled: message.enabled});
    } else send(message, cb);
  };

  initPopup(doc, chromeApi);
  const toggle = doc.byId['playlist-capture'];
  const hint = doc.byId['playlist-hint'];
  assert.equal(toggle.checked, true);
  assert.deepEqual(changes, []);
  toggle.click();
  assert.equal(toggle.checked, false);
  assert.equal(hint.hidden, true);
  toggle.click();
  assert.equal(toggle.checked, true);
  assert.deepEqual(changes, [false, true]);
  assert.equal(hint.hidden, false);
  assert.match(hint.textContent, /Reload this tab/);
  assert.doesNotMatch(hint.textContent, /restart Chromium/i);
});

test('capture guidance stays hidden when network candidates are visible', () => {
  const doc = fakeDoc();
  const chromeApi = fakeChrome({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls'},
  ]});
  const send = chromeApi.runtime.sendMessage;
  chromeApi.runtime.sendMessage = (message, cb) => {
    if (message.type === 'playlist.capture.status') cb({enabled: true});
    else send(message, cb);
  };
  chromeApi.permissions = {request: () => {}, remove: () => {}};

  initPopup(doc, chromeApi);
  assert.equal(doc.byId.list.children.length, 1);
  assert.equal(doc.byId['playlist-hint'].hidden, true);
});

test('a failed opt-out leaves the previous setting and current list intact', () => {
  const doc = fakeDoc();
  const chromeApi = fakeChrome({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls'},
  ]});
  const send = chromeApi.runtime.sendMessage;
  chromeApi.runtime.sendMessage = (message, cb) => {
    if (message.type === 'playlist.capture.status') cb({enabled: true});
    else send(message, cb);
  };
  initPopup(doc, chromeApi);
  const toggle = doc.byId['playlist-capture'];
  assert.equal(toggle.checked, true);
  toggle.click();
  assert.equal(toggle.checked, true);
  assert.equal(doc.byId.list.children.length, 1);
  assert.ok(chromeApi.sent.some(({type}) => type === 'playlist.capture.set'));
});

const supportedProbe = {
  supported: true,
  title: 'My Video: Part 1/2',
  thumbnail: 'https://i.ytimg.com/vi/abc123/hqdefault.jpg',
  durationSeconds: 360,
  formats: [
    {
      formatId: '137',
      ext: 'mp4',
      resolution: '1920x1080',
      width: 1920,
      height: 1080,
      filesize: 104857600,
      filesizeApprox: null,
      vcodec: 'avc1',
      acodec: 'none',
      fps: 30,
      note: '1080p',
    },
    {
      formatId: '18',
      ext: 'mp4',
      resolution: '640x360',
      width: 640,
      height: 360,
      filesize: 12345678,
      filesizeApprox: null,
      vcodec: 'avc1',
      acodec: 'mp4a',
      fps: 30,
      note: '360p',
    },
    {
      formatId: '140',
      ext: 'm4a',
      resolution: null,
      width: null,
      height: null,
      filesize: 4194304,
      filesizeApprox: null,
      vcodec: 'none',
      acodec: 'mp4a',
      fps: null,
      note: 'medium',
    },
  ],
};

function openPopup(options) {
  const doc = fakeDoc();
  const chromeApi = fakeChrome(options);
  initPopup(doc, chromeApi);
  return {doc, chromeApi};
}

test('shows network candidates while the probe is pending, without URL markup', () => {
  const {doc, chromeApi} = openPopup({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls'},
    {source: 'network', candidateId: 'pick-2', streamKind: 'dash', domId: 'dom-1'},
  ]});
  const [hls, dash] = doc.byId.list.children;
  assert.ok(hls.children.some((el) => el.textContent === 'HLS playlist'));
  assert.ok(dash.children.some((el) => el.textContent === 'DASH manifest'));
  assert.ok(hls.children.every((el) => el.tagName !== 'BUTTON' && !el.title));
  dash.children.find((el) => el.tagName === 'BUTTON').click();
  assert.deepEqual(chromeApi.sent.at(-1), {type: 'media.download', domId: 'dom-1'});
});

test('renders the detected playlist title as text, without a URL tooltip', () => {
  const title = 'Bài 3.1 <video>';
  const {doc} = openPopup({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls', title},
  ]});
  const [, name] = doc.byId.list.children[0].children;
  assert.equal(name.textContent, title);
  assert.ok(!name.title);
});

test('capture invalidation refreshes merged rows and discards older replies', () => {
  const doc = fakeDoc();
  const chromeApi = fakeChrome();
  const send = chromeApi.runtime.sendMessage;
  const reads = [];
  let onMessage;
  chromeApi.runtime.onMessage = {addListener: (fn) => { onMessage = fn; }};
  chromeApi.runtime.sendMessage = (message, cb) => {
    if (message.type === 'media.list') reads.push(cb);
    else send(message, cb);
  };
  initPopup(doc, chromeApi);
  onMessage({type: 'media.changed'});
  reads[1]({items: [CLIP]});
  reads[0]({items: [{source: 'network', candidateId: 'stale', streamKind: 'dash'}]});
  assert.equal(doc.byId.list.children.length, 1);
  assert.equal(doc.byId.list.children[0].children[1].textContent, 'clip.mp4');
});

test('expiry reloads the media list without reopening the popup', () => {
  const doc = fakeDoc();
  const chromeApi = fakeChrome();
  const send = chromeApi.runtime.sendMessage;
  const timers = [];
  const items = [{source: 'network', candidateId: 'expiring', streamKind: 'hls', expiresAt: 1100}];
  chromeApi.runtime.sendMessage = (message, cb) => {
    if (message.type === 'media.list') cb({items: [...items]});
    else send(message, cb);
  };
  initPopup(doc, chromeApi, {
    now: () => 1000,
    setTimer: (fn, delay) => { timers.push({fn, delay}); return 1; },
    clearTimer: () => {},
  });
  assert.equal(doc.byId.list.children.length, 1);
  assert.equal(timers[0]?.delay, 100);
  items.length = 0;
  timers[0].fn();
  assert.equal(doc.byId.list.children.length, 0);
});

test('network downloads send an opaque ID and wait for native acceptance', () => {
  const {doc, chromeApi} = openPopup({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls', downloadAvailable: true},
  ]});
  const button = doc.byId.list.children[0].children.find((el) => el.tagName === 'BUTTON');
  button.click();
  assert.deepEqual(chromeApi.sent.at(-1), {type: 'playlist.download', candidateId: 'pick-1'});
  assert.equal(button.textContent, 'Sending…');
  chromeApi.replyDownload({ok: true});
  assert.equal(button.textContent, 'Sent');
});

test('unconfirmed stream downloads stay disabled even after the probe renders', () => {
  const {doc, chromeApi} = openPopup({media: [
    {source: 'network', candidateId: 'pick-1', streamKind: 'hls', downloadAvailable: true},
  ]});
  const networkButton = () => doc.byId.list.children.at(-1).children
    .find((el) => el.tagName === 'BUTTON');
  networkButton().click();
  chromeApi.replyDownload({ok: false, code: 'stream-outcome-unknown',
    message: 'PDM did not confirm whether the stream was added.'});
  assert.equal(networkButton().textContent, 'Not confirmed');
  assert.equal(networkButton().disabled, true);
  chromeApi.replyProbe({supported: false});
  assert.equal(networkButton().textContent, 'Not confirmed');
  assert.equal(networkButton().disabled, true);
  networkButton().click();
  assert.equal(chromeApi.sent.filter(({type}) => type === 'playlist.download').length, 1);
});

test('formatBytes formats byte counts', () => {
  assert.equal(formatBytes(0), '0 B');
  assert.equal(formatBytes(512), '512 B');
  assert.equal(formatBytes(2048), '2.0 KiB');
  assert.equal(formatBytes(12345678), '11.8 MiB');
  assert.equal(formatBytes(3 * 1024 * 1024 * 1024), '3.0 GiB');
  assert.equal(formatBytes(null), '');
});

test('formatLabel shows resolution, ext and size', () => {
  assert.equal(
    formatLabel(supportedProbe.formats[1]),
    '360p · mp4 · 11.8 MiB',
  );
  assert.equal(
    formatLabel(supportedProbe.formats[0]),
    '1080p · video only · mp4 · 100.0 MiB',
  );
  assert.equal(
    formatLabel(supportedProbe.formats[2]),
    'medium · audio only · m4a · 4.0 MiB',
  );
});

test('formatBadge maps a format to the badge it shares with page media', () => {
  assert.equal(formatBadge(supportedProbe.formats[0]), 'video');
  assert.equal(formatBadge(supportedProbe.formats[1]), 'video');
  assert.equal(formatBadge(supportedProbe.formats[2]), 'audio');
});

test('sanitizeFileName strips characters the host rejects', () => {
  assert.equal(sanitizeFileName('My Video: Part 1/2'), 'My Video Part 12');
  assert.equal(sanitizeFileName('a..b'), 'a.b');
  assert.equal(sanitizeFileName(''), 'video');
  assert.equal(sanitizeFileName('  spaced  out  '), 'spaced out');
});

test('fileNameForProbe sanitizes the title and appends the ext', () => {
  assert.equal(
    fileNameForProbe(supportedProbe, supportedProbe.formats[0]),
    'My Video Part 12.mp4',
  );
  assert.equal(
    fileNameForProbe({title: ''}, supportedProbe.formats[2]),
    'video.m4a',
  );
});

test('probeState maps replies to states', () => {
  assert.equal(probeState(undefined).state, 'error');
  assert.match(
    probeState({ok: false, code: 'internal'}).message,
    /Start the app/,
  );
  assert.equal(
    probeState({
      ok: false,
      code: 'yt-dlp-probe-failed',
      message: 'boom',
    }).message,
    'boom',
  );
  assert.equal(
    probeState({
      ok: true,
      probe: {supported: false, errorCode: 'yt-dlp-unsupported'},
    }).state,
    'not-supported',
  );
  assert.equal(
    probeState({
      ok: true,
      probe: {supported: false, errorCode: 'unavailable'},
    }).state,
    'unavailable',
  );
  assert.equal(probeState({ok: true, probe: supportedProbe}).state, 'formats');
  assert.equal(
    probeState({ok: true, probe: {supported: true, formats: []}}).state,
    'not-supported',
  );
});

const FORMAT_UNAVAILABLE =
  'ERROR: [youtube] LftM_19IToM: Requested format is not available. ' +
  'Use --list-formats for a list of available formats';

test('probeState explains the YouTube JS-runtime failure', () => {
  // The raw yt-dlp line tells the user nothing they can act on; the
  // popup should say what is wrong and that updating the app fixes it.
  const state = probeState({
    ok: false,
    code: 'yt-dlp-probe-failed',
    message: FORMAT_UNAVAILABLE,
  });
  assert.equal(state.state, 'error');
  assert.match(state.message, /YouTube/);
  assert.match(state.message, /update|restart/i);
  assert.doesNotMatch(state.message, /--list-formats/);
});

test('probeState explains the bot-check failure', () => {
  const state = probeState({
    ok: false,
    code: 'yt-dlp-probe-failed',
    message:
      'ERROR: [youtube] abc: Sign in to confirm you’re not a bot. ' +
      'Use --cookies-from-browser or --cookies for the authentication.',
  });
  assert.equal(state.state, 'error');
  assert.match(state.message, /YouTube/);
  assert.match(state.message, /sign in|log in/i);
  assert.doesNotMatch(state.message, /--cookies/);
});

test('probeState keeps the message for an unrelated failure', () => {
  // A failure the popup does not understand is still shown verbatim,
  // so the user (and a bug report) keeps the real error.
  assert.equal(
    probeState({
      ok: false,
      code: 'yt-dlp-probe-failed',
      message: 'ERROR: unable to download webpage',
    }).message,
    'ERROR: unable to download webpage',
  );
});

test('error state marks the status line', () => {
  const doc = fakeDoc();
  probeView(doc, {state: 'error', message: 'boom'}, () => {});
  assert.equal(doc.byId['probe-status'].className, 'error');
});

test('loading state has no error class', () => {
  const doc = fakeDoc();
  probeView(doc, {state: 'loading'}, () => {});
  assert.equal(doc.byId['probe-status'].className, '');
});

test('probeView shows the loading state and returns no rows', () => {
  const doc = fakeDoc();
  const rows = probeView(doc, {state: 'loading'}, () => {});
  assert.equal(doc.byId['probe-status'].hidden, false);
  assert.match(doc.byId['probe-status'].textContent, /Checking/);
  assert.equal(doc.byId['probe-title'].hidden, true);
  assert.deepEqual(rows, []);
});

test('the popup asks for the page media and probes the tab', () => {
  const {doc, chromeApi} = openPopup();
  assert.deepEqual(
    chromeApi.sent.map((m) => m.type),
    ['intercept.get', 'playlist.capture.status', 'media.list', 'ytdlp.probe'],
  );
  assert.equal(doc.byId['probe-status'].hidden, false);
  assert.match(doc.byId['probe-status'].textContent, /Checking/);
  assert.equal(doc.byId.list.children.length, 0);
});

test('formats render as rows of the one list', () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({ok: true, probe: supportedProbe});
  assert.equal(doc.byId['probe-title'].hidden, false);
  assert.equal(doc.byId['probe-title'].textContent, 'My Video: Part 1/2');
  assert.equal(doc.byId['probe-status'].hidden, true);
  const rows = doc.byId.list.children;
  assert.equal(rows.length, 3);
  assert.equal(rows[0].children[0].className, 'badge video');
  assert.equal(rows[2].children[0].className, 'badge audio');
  assert.deepEqual(
    rows.map((row) => row.children[1].textContent),
    [
      '1080p · video only · mp4 · 100.0 MiB',
      '360p · mp4 · 11.8 MiB',
      'medium · audio only · m4a · 4.0 MiB',
    ],
  );
  assert.equal(doc.byId.empty.hidden, true);
});

test('unsupported shows the not-supported message', () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({
    ok: true,
    probe: {supported: false, errorCode: 'yt-dlp-unsupported'},
  });
  assert.equal(doc.byId['probe-status'].hidden, false);
  assert.match(doc.byId['probe-status'].textContent, /not support/i);
  assert.equal(doc.byId.list.children.length, 0);
});

test('unavailable shows the unavailable message', () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({
    ok: true,
    probe: {supported: false, errorCode: 'unavailable'},
  });
  assert.equal(doc.byId['probe-status'].hidden, false);
  assert.match(doc.byId['probe-status'].textContent, /unavailable/i);
  assert.equal(doc.byId.list.children.length, 0);
});

test('error shows the error message', () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({
    ok: false,
    code: 'yt-dlp-probe-failed',
    message: 'yt-dlp exited with code 1',
  });
  assert.equal(
    doc.byId['probe-status'].textContent,
    'yt-dlp exited with code 1',
  );
  assert.equal(doc.byId.list.children.length, 0);
});

test("clicking a format's Download posts ytdlp.download with that formatId", () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({ok: true, probe: supportedProbe});
  const button = doc.byId.list.children[0].children[2];
  assert.equal(button.textContent, 'Download');
  button.click();
  assert.equal(button.disabled, true);
  // PDM has not answered yet: the button says it is working, not that
  // the download was sent.
  assert.equal(button.textContent, 'Sending…');
  const download = chromeApi.sent.find((m) => m.type === 'ytdlp.download');
  assert.deepEqual(download, {
    type: 'ytdlp.download',
    url: TAB_URL,
    formatId: '137',
    fileName: 'My Video Part 12.mp4',
    referrer: TAB_URL,
  });
  chromeApi.replyDownload({ok: true});
  assert.equal(button.textContent, 'Sent');
});

test("a rejected format download reports the failure on its button", () => {
  const {doc, chromeApi} = openPopup();
  chromeApi.replyProbe({ok: true, probe: supportedProbe});
  const button = doc.byId.list.children[0].children[2];
  button.click();
  chromeApi.replyDownload({ok: false, message: 'Engine is not running'});
  assert.equal(button.textContent, 'Failed');
  assert.equal(button.title, 'Engine is not running');
  // The failure leaves the button live so the user can retry.
  assert.equal(button.disabled, false);
});

test('a media Download button marks Sent only after PDM accepts', () => {
  const {doc, chromeApi} = openPopup({media: [CLIP]});
  const button = doc.byId.list.children[0].children[2];
  assert.equal(button.textContent, 'Download');
  button.click();
  assert.equal(button.disabled, true);
  assert.equal(button.textContent, 'Sending…');
  const download = chromeApi.sent.find((m) => m.type === 'media.download');
  assert.equal(download.url, CLIP.url);
  chromeApi.replyDownload({ok: true});
  assert.equal(button.textContent, 'Sent');
});

test('a rejected media download reports the failure on its button', () => {
  const {doc, chromeApi} = openPopup({media: [CLIP]});
  const button = doc.byId.list.children[0].children[2];
  button.click();
  chromeApi.replyDownload({ok: false, message: 'Connection to PDM closed'});
  assert.equal(button.textContent, 'Failed');
  assert.equal(button.title, 'Connection to PDM closed');
  assert.equal(button.disabled, false);
});

test('media rows carry the media type badge', () => {
  const {doc} = openPopup({media: [CLIP, SONG]});
  assert.equal(doc.byId.list.children.length, 2);
  assert.equal(
    doc.byId.list.children[0].children[0].className,
    'badge video',
  );
  assert.equal(
    doc.byId.list.children[1].children[0].className,
    'badge audio',
  );
});

test('page media still lists when no format is found', () => {
  const {doc, chromeApi} = openPopup({media: [CLIP]});
  chromeApi.replyProbe({
    ok: true,
    probe: {supported: false, errorCode: 'yt-dlp-unsupported'},
  });
  assert.equal(doc.byId.list.children.length, 1);
  assert.equal(doc.byId.list.children[0].children[1].textContent, 'clip.mp4');
});

test('yt-dlp formats and page media share the one list', () => {
  const {doc, chromeApi} = openPopup({media: [CLIP]});
  chromeApi.replyProbe({ok: true, probe: supportedProbe});
  // Three yt-dlp formats on top, then the page's own media.
  const rows = doc.byId.list.children;
  assert.equal(rows.length, 4);
  assert.equal(rows[3].children[1].textContent, 'clip.mp4');
  assert.equal(doc.byId.empty.hidden, true);
});

test('the empty message shows only once every source answered', () => {
  const {doc, chromeApi} = openPopup();
  // Page scan empty, probe still loading: no empty message yet.
  assert.equal(doc.byId.empty.hidden, true);
  chromeApi.replyProbe({
    ok: true,
    probe: {supported: false, errorCode: 'yt-dlp-unsupported'},
  });
  assert.equal(doc.byId.empty.hidden, false);
});

test('page media alone keeps the empty message hidden', () => {
  const {doc} = openPopup({media: [CLIP]});
  assert.equal(doc.byId.empty.hidden, true);
  assert.equal(doc.byId.list.children.length, 1);
});

test('page media renders while the probe is still loading', () => {
  const {doc} = openPopup({media: [CLIP]});
  const rows = doc.byId.list.children;
  assert.equal(rows.length, 1);
  assert.equal(rows[0].children[1].textContent, 'clip.mp4');
});

test('probe is not sent for a non-http tab', () => {
  const {doc, chromeApi} = openPopup({tabUrl: 'chrome://extensions'});
  assert.equal(
    chromeApi.sent.some((m) => m.type === 'ytdlp.probe'),
    false,
  );
  assert.equal(doc.byId['probe-status'].hidden, true);
  // Nothing can be found: the popup says so instead of staying blank.
  assert.equal(doc.byId.empty.hidden, false);
});

test('probe is not sent when there is no active tab', () => {
  const {doc, chromeApi} = openPopup({tabUrl: null});
  assert.equal(
    chromeApi.sent.some((m) => m.type === 'ytdlp.probe'),
    false,
  );
  assert.equal(doc.byId['probe-status'].hidden, true);
});

test('popup.html keeps both switches and excluded sites in one collapsed Settings menu', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'popup.html'), 'utf8');
  const open = html.match(/<details\b[^>]*\bid="settings"[^>]*>/);
  assert.ok(open, 'Settings disclosure exists');
  assert.doesNotMatch(open[0], /\bopen\b/);
  const start = html.indexOf(open[0]);
  const end = html.indexOf('</details>', start);
  const panel = html.slice(start, end);
  assert.match(panel, /<summary\b/);
  for (const id of ['intercept', 'playlist-capture', 'playlist-hint', 'excluded-form',
    'excluded-site', 'excluded-add', 'excluded-list', 'excluded-status']) {
    assert.match(panel, new RegExp(`id="${id}"`), `#${id} inside Settings`);
  }
  assert.match(panel, /<label\b[^>]*for="excluded-site"/);
  const outside = html.slice(0, start) + html.slice(end);
  for (const id of ['probe', 'list', 'empty']) {
    assert.match(outside, new RegExp(`id="${id}"`), `#${id} outside Settings`);
  }
  assert.equal((html.match(/id="intercept"/g) || []).length, 1);
});

function excludedRows(doc) {
  return doc.byId['excluded-list'].children.map((row) => row.children[0].textContent);
}

function removeButton(doc, site) {
  const row = doc.byId['excluded-list'].children
    .find((li) => li.children[0].textContent === site);
  return row.children[1];
}

function exclusionControls(doc) {
  return [doc.byId['excluded-site'], doc.byId['excluded-add'],
    ...doc.byId['excluded-list'].children.map((row) => row.children[1])];
}

test('saved excluded sites render as text rows with a Remove button each', () => {
  const {doc} = openPopup({excludedSites: ['example.com', '<b>cdn.example.org</b>']});
  assert.deepEqual(excludedRows(doc), ['example.com', '<b>cdn.example.org</b>']);
  for (const row of doc.byId['excluded-list'].children) {
    assert.equal(row.children[1].tagName, 'BUTTON');
    assert.equal(row.children[1].textContent, 'Remove');
  }
  assert.equal(doc.byId['excluded-status'].hidden, true);
  assert.equal(doc.byId['excluded-site'].disabled, false);
});

test('adding a site saves it, locks edits while pending and clears the input', () => {
  const {doc, chromeApi} = openPopup({excludedSites: ['example.com']});
  const input = doc.byId['excluded-site'];
  input.value = '  https://Files.Example.net/a.pdf ';
  let prevented = false;
  doc.byId['excluded-form'].fire('submit', {preventDefault: () => { prevented = true; }});
  assert.equal(prevented, true);
  assert.deepEqual(chromeApi.sent.at(-1),
    {type: 'intercept.exclusions.update', action: 'add', site: 'https://Files.Example.net/a.pdf'});
  assert.ok(exclusionControls(doc).every((el) => el.disabled));
  doc.byId['excluded-form'].fire('submit');
  removeButton(doc, 'example.com').click();
  assert.equal(chromeApi.pendingExclusions(), 1);

  chromeApi.replyExclusion({ok: true, excludedSites: ['example.com', 'files.example.net']});
  assert.deepEqual(excludedRows(doc), ['example.com', 'files.example.net']);
  assert.equal(input.value, '');
  assert.ok(exclusionControls(doc).every((el) => !el.disabled));
  assert.equal(doc.byId['excluded-status'].hidden, true);
});

test('an empty site is not sent', () => {
  const {doc, chromeApi} = openPopup();
  doc.byId['excluded-site'].value = '   ';
  doc.byId['excluded-form'].fire('submit');
  assert.equal(chromeApi.sent.some((m) => m.type === 'intercept.exclusions.update'), false);
});

test('removing a site saves the removal and renders the new list', () => {
  const {doc, chromeApi} = openPopup({excludedSites: ['example.com', 'cdn.example.org']});
  removeButton(doc, 'example.com').click();
  assert.deepEqual(chromeApi.sent.at(-1),
    {type: 'intercept.exclusions.update', action: 'remove', site: 'example.com'});
  assert.ok(exclusionControls(doc).every((el) => el.disabled));
  chromeApi.replyExclusion();
  assert.deepEqual(excludedRows(doc), ['cdn.example.org']);
  assert.ok(exclusionControls(doc).every((el) => !el.disabled));
});

for (const [name, reply, pattern] of [
  ['an invalid site', {ok: false, code: 'invalid-site'}, /valid domain/i],
  ['unavailable storage', {ok: false, code: 'storage-unavailable'}, /could not be saved/i],
  ['a disconnected background', undefined, /could not be saved/i],
]) {
  test(`a save rejected for ${name} keeps the list and the typed text`, () => {
    const {doc, chromeApi} = openPopup({excludedSites: ['example.com']});
    doc.byId['excluded-site'].value = 'bad site';
    doc.byId['excluded-form'].fire('submit');
    if (reply === undefined) {
      chromeApi.runtime.lastError = {message: 'Receiving end does not exist.'};
      chromeApi.replyExclusion(null);
      delete chromeApi.runtime.lastError;
    } else {
      chromeApi.replyExclusion(reply);
    }
    assert.deepEqual(excludedRows(doc), ['example.com']);
    assert.equal(doc.byId['excluded-site'].value, 'bad site');
    assert.ok(exclusionControls(doc).every((el) => !el.disabled));
    const status = doc.byId['excluded-status'];
    assert.equal(status.hidden, false);
    assert.match(status.textContent, pattern);
    assert.equal(status.className, 'error');
  });
}

test('a failed removal keeps the site listed and reports the error', () => {
  const {doc, chromeApi} = openPopup({excludedSites: ['example.com']});
  removeButton(doc, 'example.com').click();
  chromeApi.replyExclusion({ok: false, code: 'storage-unavailable'});
  assert.deepEqual(excludedRows(doc), ['example.com']);
  assert.equal(doc.byId['excluded-status'].hidden, false);
});

test('a failed settings read disables intercept and exclusion controls without hiding page media', () => {
  const {doc} = openPopup({media: [CLIP], settingsReply: {ok: false, code: 'storage-unavailable'}});
  assert.equal(doc.byId.intercept.checked, false);
  assert.equal(doc.byId.intercept.disabled, true);
  assert.equal(doc.byId['excluded-site'].disabled, true);
  assert.equal(doc.byId['excluded-add'].disabled, true);
  assert.equal(doc.byId['excluded-status'].hidden, false);
  assert.match(doc.byId['excluded-status'].textContent, /could not be loaded/i);
  assert.equal(doc.byId.list.children.length, 1);
});

test('pending status and live sync keep typed text and independent validation errors', () => {
  const doc = fakeDoc();
  const api = fakeChrome({settingsReply: {enabled: true, excludedSites: [], syncPending: true}});
  let update;
  api.runtime.onMessage = {addListener: (fn) => { update = fn; }};
  initPopup(doc, api);
  const sync = doc.byId['excluded-sync'];
  assert.match(sync.textContent, /pending/i);
  doc.byId['excluded-site'].value = 'bad host';
  doc.byId['excluded-form'].fire('submit');
  api.replyExclusion({ok: false, code: 'invalid-site'});
  update({type: 'exclusions.changed', excludedSites: ['desktop.test']});
  assert.equal(doc.byId['excluded-list'].children[0].children[0].textContent, 'desktop.test');
  assert.equal(sync.hidden, true);
  assert.equal(doc.byId['excluded-site'].value, 'bad host');
  assert.equal(doc.byId['excluded-status'].hidden, false);
});

test('video height only appears on known video; media refresh keeps a sent button', () => {
  const doc = fakeDoc();
  const api = fakeChrome({media: [{...CLIP, height: 720}, {...SONG, height: 1080}]});
  initPopup(doc, api);
  const [video, audio] = doc.byId.list.children;
  assert.equal(video.children[2].textContent, '720p');
  assert.equal(audio.children[2].tagName, 'BUTTON');
  video.children.at(-1).click();
  api.replyDownload({ok: true});
  api.replyProbe({ok: false});
  assert.equal(doc.byId.list.children[0].children.at(-1).textContent, 'Sent');
});

function qualityPopup() {
  const media = [{source: 'network', candidateId: 'abc', streamKind: 'dash', downloadAvailable: true}];
  const api = fakeChrome({media}), doc = fakeDoc();
  const send = api.runtime.sendMessage, callbacks = [];
  let change;
  api.runtime.onMessage = {addListener: (fn) => { change = () => fn({type: 'media.changed'}); }};
  api.runtime.sendMessage = (msg, cb) => {
    if (msg.type === 'playlist.probe') {
      assert.deepEqual(Object.keys(msg).sort(), ['candidateId', 'type']);
      callbacks.push(cb);
    } else send(msg, cb);
  };
  initPopup(doc, api);
  const controls = () => doc.byId.list.children.at(-1).children.slice(2);
  return {api, media, change, callbacks, controls};
}

test('quality options and sending state survive page probe and capture rerenders', () => {
  const {api, callbacks, change, controls} = qualityPopup();
  assert.equal(callbacks.length, 1);
  const [quality, button] = controls();
  assert.equal(quality.disabled, true);
  assert.equal(button.disabled, false);
  callbacks[0]({ok: true, heights: [720, 1080, 720, -1, '480']});
  assert.deepEqual(quality.children.map((option) => option.textContent), ['Auto', '1080p', '720p']);
  quality.value = '720';
  change();
  assert.equal(controls()[0].value, '720');
  controls()[1].click();
  assert.deepEqual(api.sent.at(-1), {type: 'playlist.download', candidateId: 'abc', height: 720});
  api.replyProbe({ok: false});
  assert.equal(controls()[1].textContent, 'Sending…');
  api.replyDownload({ok: true});
  change();
  assert.equal(controls()[1].textContent, 'Sent');
  assert.equal(callbacks.length, 1);
});

test('late and failed probes never disable Auto or fill a replacement playlist', () => {
  const {api, media, change, callbacks, controls} = qualityPopup();
  assert.equal(callbacks.length, 1);
  media[0] = {...media[0], candidateId: 'next'};
  change();
  callbacks[0]({ok: true, heights: [720]});
  callbacks[1]({ok: false});
  const [quality, button] = controls();
  assert.equal(quality.children.length, 1);
  button.click();
  assert.deepEqual(api.sent.at(-1), {type: 'playlist.download', candidateId: 'next'});
});

test('focused third playlist waits for a free slot and stale queued candidates are skipped', () => {
  const {media, callbacks, controls, change} = qualityPopup();
  for (const candidateId of ['second', 'obsolete', 'third']) {
    media.push({...media[0], candidateId});
    change();
    if (candidateId !== 'second') controls()[0].fire('focus');
  }
  assert.equal(callbacks.length, 2);
  media.splice(2, 1);
  change();
  callbacks[0]({ok: true, heights: [720]});
  assert.equal(callbacks.length, 3);
  callbacks[2]({ok: true, heights: [360]});
  assert.deepEqual(controls()[0].children.map((o) => o.textContent), ['Auto', '360p']);
});
