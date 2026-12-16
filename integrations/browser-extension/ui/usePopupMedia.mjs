import {computed, onMounted, onUnmounted, reactive, ref} from 'vue';
import {fileNameForProbe, probeState} from './probeFormats.mjs';

const rowKey = (item) => item.source === 'network' ? `stream:${item.candidateId}` : `media:${item.url}`;
const isFresh = (item, time) => item.source !== 'network' || (item.expiresAt ?? Infinity) > time;
const needsQuality = (item) => item.source === 'network' && item.downloadAvailable;
const newAction = () => reactive({download: 'idle', detail: ''});
const newState = (action = newAction()) => reactive({height: '', heights: [], quality: 'idle', action});

// Stream errors are deliberately local copy, never raw downloader diagnostics.
const streamErrors = new Map([
  ['stream-candidate-unavailable', 'This playlist is no longer available.'],
  ['media-unavailable', 'This media item is no longer available.'],
  ['stream-upgrade-required', 'Update the Ponta desktop app to download this stream.'],
  ['stream-download-disabled', 'Stream downloads are not enabled.'],
  ['invalid-height', 'Select Auto or reopen the popup to refresh qualities.'],
  ['native-host-missing', 'Could not reach the Ponta desktop app.'],
]);

export function usePopupMedia(chromeApi, {
  now = Date.now, setTimer = setTimeout, clearTimer = clearTimeout,
} = {}) {
  const rows = ref([]);
  const mediaPending = ref(true);
  const mediaError = ref(false);
  const pageProbe = ref({state: 'loading'});
  const formats = ref([]);
  const busy = computed(() => mediaPending.value || pageProbe.value.state === 'loading');
  const states = new Map();
  // Download actions outlive a hidden row: the same candidate ID can renew
  // before background replies to the expiry refresh. Do not allow a second send.
  const streamActions = new Map();
  const queue = [];
  let active = true;
  let autoProbes = 0;
  let inFlight = 0;
  let version = 0;
  let expiry;
  let tabUrl;

  function send(message, done = () => {}) {
    chromeApi.runtime.sendMessage(message, (reply) => {
      const error = chromeApi.runtime.lastError;
      if (active) done(error ? undefined : reply);
    });
  }

  const current = ({key, state}) => {
    const latest = states.get(key);
    return latest?.state === state && isFresh(latest.item, now());
  };

  function runQueue() {
    while (inFlight < 2 && queue.length) {
      const row = queue.shift();
      if (!current(row)) continue;
      inFlight++;
      send({type: 'playlist.probe', candidateId: row.item.candidateId}, (reply) => {
        inFlight--;
        if (current(row)) {
          const values = reply?.ok && Array.isArray(reply.heights) ? reply.heights : [];
          row.state.heights = [...new Set(values.filter((height) => Number.isInteger(height) && height > 0 && height <= 16384))]
            .sort((a, b) => b - a);
          row.state.quality = 'ready';
        }
        runQueue();
      });
    }
  }

  function requestQualities(row) {
    if (!current(row) || row.state.quality !== 'idle') return;
    row.state.quality = 'loading';
    queue.push(row);
    runQueue();
  }

  function applyMedia(items) {
    clearTimer(expiry);
    const time = now();
    const seen = new Set();
    const next = [];
    let nextExpiry = Infinity;
    for (const item of items) {
      const key = rowKey(item);
      if (seen.has(key) || !isFresh(item, time)) continue;
      seen.add(key);
      const row = {item, key, state: states.get(key)?.state ?? newState(streamActions.get(key))};
      states.set(key, row);
      next.push(row);
      if (item.source === 'network') nextExpiry = Math.min(nextExpiry, item.expiresAt ?? Infinity);
    }
    for (const key of states.keys()) if (!seen.has(key)) states.delete(key);
    rows.value = next;
    for (const row of next) {
      if (autoProbes >= 2) break;
      if (needsQuality(row.item) && row.state.quality === 'idle') {
        autoProbes++;
        requestQualities(row);
      }
    }
    if (Number.isFinite(nextExpiry)) expiry = setTimer(() => {
      applyMedia(rows.value.map(({item}) => item));
      refreshMedia();
    }, nextExpiry - time);
  }

  function refreshMedia() {
    const request = ++version;
    send({type: 'media.list'}, (reply) => {
      if (request !== version) return;
      mediaPending.value = false;
      mediaError.value = !Array.isArray(reply?.items);
      if (!mediaError.value) applyMedia(reply.items);
    });
  }

  function onMessage(message) {
    if (message?.type === 'media.changed') refreshMedia();
  }

  function download(state, message, {stream = false, network = false} = {}) {
    if (!['idle', 'failed'].includes(state.download)) return;
    state.download = 'sending';
    state.detail = '';
    send(message, (reply) => {
      if (stream && (!reply || reply.code === 'stream-outcome-unknown')) {
        state.download = 'unconfirmed';
        state.detail = 'Check Ponta before adding this stream again.';
      } else if (reply?.ok === true) {
        state.download = 'sent';
      } else {
        state.download = 'failed';
        state.detail = (network ? streamErrors.get(reply?.code) : reply?.message) || 'Could not send the download to Ponta. Try again.';
      }
    });
  }

  function downloadMedia(row) {
    if (!current(row)) return;
    const {item, state, key} = row;
    if (item.source !== 'network') {
      download(state.action, {type: 'media.download', url: item.url, fileName: item.fileName, referrer: item.referrer});
    } else if (item.downloadAvailable) {
      streamActions.set(key, state.action);
      download(state.action, {type: 'playlist.download', candidateId: item.candidateId,
        ...(state.height && {height: Number(state.height)})}, {stream: true, network: true});
    } else if (item.domId) {
      streamActions.set(key, state.action);
      download(state.action, {type: 'media.download', domId: item.domId}, {network: true});
    }
  }

  function downloadFormat({format, state}) {
    download(state.action, {type: 'ytdlp.download', url: tabUrl, referrer: tabUrl, formatId: format.formatId,
      fileName: fileNameForProbe(pageProbe.value.probe, format)});
  }

  onMounted(() => {
    chromeApi.runtime.onMessage?.addListener(onMessage);
    // Opening the toolbar popup still triggers desktop exclusion sync.
    send({type: 'intercept.get'});
    refreshMedia();
    if (!chromeApi.tabs?.query) {
      pageProbe.value = {state: 'idle'};
      return;
    }
    chromeApi.tabs.query({active: true, currentWindow: true}, (tabs) => {
      const error = chromeApi.runtime.lastError;
      if (!active) return;
      tabUrl = error ? undefined : tabs?.[0]?.url;
      if (!/^https?:\/\//i.test(tabUrl ?? '')) {
        pageProbe.value = {state: 'idle'};
        return;
      }
      send({type: 'ytdlp.probe'}, (reply) => {
        const result = probeState(reply);
        pageProbe.value = result;
        if (result.state === 'formats') formats.value = result.probe.formats.map((format) => ({format, state: newState()}));
      });
    });
  });

  onUnmounted(() => {
    active = false;
    clearTimer(expiry);
    queue.length = 0;
    chromeApi.runtime.onMessage?.removeListener(onMessage);
  });

  return {rows, formats, mediaPending, mediaError, pageProbe, busy, requestQualities, downloadMedia, downloadFormat};
}
