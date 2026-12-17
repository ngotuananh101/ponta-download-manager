// @vitest-environment jsdom
import {afterEach, expect, test} from 'vitest';
import {createApp} from 'vue';
import {fakeChrome, settle} from './fakeChrome.mjs';

const pages = import.meta.glob('../SettingsPage.vue', {eager: true, import: 'default'});
let app;
afterEach(() => { app?.unmount(); app = null; document.body.replaceChildren(); });

async function mount(handlers = {}) {
  const browser = fakeChrome({handlers: {
    'intercept.get': (reply) => reply({enabled: true, excludedSites: ['old.example']}),
    'playlist.capture.status': (reply) => reply({enabled: false}),
    ...handlers,
  }});
  const root = document.body.appendChild(document.createElement('div'));
  const Page = pages['../SettingsPage.vue'];
  expect(Page, 'standalone Vue Settings page').toBeDefined();
  app = createApp(Page, {chromeApi: browser.chromeApi});
  app.mount(root);
  await settle();
  return {...browser, find: (selector) => root.querySelector(selector), root};
}

function change(input, checked) {
  input.checked = checked;
  input.dispatchEvent(new Event('change', {bubbles: true}));
}
function submit(view, value) {
  const input = view.find('#excluded-site');
  input.value = value;
  input.dispatchEvent(new Event('input', {bubbles: true}));
  view.find('form').dispatchEvent(new Event('submit', {bubbles: true, cancelable: true}));
}

test('Settings starts only settings operations and unregisters its listener', async () => {
  const view = await mount();
  expect(view.messages.map(({type}) => type)).toEqual(['intercept.get', 'playlist.capture.status']);
  expect(view.calls.tabs).toBe(0);
  expect(view.find('#intercept').checked).toBe(true);
  expect(view.find('#playlist-capture').checked).toBe(false);
  app.unmount();
  app = null;
  expect(view.listeners.size).toBe(0);
});

test('capture opt-in confirms before showing reload guidance; failed opt-out restores it', async () => {
  let finish;
  const view = await mount({'playlist.capture.set': (reply) => { finish = reply; }});
  const input = view.find('#playlist-capture');
  change(input, true);
  await settle();
  expect(input.disabled).toBe(true);
  expect(view.find('#playlist-hint')).toBeNull();
  finish({enabled: true});
  await settle();
  expect(view.find('#playlist-hint').textContent).toMatch(/Reload/);
  change(input, false);
  finish({ok: false});
  await settle();
  expect(input.checked).toBe(true);
  expect(input.disabled).toBe(false);
  expect(view.root.textContent).toContain('could not be saved');
  expect(view.messages.slice(2)).toEqual([
    {type: 'playlist.capture.set', enabled: true}, {type: 'playlist.capture.set', enabled: false},
  ]);
});

test('rejected interception write restores the checked setting', async () => {
  const view = await mount({'intercept.set': (reply) => reply({ok: false})});
  const input = view.find('#intercept');
  change(input, false);
  await settle();
  expect(input.checked).toBe(true);
  expect(view.root.textContent).toContain('could not be saved');
});

test('exclusions serialize writes, keep errors and drafts during sync, and clear after add', async () => {
  let finish;
  const view = await mount({'intercept.exclusions.update': (reply) => { finish = reply; }});
  submit(view, ' ');
  expect(finish).toBeUndefined();
  submit(view, 'bad site');
  await settle();
  expect(view.find('#excluded-site').disabled).toBe(true);
  expect(view.find('[aria-label="Remove old.example"]').disabled).toBe(true);
  finish({ok: false, code: 'invalid-site'});
  await settle();
  view.emit({type: 'exclusions.changed', excludedSites: ['<site>'], syncPending: true});
  await settle();
  expect(view.find('#excluded-site').value).toBe('bad site');
  expect(view.find('#excluded-status').textContent).toMatch(/valid domain/);
  expect(view.find('#excluded-sync').textContent).toMatch(/Local rules apply/);
  expect(view.find('#excluded-list').textContent).toContain('<site>');
  expect(view.find('#excluded-list site')).toBeNull();
  submit(view, ' new.example ');
  expect(view.messages.at(-1)).toEqual({type: 'intercept.exclusions.update', action: 'add', site: 'new.example'});
  finish({ok: true, excludedSites: ['new.example']});
  await settle();
  expect(view.find('#excluded-site').value).toBe('');
  expect(view.find('#excluded-status').textContent).toBe('');
  expect(view.find('#excluded-sync')).toBeNull();
});

