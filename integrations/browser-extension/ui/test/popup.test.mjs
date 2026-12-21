// @vitest-environment jsdom
import {afterEach, expect, test, vi} from 'vitest';
import {createApp} from 'vue';
import {fakeChrome, settle} from './fakeChrome.mjs';

const pages = import.meta.glob('../PopupPage.vue', {eager: true, import: 'default'});
const stream = (candidateId, extra = {}) => ({source: 'network', streamKind: 'hls', candidateId,
  downloadAvailable: true, ...extra});
const video = {type: 'video', url: 'https://example.test/clip.mp4', fileName: 'clip.mp4',
  referrer: 'https://example.test/watch', height: 720};
const format = {formatId: '22', height: 1080, ext: 'mp4', vcodec: 'avc', acodec: 'aac'};
const probe = {ok: true, probe: {title: 'A / movie', supported: true, formats: [format]}};
let app;
afterEach(() => { app?.unmount(); app = null; document.body.replaceChildren(); vi.useRealTimers(); });

async function mount({items = [], handlers = {}, tab} = {}) {
  const browser = fakeChrome({tab, handlers: {
    'intercept.get': (reply) => reply({enabled: true}),
    'media.list': (reply) => reply({items}),
    'playlist.probe': (reply) => reply({ok: true, heights: [720, 1080, 720, -1, 32000, '480']}),
    ...handlers,
  }});
  const root = document.body.appendChild(document.createElement('div'));
  const Page = pages['../PopupPage.vue'];
  expect(Page, 'Vue popup page').toBeDefined();
  app = createApp(Page, {chromeApi: browser.chromeApi});
  app.mount(root);
  await settle();
  const rows = () => [...root.querySelectorAll('#list > li')];
  return {...browser, root, rows, find: (selector) => root.querySelector(selector),
    download: (i = 0) => rows()[i]?.querySelector('button'), quality: (i = 0) => rows()[i]?.querySelector('select'),
    refresh: async () => { browser.emit({type: 'media.changed'}); await settle(); }};
}

function choose(select, value) {
  select.value = value;
  select.dispatchEvent(new Event('change', {bubbles: true}));
}

test('Settings opens the browser options tab without loading inline controls', async () => {
  const view = await mount();
  expect(view.messages.map(({type}) => type)).toEqual(['intercept.get', 'media.list', 'ytdlp.probe', 'torrent.list']);
  view.find('#open-settings').click();
  expect(view.calls.options).toBe(1);
  expect(view.find('form, input, details')).toBeNull();
  app.unmount();
  app = null;
  expect(view.listeners.size).toBe(0);
});

test('torrent popup sends only an opaque token and never renders raw torrent data', async () => {
  const magnet = 'magnet:?xt=urn:btih:secret';
  let finish;
  const view = await mount({handlers: {
    'torrent.list': (done) => done({items: [{token: 'a'.repeat(32), name: magnet, magnet}]}),
    'torrent.open': (done) => { finish = done; },
  }});
  expect(view.root.textContent).toContain('Torrent links');
  expect(view.root.innerHTML).not.toContain(magnet);
  expect(view.messages.some(({type}) => type === 'torrent.open')).toBe(false);
  const action = view.find('#torrent-list button');
  action.click();
  expect(view.messages.at(-1)).toEqual({type: 'torrent.open', token: 'a'.repeat(32)});
  await settle();
  expect(action.disabled).toBe(true);
  finish({ok: false, code: 'torrent-outcome-unknown', message: magnet});
  await settle();
  expect(view.root.textContent).toContain('PDM did not confirm');
  expect(view.find('#torrent-list output').hasAttribute('role')).toBe(false);
  expect(view.root.innerHTML).not.toContain(magnet);
  expect(action.disabled).toBe(true);
});

test('stream title is text, captured URL stays private, and selection survives refresh', async () => {
  const view = await mount({items: [stream('one', {title: 'Bài 3.1 <video>', url: 'https://example.test/private?token=hidden'})]});
  expect(view.rows()[0].textContent).toContain('Bài 3.1 <video>');
  expect(view.rows()[0].querySelector('video')).toBeNull();
  expect(view.root.innerHTML).not.toContain('token=hidden');
  expect([...view.quality().options].map(({label}) => label)).toEqual(['Auto', '1080p', '720p']);
  choose(view.quality(), '720');
  await view.refresh();
  expect(view.quality().value).toBe('720');
  view.download().click();
  expect(view.messages.at(-1)).toEqual({type: 'playlist.download', candidateId: 'one', height: 720});
});

