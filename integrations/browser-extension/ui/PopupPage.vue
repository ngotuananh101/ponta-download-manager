<script setup>
import {computed, ref} from 'vue';
import DownloadAction from './DownloadAction.vue';
import {formatBadge, formatLabel} from './probeFormats.mjs';
import {usePopupMedia} from './usePopupMedia.mjs';
import {usePopupTorrents} from './usePopupTorrents.mjs';

const {chromeApi} = defineProps({chromeApi: {type: Object, required: true}});
const {rows, formats, mediaPending, mediaError, pageProbe, busy, requestQualities, downloadMedia, downloadFormat} = usePopupMedia(chromeApi);
const {torrentRows, openTorrent} = usePopupTorrents(chromeApi);
const count = computed(() => rows.value.length + formats.value.length);
const settingsError = ref(false);
const isNetwork = (item) => item.source === 'network';
const badge = (item) => isNetwork(item) ? item.streamKind.toUpperCase() : item.type;
function streamTitle(item) {
  if (item.title) return item.title;
  return item.streamKind === 'dash' ? 'DASH manifest' : 'HLS playlist';
}
const title = (item) => isNetwork(item) ? streamTitle(item) : item.fileName || item.url;
const hasResolution = (item) => !isNetwork(item) && item.type === 'video' && Number.isInteger(item.height) && item.height > 0;

function openSettings() {
  settingsError.value = false;
  chromeApi.runtime.openOptionsPage(() => {
    settingsError.value = Boolean(chromeApi.runtime.lastError);
  });
}
</script>

<template>
  <main class="popup">
    <header class="topbar">
      <div class="brand">
        <img :src="'./icons/icon48.png'" alt="" width="36" height="36">
        <div><strong>Ponta</strong><span class="eyebrow">Download manager</span></div>
      </div>
      <button id="open-settings" type="button" class="button settings-button" @click="openSettings">
        <svg viewBox="0 0 18 18" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.4"
          stroke-linecap="round" aria-hidden="true">
          <path d="M2.5 4.5h5m4 0h4m-13 9h4m4 0h5"/>
          <circle cx="9.5" cy="4.5" r="2"/><circle cx="8.5" cy="13.5" r="2"/>
        </svg>
        Settings
      </button>
    </header>
    <p v-if="settingsError" role="alert" class="status error">Could not open Settings. Try again from the browser’s extension menu.</p>

    <div class="media">
      <section v-if="torrentRows.length" class="torrents" aria-labelledby="torrent-heading">
        <div class="section-heading"><h1 id="torrent-heading">Torrent links</h1></div>
        <ul id="torrent-list" class="cards">
          <li v-for="(row, i) in torrentRows" :key="row.token" class="card">
            <h2 class="title">Torrent link {{ i + 1 }}</h2>
            <div class="actions">
              <button type="button" class="button" :disabled="row.pending || row.closed" @click="openTorrent(row)">
                {{ row.pending ? 'Opening…' : 'Open in PDM' }}
              </button>
              <output v-if="row.detail" class="feedback" role="status">{{ row.detail }}</output>
            </div>
          </li>
        </ul>
      </section>
      <section aria-labelledby="media-heading">
      <div class="section-heading">
        <h1 id="media-heading">Media on this tab</h1>
        <span v-if="count" class="count">{{ count }} {{ count === 1 ? 'item' : 'items' }}</span>
      </div>
      <output v-if="pageProbe.state === 'loading'" id="probe-status" class="status muted">
        <span class="scan-dot" aria-hidden="true"></span>Checking this page for downloads…
      </output>
      <output v-else-if="pageProbe.message" id="probe-status" class="status" :class="pageProbe.state === 'error' ? 'error' : 'muted'">{{ pageProbe.message }}</output>
      <output v-if="mediaPending && pageProbe.state !== 'loading'" class="status muted">Checking for media…</output>
      <output v-if="mediaError" class="status error">Could not refresh media. Reopen the popup to try again.</output>
      <p v-if="formats.length && pageProbe.probe.title" id="probe-title" class="probe-title">{{ pageProbe.probe.title }}</p>

      <ul v-if="count" id="list" class="cards">
        <li v-for="(row, i) in formats" :key="`format:${row.format.formatId}:${i}`" class="card">
          <div class="metadata"><span class="badge" :class="formatBadge(row.format)">{{ formatBadge(row.format) }}</span><span>Page format</span></div>
          <h2 class="title">{{ formatLabel(row.format) }}</h2>
          <div class="actions">
            <output v-if="row.state.action.detail" class="feedback">{{ row.state.action.detail }}</output>
            <DownloadAction :state="row.state.action" @download="downloadFormat(row)" />
          </div>
        </li>
        <li v-for="row in rows" :key="row.key" class="card">
          <div class="metadata">
            <span class="badge" :class="isNetwork(row.item) ? 'stream' : row.item.type">{{ badge(row.item) }}</span>
            <span v-if="hasResolution(row.item)">{{ row.item.height }}p</span>
            <span v-else>{{ isNetwork(row.item) ? 'Stream playlist' : 'Page media' }}</span>
          </div>
          <h2 class="title" :title="isNetwork(row.item) ? undefined : row.item.url">{{ title(row.item) }}</h2>
          <div v-if="!isNetwork(row.item) || row.item.downloadAvailable || row.item.domId" class="actions">
            <label v-if="isNetwork(row.item) && row.item.downloadAvailable" class="quality">
              <span>Quality</span>
              <select v-model="row.state.height" class="field" :aria-label="`${badge(row.item)} video quality`"
                :disabled="row.state.quality === 'loading' || (row.state.quality === 'ready' && !row.state.heights.length)"
                @focus="requestQualities(row)">
                <option value="">{{ row.state.quality === 'loading' ? 'Loading…' : 'Auto' }}</option>
                <option v-for="height in row.state.heights" :key="height" :value="String(height)">{{ height }}p</option>
              </select>
            </label>
            <DownloadAction :state="row.state.action" @download="downloadMedia(row)" />
            <output v-if="row.state.action.detail" class="feedback">{{ row.state.action.detail }}</output>
          </div>
          <p v-else class="detection-only muted">Detected only · download unavailable</p>
        </li>
      </ul>

      <div v-else-if="!busy && !mediaError" id="empty" class="empty">
        <svg viewBox="0 0 24 24" width="24" height="24" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
          <rect x="3" y="5" width="18" height="14" rx="3"/><path d="m10 9 5 3-5 3z"/>
        </svg>
        <h2>No media found</h2>
        <output class="muted">Start playback and check again.</output>
      </div>
      </section>
    </div>
  </main>