test('failed removal keeps its site and successful removal replaces the list', async () => {
  let finish;
  const view = await mount({'intercept.exclusions.update': (reply) => { finish = reply; }});
  const remove = () => view.find('[aria-label="Remove old.example"]');
  remove().click();
  expect(view.messages.at(-1)).toEqual({type: 'intercept.exclusions.update', action: 'remove', site: 'old.example'});
  finish({ok: false});
  await settle();
  expect(remove()).not.toBeNull();
  expect(view.find('#excluded-status').textContent).toMatch(/could not be saved/);
  remove().click();
  finish({ok: true, excludedSites: []});
  await settle();
  expect(remove()).toBeNull();
});

test('failed settings reads leave their controls disabled', async () => {
  const view = await mount({'intercept.get': (reply) => reply(), 'playlist.capture.status': (reply) => reply()});
  for (const id of ['#intercept', '#playlist-capture', '#excluded-site']) {
    expect(view.find(id).disabled).toBe(true);
  }
  expect(view.root.textContent).toContain('Settings could not be loaded.');
});

test('switch aria-checked tracks native checked state through saves and failures', async () => {
  let finish;
  const view = await mount({'playlist.capture.set': (reply) => { finish = reply; }});
  const intercept = view.find('#intercept');
  const capture = view.find('#playlist-capture');
  expect(intercept.checked).toBe(true);
  expect(intercept.getAttribute('aria-checked')).toBe('true');
  expect(capture.checked).toBe(false);
  expect(capture.getAttribute('aria-checked')).toBe('false');
  change(capture, true);
  await settle();
  expect(capture.checked).toBe(false);
  expect(capture.getAttribute('aria-checked')).toBe('false');
  finish({enabled: true});
  await settle();
  expect(capture.checked).toBe(true);
  expect(capture.getAttribute('aria-checked')).toBe('true');
  change(capture, false);
  await settle();
  finish({ok: false});
  await settle();
  expect(capture.checked).toBe(true);
  expect(capture.getAttribute('aria-checked')).toBe('true');
  change(intercept, false);
  await settle();
  expect(intercept.checked).toBe(true);
  expect(intercept.getAttribute('aria-checked')).toBe('true');
});

test('settings status messages use native output elements', async () => {
  let interceptDone, captureDone, exclusionDone;
  const view = await mount({
    'intercept.get': (reply) => { interceptDone = reply; },
    'playlist.capture.status': (reply) => { captureDone = reply; },
    'playlist.capture.set': (reply) => reply({enabled: true}),
    'intercept.exclusions.update': (reply) => { exclusionDone = reply; },
  });
  expect([...view.root.querySelectorAll('output')].map((el) => el.textContent.trim()))
    .toEqual(['Loading…', 'Loading…']);
  expect(view.root.querySelector('[role="status"]')).toBeNull();
  interceptDone({enabled: true, excludedSites: ['old.example']});
  captureDone({enabled: false});
  await settle();
  submit(view, 'new.example');
  await settle();
  expect(view.find('output.muted').textContent.trim()).toBe('Saving sites…');
  view.emit({type: 'exclusions.changed', excludedSites: ['old.example', 'new.example'], syncPending: true});
  await settle();
  expect(view.find('#excluded-sync').tagName).toBe('OUTPUT');
  expect(view.find('#excluded-sync').textContent).toContain('Desktop sync pending');
  exclusionDone({ok: true, excludedSites: ['old.example', 'new.example']});
  await settle();
  change(view.find('#playlist-capture'), true);
  await settle();
  const hint = view.find('#playlist-hint');
  expect(hint.tagName).toBe('OUTPUT');
  expect(hint.hasAttribute('role')).toBe(false);
  expect(view.root.querySelector('[role="status"]')).toBeNull();
});
