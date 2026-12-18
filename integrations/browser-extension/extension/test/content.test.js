const test = require('node:test');
const assert = require('node:assert/strict');
const {collectMedia, collectTorrentMagnets, mediaType, fileNameFromMediaUrl, scanAndSend} =
  require('../content.js');

function el(tag, attrs, children = []) {
  return {
    tagName: tag.toUpperCase(),
    getAttribute: (name) => (name in attrs ? attrs[name] : null),
    querySelectorAll: (sel) => {
      if (sel === 'source') {
        return children;
      }
      return [];
    },
  };
}

function fakeDoc(elements, baseURI = 'https://example.com/page/') {
  return {
    baseURI,
    querySelectorAll: (sel) => {
      const tags = sel
        .split(',')
        .map((s) => s.trim().toUpperCase().replace(/\[.*\]$/, ''));
      return elements.filter((e) => tags.includes(e.tagName));
    },
  };
}

test('torrent scan collects bounded unique magnet anchors without reading their targets', () => {
  const magnet = (index) => `magnet:?xt=urn:btih:${index.toString(16).padStart(40, '0')}`;
  const first = magnet(1).replace('magnet:', 'MAGNET:');
  const doc = fakeDoc([
    el('a', {href: first}), el('a', {href: first}), el('a', {href: 'https://example.test/file.torrent'}),
    el('a', {href: `magnet:?${'x'.repeat(16384)}`}), el('video', {href: magnet(2)}),
    ...Array.from({length: 70}, (_, i) => el('a', {href: magnet(i + 3)})),
  ]);
  assert.deepEqual(collectTorrentMagnets(doc), [first, ...Array.from({length: 63}, (_, i) => magnet(i + 3))]);
});

test('mediaType classifies video and audio by extension', () => {
  assert.equal(mediaType('https://example.com/a.mp4'), 'video');
  assert.equal(mediaType('https://example.com/a.WEBM'), 'video');
  assert.equal(mediaType('https://example.com/a.mkv'), 'video');
  assert.equal(mediaType('https://example.com/a.mp3'), 'audio');
  assert.equal(mediaType('https://example.com/a.flac'), 'audio');
  assert.equal(mediaType('https://example.com/a.ogg'), 'audio');
  assert.equal(mediaType('https://example.com/a.png'), null);
  assert.equal(mediaType('https://example.com/a.zip'), null);
  assert.equal(mediaType('not a url'), null);
});

test('mediaType classifies streaming playlists as video', () => {
  assert.equal(mediaType('https://example.com/stream.m3u8'), 'video');
  assert.equal(mediaType('https://example.com/STREAM.M3U8'), 'video');
  assert.equal(mediaType('https://example.com/manifest.mpd'), 'video');
});

test('fileNameFromMediaUrl takes the last path segment', () => {
  assert.equal(
    fileNameFromMediaUrl('https://example.com/v/clip.mp4'),
    'clip.mp4',
  );
  assert.equal(
    fileNameFromMediaUrl('https://example.com/v/my%20song.mp3'),
    'my song.mp3',
  );
  assert.equal(fileNameFromMediaUrl('https://example.com/v/'), 'media');
});

test('collectMedia finds video and audio src and source children', () => {
  const doc = fakeDoc([
    el('video', {src: 'https://cdn.example.com/clip.mp4'}),
    el('video', {}, [
      el('source', {src: 'https://cdn.example.com/a.webm'}),
      el('source', {src: 'https://cdn.example.com/a.mp4'}),
    ]),
    el('audio', {src: 'https://cdn.example.com/song.mp3'}),
    el('audio', {}, [el('source', {src: 'https://cdn.example.com/s.ogg'})]),
  ]);
  const items = collectMedia(doc);
  assert.equal(items.length, 5);
  const byUrl = new Map(items.map((i) => [i.url, i]));
  assert.equal(byUrl.get('https://cdn.example.com/clip.mp4').type, 'video');
  assert.equal(byUrl.get('https://cdn.example.com/a.webm').type, 'video');
  assert.equal(byUrl.get('https://cdn.example.com/song.mp3').type, 'audio');
  assert.equal(byUrl.get('https://cdn.example.com/s.ogg').type, 'audio');
  assert.equal(
    byUrl.get('https://cdn.example.com/clip.mp4').fileName,
    'clip.mp4',
  );
});

test('collectMedia finds media links and resolves relative urls', () => {
  const doc = fakeDoc([
    el('a', {href: '/files/movie.mkv'}),
    el('a', {href: 'https://example.com/files/song.flac'}),
    el('a', {href: '/images/photo.png'}),
    el('a', {href: 'https://example.com/page.html'}),
  ]);
  const items = collectMedia(doc);
  assert.equal(items.length, 2);
  const urls = items.map((i) => i.url).sort();
  assert.deepEqual(urls, [
    'https://example.com/files/movie.mkv',
    'https://example.com/files/song.flac',
  ]);
});

test('collectMedia finds streaming playlist links', () => {
  const doc = fakeDoc([
    el('a', {href: '/streams/live.m3u8'}),
    el('a', {href: 'https://example.com/streams/manifest.mpd'}),
    el('a', {href: 'https://example.com/page.html'}),
  ]);
  const items = collectMedia(doc);
  assert.equal(items.length, 2);
  const byUrl = new Map(items.map((i) => [i.url, i]));
  assert.equal(byUrl.get('https://example.com/streams/live.m3u8').type, 'video');
  assert.equal(
    byUrl.get('https://example.com/streams/live.m3u8').fileName,
    'live.m3u8',
  );
  assert.equal(
    byUrl.get('https://example.com/streams/manifest.mpd').type,
    'video',
  );
});