</template>

<style scoped>
.popup { width: 100%; min-height: 320px; max-height: 580px; display: flex; flex-direction: column; }
.topbar {
  display: flex; align-items: center; justify-content: space-between; gap: 8px; flex: none;
  padding: 14px 16px; border-bottom: 1px solid var(--line);
  background: linear-gradient(120deg, #1c2932, var(--surface) 68%);
}
.settings-button { display: inline-flex; align-items: center; gap: 6px; font-size: 13px; }
.media { min-height: 0; overflow: auto; padding: 14px 16px 16px; }
.section-heading { display: flex; align-items: center; justify-content: space-between; gap: 10px; margin-bottom: 10px; }
.section-heading h1 { font-size: 18px; letter-spacing: -.025em; }
.count { flex: none; font-size: 11px; color: var(--muted); padding: 2px 8px; background: var(--raised); border-radius: 20px; }
.status { display: block; padding: 0 16px; margin: 8px 0; font-size: 12px; }
.media .status { padding: 0; }
.torrents { margin-bottom: 16px; }
.scan-dot { display: inline-block; width: 7px; height: 7px; border-radius: 50%; background: var(--accent); margin-right: 5px; }
.probe-title { font-weight: 650; color: var(--muted); margin: 8px 0; }
.cards { display: grid; gap: 9px; padding: 0; margin: 0; list-style: none; }
.card { min-width: 0; padding: 11px; background: var(--surface); border: 1px solid var(--line); border-radius: var(--radius); }
.metadata { display: flex; align-items: center; gap: 8px; font-size: 11px; color: var(--muted); }
.badge { border-radius: 5px; padding: 2px 6px; font-weight: 750; letter-spacing: .06em; text-transform: uppercase; background: var(--raised); }
.badge.video { color: #b3d4ff; background: #213249; }
.badge.audio { color: #d5c4fd; background: #342943; }
.badge.stream { color: var(--accent); background: #1c3745; }
.title, .probe-title {
  overflow-wrap: anywhere; overflow: hidden; display: -webkit-box;
  -webkit-box-orient: vertical; -webkit-line-clamp: 2;
}
.title { font-size: 14px; line-height: 1.4; margin-top: 7px; }
.actions { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; margin-top: 9px; }
.actions .button, .quality { font-size: 12px; }
.quality { display: flex; align-items: center; gap: 6px; color: var(--muted); }
.quality select { color: var(--text); max-width: 118px; }
.feedback { display: block; flex-basis: 100%; color: var(--muted); overflow-wrap: anywhere; font-size: 12px; order: 1; }
.detection-only { font-size: 12px; margin-top: 6px; }
.empty { display: block; text-align: center; padding: 22px 12px; border: 1px dashed var(--line); border-radius: var(--radius); background: var(--surface); }
.empty svg { color: var(--accent); }
.empty h2 { font-size: 15px; margin: 4px 0 2px; }
.empty output { display: block; }
</style>