for (const [name, reply, label, disabled] of [
  ['accepted', {ok: true}, 'Sent', true],
  ['rejected', {ok: false, message: 'Could not add this stream'}, 'Failed', false],
  ['unconfirmed', {ok: false, code: 'stream-outcome-unknown'}, 'Not confirmed', true],
  ['missing ACK', undefined, 'Not confirmed', true],
]) {
  test(`${name} stream ACK stays visible across refresh`, async () => {
    let finish;
    const view = await mount({items: [stream('one')], handlers: {'playlist.download': (done) => { finish = done; }}});
    view.download().click();
    await view.refresh();
    expect(view.download().textContent.trim()).toBe('Sending…');
    expect(view.download().disabled).toBe(true);
    finish(reply);
    await view.refresh();
    expect(view.download().textContent.trim()).toBe(label);
    expect(view.download().disabled).toBe(disabled);
    expect(view.messages.filter(({type}) => type === 'playlist.download')).toEqual([
      {type: 'playlist.download', candidateId: 'one'},
    ]);
  });
}

test('detection-only network rows use opaque DOM fallback when present', async () => {
  const view = await mount({items: [stream('a', {downloadAvailable: false}), stream('b', {downloadAvailable: false, domId: 'dom'})]});
  expect(view.download()).toBeNull();
  expect(view.quality(1)).toBeNull();
  view.download(1).click();
  expect(view.messages.at(-1)).toEqual({type: 'media.download', domId: 'dom'});
});

test('page formats precede scanned media and downloads keep their exact payloads', async () => {
  let reply;
  const view = await mount({items: [video, {type: 'audio', url: 'https://example.test/audio', height: 123}],
    handlers: {'ytdlp.probe': (done) => { reply = done; }, 'media.download': (done) => done({ok: true}),
      'ytdlp.download': (done) => done({ok: false, message: 'Try later'})}});
  expect(view.rows()[0].textContent).toContain('720p');
  expect(view.rows()[1].textContent).not.toContain('123p');
  expect(view.find('#probe-status').textContent).toContain('Checking this page');
  view.download().click();
  expect(view.messages.at(-1)).toEqual({type: 'media.download', url: video.url, fileName: video.fileName, referrer: video.referrer});
  reply(probe);
  await settle();
  expect(view.rows()[0].textContent).toContain('1080p');
  expect(view.find('#probe-title').textContent).toContain('A / movie');
  expect(view.download(1).textContent.trim()).toBe('Sent');
  view.download().click();
  await settle();
  expect(view.messages.at(-1)).toEqual({type: 'ytdlp.download', formatId: '22', fileName: 'A movie.mp4',
    url: 'https://example.test/video', referrer: 'https://example.test/video'});
  expect(view.download().textContent.trim()).toBe('Failed');
  expect(view.download().title).toBe('Try later');
});

test('empty state waits for both sources, including pending media list', async () => {
  let list;
  const view = await mount({handlers: {'media.list': (done) => { list = done; },
    'ytdlp.probe': (done) => done({ok: true, probe: {supported: false, errorCode: 'yt-dlp-unsupported'}})}});
  expect(view.find('#empty')).toBeNull();
  list({items: []});
  await settle();
  expect(view.find('#empty').textContent).toContain('No media found');
  expect(view.find('#probe-status').textContent).toContain('does not support');
});

for (const tab of [null, {url: 'about:blank'}]) {
  test(`skips page probe for ${tab?.url ?? 'no tab'}`, async () => {
    const view = await mount({tab});
    expect(view.messages.some(({type}) => type === 'ytdlp.probe')).toBe(false);
    expect(view.find('#empty')).not.toBeNull();
  });
}

test('latest media scan wins over older replies', async () => {
  const reads = [];
  const view = await mount({handlers: {'media.list': (done) => reads.push(done)}});
  await view.refresh();
  reads[1]({items: [stream('fresh', {title: 'Fresh playlist'})]});
  reads[0]({items: [video]});
  await settle();
  expect(view.rows()).toHaveLength(1);
  expect(view.rows()[0].textContent).toContain('Fresh playlist');
});

test('expiry removes network rows even while refresh waits and late quality replies are ignored', async () => {
  vi.useFakeTimers();
  const reads = [], probes = [];
  const view = await mount({handlers: {'media.list': (done) => reads.push(done),
    'playlist.probe': (done) => probes.push(done)}});
  reads[0]({items: [stream('old', {expiresAt: Date.now() + 20})]});
  await settle();
  expect(view.rows()).toHaveLength(1);
  vi.advanceTimersByTime(20);
  await settle();
  expect(reads).toHaveLength(2);
  expect(view.rows()).toHaveLength(0);
  reads[1]({items: [stream('old')]});
  probes[0]({ok: true, heights: [600]});
  probes[1]({ok: false});
  await settle();
  expect([...view.quality().options].map(({label}) => label)).toEqual(['Auto']);
  view.download().click();
  expect(view.messages.at(-1)).toEqual({type: 'playlist.download', candidateId: 'old'});
});