test('collectMedia dedups the same url and drops blob and data urls', () => {
  const doc = fakeDoc([
    el('video', {src: 'https://cdn.example.com/clip.mp4'}),
    el('a', {href: 'https://cdn.example.com/clip.mp4'}),
    el('video', {src: 'blob:https://example.com/1234'}),
    el('audio', {src: 'data:audio/mp3;base64,AAAA'}),
  ]);
  const items = collectMedia(doc);
  assert.equal(items.length, 1);
  assert.equal(items[0].url, 'https://cdn.example.com/clip.mp4');
});

test('collectMedia ignores images and non-media elements', () => {
  const doc = fakeDoc([
    el('img', {src: 'https://example.com/pic.jpg'}),
    el('video', {poster: 'https://example.com/poster.jpg'}),
  ]);
  assert.deepEqual(collectMedia(doc), []);
});

test('collectMedia attaches the page url as referrer', () => {
  const doc = fakeDoc([
    el('video', {src: 'https://cdn.example.com/clip.mp4'}),
  ]);
  const items = collectMedia(doc);
  assert.equal(items.length, 1);
  assert.equal(items[0].referrer, 'https://example.com/page/');
});

test('scanAndSend does nothing when the extension context is invalidated', () => {
  let calls = 0;
  globalThis.chrome = {
    runtime: {
      sendMessage: () => {
        calls += 1;
        throw new Error('Extension context invalidated.');
      },
    },
  };
  globalThis.document = fakeDoc([
    el('video', {src: 'https://cdn.example.com/clip.mp4'}),
  ]);
  try {
    assert.doesNotThrow(() => scanAndSend());
    assert.equal(calls, 0);
  } finally {
    delete globalThis.chrome;
    delete globalThis.document;
  }
});

test('scanAndSend reports media when the context is valid', () => {
  let sent = null;
  globalThis.chrome = {
    runtime: {
      id: 'test-extension-id',
      sendMessage: (message) => {
        sent = message;
      },
    },
  };
  globalThis.document = fakeDoc([
    el('video', {src: 'https://cdn.example.com/clip.mp4'}),
  ]);
  try {
    scanAndSend();
    assert.equal(sent.type, 'media.found');
    assert.equal(sent.items.length, 1);
    assert.equal(sent.items[0].url, 'https://cdn.example.com/clip.mp4');
  } finally {
    delete globalThis.chrome;
    delete globalThis.document;
  }
});

test('only the active source gets intrinsic dimensions, even after a duplicate', () => {
  const video = Object.assign(el('video', {}, [
    el('source', {src: 'v.mp4', label: '480p'}), el('source', {src: 'alt.mp4', label: '720p'}),
    el('source', {src: 's.mp4', size: '360'}), el('source', {src: 'unknown.mp4', label: '4K'}),
  ]), {currentSrc: 'https://example.com/page/v.mp4', videoWidth: 1920, videoHeight: 1080});
  const rows = collectMedia(fakeDoc([el('video', {src: 'v.mp4'}), video,
    el('audio', {}, [el('source', {src: 'x.mp3', size: '128'})])]));
  assert.deepEqual(rows.map(({fileName, width, height}) => [fileName, width, height]), [
    ['v.mp4', 1920, 1080], ['alt.mp4', undefined, 720], ['s.mp4', undefined, 360],
    ['unknown.mp4', undefined, undefined], ['x.mp3', undefined, undefined],
  ]);
});

test('only the selected video source gets the player title', () => {
  const video = Object.assign(el('video', {title: 'Lesson 3.1'}, [
    el('source', {src: 'selected.m3u8'}), el('source', {src: 'other.m3u8'}),
  ]), {currentSrc: 'https://example.com/page/selected.m3u8'});
  const rows = collectMedia(fakeDoc([video]));
  assert.deepEqual(rows.map(({fileName, videoTitle}) => [fileName, videoTitle]), [
    ['selected.m3u8', 'Lesson 3.1'], ['other.m3u8', undefined],
  ]);
});

test('debounced metadata events publish changed dimensions but skip identical scans', () => {
  const video = el('video', {src: 'movie.mp4'});
  const doc = fakeDoc([video]);
  const events = {}, timers = [], messages = [];
  doc.addEventListener = (type, fn) => { events[type] = fn; };
  require('node:vm').runInNewContext(require('node:fs').readFileSync(require.resolve('../content.js'), 'utf8'), {
    document: doc, URL, chrome: {runtime: {id: 'test', sendMessage: (m) => messages.push(m)}},
    setTimeout: (fn) => timers.push(fn),
  });
  assert.equal(messages[0].items[0].height, undefined);
  assert.equal(typeof events.loadedmetadata, 'function');
  Object.assign(video, {videoWidth: 1280, videoHeight: 720, currentSrc: 'https://example.com/page/movie.mp4'});
  events.loadedmetadata({target: video});
  events.resize({target: video});
  assert.equal(timers.length, 1);
  timers.shift()();
  assert.equal(messages[1].items[0].height, 720);
  events.resize({target: video});
  timers.shift()();
  assert.equal(messages.length, 2);
});
