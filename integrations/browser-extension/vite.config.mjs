import {copyFile, mkdir} from 'node:fs/promises';
import {dirname, resolve} from 'node:path';
import {defineConfig} from 'vite';
import vue from '@vitejs/plugin-vue';
import manifest from './extension/manifest.json' with {type: 'json'};

const root = import.meta.dirname;
const runtimeFiles = new Set([
  'manifest.json', manifest.background.service_worker, ...manifest.background.scripts,
  ...manifest.content_scripts.flatMap(({js}) => js),
  ...Object.values(manifest.icons), ...Object.values(manifest.action.default_icon),
]);

export default defineConfig({
  root,
  base: './',
  publicDir: false,
  plugins: [vue(), {
    name: 'extension-runtime-files',
    apply: 'build',
    async writeBundle({dir}) {
      await Promise.all([...runtimeFiles].map(async (file) => {
        const target = resolve(dir, file);
        await mkdir(dirname(target), {recursive: true});
        await copyFile(resolve(root, 'extension', file), target);
      }));
    },
  }],
  build: {
    target: ['chrome112', 'firefox112'],
    modulePreload: {polyfill: false},
    rolldownOptions: {input: {popup: resolve(root, 'popup.html'), options: resolve(root, 'options.html')}},
  },
  test: {include: ['ui/test/*.test.mjs']},
});