test.each([
  [{ok: false, code: 'stream-outcome-unknown'}, 'Not confirmed'],
  [{ok: true}, 'Sent'],
])('a renewed candidate reuses its download ACK (%j)', async (ack, label) => {
  vi.useFakeTimers();
  const reads = [];
  let finish;
  const view = await mount({handlers: {'media.list': (done) => reads.push(done),
    'playlist.download': (done) => { finish = done; }}});
  reads[0]({items: [stream('renewed', {expiresAt: Date.now() + 20})]});
  await settle();
  view.download().click();
  vi.advanceTimersByTime(20);
  await settle();
  expect(view.rows()).toHaveLength(0);
  reads[1]({items: [stream('renewed', {expiresAt: Date.now() + 200})]});
  await settle();
  expect(view.download().textContent.trim()).toBe('Sending…');
  expect(view.download().disabled).toBe(true);
  finish(ack);
  await settle();
  expect(view.download().textContent.trim()).toBe(label);
  expect(view.download().disabled).toBe(true);
  view.download().click();
  expect(view.messages.filter(({type}) => type === 'playlist.download')).toHaveLength(1);
});

test('an in-flight quality reply uses the refreshed expiry of the same candidate', async () => {
  vi.useFakeTimers();
  const start = Date.now();
  const items = [stream('same', {expiresAt: start + 20})];
  let probeDone;
  const view = await mount({items, handlers: {'playlist.probe': (done) => { probeDone = done; }}});
  items[0] = stream('same', {expiresAt: start + 200});
  await view.refresh();
  vi.advanceTimersByTime(50);
  probeDone({ok: true, heights: [720]});
  await settle();
  expect([...view.quality().options].map(({label}) => label)).toEqual(['Auto', '720p']);
});

test('quality loads at most two at once and skips a removed candidate queued by focus', async () => {
  const items = ['first', 'second', 'third', 'fourth'].map((id) => stream(id));
  const probes = [];
  const view = await mount({items, handlers: {'playlist.probe': (done, request) => probes.push({done, id: request.candidateId})}});
  expect(probes.map(({id}) => id)).toEqual(['first', 'second']);
  view.quality(2).focus();
  view.quality(3).focus();
  expect(probes).toHaveLength(2);
  items.splice(2, 1);
  await view.refresh();
  probes[0].done({ok: true, heights: [720]});
  await settle();
  expect(probes.map(({id}) => id)).toEqual(['first', 'second', 'fourth']);
});

test('status regions use native output elements without explicit status roles', async () => {
  let list, probe, finish;
  const view = await mount({
    items: [stream('one')],
    handlers: {
      'media.list': (done) => { list = done; },
      'ytdlp.probe': (done) => { probe = done; },
      'playlist.download': (done) => { finish = done; },
    },
  });
  const probeStatus = view.find('#probe-status');
  expect(probeStatus.tagName).toBe('OUTPUT');
  expect(probeStatus.hasAttribute('role')).toBe(false);
  expect(view.root.querySelector('[role="status"]')).toBeNull();
  probe({ok: true, probe: {supported: false, errorCode: 'yt-dlp-unsupported'}});
  list({items: [stream('one')]});
  await settle();
  view.download().click();
  await settle();
  finish({ok: false, code: 'stream-upgrade-required'});
  await settle();
  const feedback = view.find('.feedback');
  expect(feedback.tagName).toBe('OUTPUT');
  expect(feedback.hasAttribute('role')).toBe(false);
  expect(feedback.title).toBe('');
  expect(feedback.textContent).toContain('Update the Ponta desktop app');
  expect(view.root.querySelector('[role="status"]')).toBeNull();
});

test('empty state uses native output while keeping its copy', async () => {
  const view = await mount({
    handlers: {
      'media.list': (reply) => reply({items: []}),
      'ytdlp.probe': (reply) => reply({ok: true, probe: {supported: false, errorCode: 'yt-dlp-unsupported'}}),
    },
  });
  const empty = view.find('#empty');
  expect(empty.tagName).toBe('DIV');
  expect(empty.querySelector('h2').textContent).toBe('No media found');
  const emptyStatus = empty.querySelector('output.muted');
  expect(emptyStatus.tagName).toBe('OUTPUT');
  expect(emptyStatus.hasAttribute('role')).toBe(false);
  expect(emptyStatus.textContent).toBe('Start playback and check again.');
  expect(view.root.querySelector('[role="status"]')).toBeNull();
});
