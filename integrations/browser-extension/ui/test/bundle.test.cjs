const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {JSDOM} = require('jsdom');

const root = path.resolve(__dirname, '../..');
const dist = path.join(root, 'dist');
const read = (relative) => fs.readFileSync(path.join(dist, relative), 'utf8');

test('production bundle contains both extension pages and preserves manifest identity', () => {
  assert.ok(fs.existsSync(path.join(dist, 'options.html')), 'options.html must be in the built extension');
  const manifest = JSON.parse(read('manifest.json'));
  const source = JSON.parse(fs.readFileSync(path.join(root, 'extension/manifest.json'), 'utf8'));
  assert.equal(manifest.action.default_popup, 'popup.html');
  assert.deepEqual(manifest.options_ui, {page: 'options.html', open_in_tab: true});
  assert.equal(manifest.key, source.key);
  assert.deepEqual(manifest.browser_specific_settings, source.browser_specific_settings);
  assert.deepEqual(manifest.permissions, source.permissions);
  assert.equal(manifest.content_security_policy, undefined);
  for (const file of [manifest.background.service_worker, ...manifest.background.scripts,
    ...manifest.content_scripts.flatMap(({js}) => js), ...Object.values(manifest.icons),
    ...Object.values(manifest.action.default_icon)]) assert.ok(read(file).length, file);
  for (const file of fs.readdirSync(dist, {recursive: true})) {
    assert.doesNotMatch(file, /(?:^|[/\\])(?:test|node_modules|ui)(?:[/\\]|$)|\.vue$|\.map$|^popup(?:_probe)?\.js$/);
    if (file.startsWith(`assets${path.sep}`) && file.endsWith('.js')) {
      assert.doesNotMatch(read(file), /\b(?:eval|new Function)\s*\(/);
    }
  }
});

test('popup requests a readable size before Vue mounts without fixing Settings width', () => {
  for (const page of ['popup', 'options']) {
    const dom = new JSDOM(read(`${page}.html`));
    try {
      const {document, getComputedStyle} = dom.window;
      for (const link of document.querySelectorAll('link[rel="stylesheet"]')) {
        const style = document.createElement('style');
        style.textContent = read(link.getAttribute('href'));
        link.replaceWith(style);
      }
      const body = getComputedStyle(document.body);
      if (page === 'options') {
        assert.doesNotMatch(body.width, /^\d+px$/);
      } else {
        assert.match(body.width, /^\d+px$/, 'toolbar popup needs a width independent of its initial viewport');
        assert.ok(Number.parseFloat(body.width) >= 500, 'leave room for media titles and controls');
        assert.ok(Number.parseFloat(body.minHeight) >= 300, 'keep the popup readable while loading or empty');
      }
    } finally {
      dom.window.close();
    }
  }
});

for (const page of ['popup', 'options']) {
  test(`${page} loads only local scripts and styles`, () => {
    const html = read(`${page}.html`);
    const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
    assert.ok(scripts.length);
    for (const [, attrs, body] of scripts) {
      assert.equal(body.trim(), '');
      const [, src] = attrs.match(/\bsrc="([^"]+)"/) || [];
      assert.match(src, /^(?:\.\/)?[\w/-]+\.js$/);
      assert.doesNotMatch(read(src), /\b(?:eval|new Function)\s*\(/);
    }
    for (const [, href] of html.matchAll(/<(?:link|img)\b[^>]*\b(?:href|src)="([^"]+)"/gi)) {
      assert.match(href, /^(?:\.\/)?[\w/-]+\.(?:css|js|png)$/);
      assert.ok(read(href).length);
    }
  });
}
