import {onMounted, onUnmounted, reactive, ref} from 'vue';

const unknown = 'PDM did not confirm whether the torrent prompt opened. Check PDM before trying again.';
const torrentErrors = new Map([
  ['torrent-busy', 'Close the current PDM download prompt and try again.'],
  ['torrent-link-unavailable', 'This link is no longer available. Reopen the popup to refresh.'],
  ['torrent-upgrade-required', 'Update PDM and its browser host to open torrents.'],
  ['invalid-params', 'This magnet link is not supported.'],
]);

export function usePopupTorrents(chromeApi) {
  const torrentRows = ref([]);
  let mounted = false;
  let version = 0;

  function send(message, done) {
    try {
      chromeApi.runtime.sendMessage(message, (reply) => {
        const error = chromeApi.runtime.lastError;
        if (mounted) done(error ? undefined : reply);
      });
    } catch {
      if (mounted) done(undefined);
    }
  }

  function refresh() {
    const read = ++version;
    send({type: 'torrent.list'}, (reply) => {
      if (read !== version) return;
      const previous = new Map(torrentRows.value.map((row) => [row.token, row]));
      const seen = new Set();
      const next = [];
      for (const {token} of (Array.isArray(reply?.items) ? reply.items.slice(0, 64) : []).filter(Boolean)) {
        if (typeof token !== 'string' || !/^[\da-f]{32}$/.test(token) || seen.has(token)) continue;
        seen.add(token);
        // Do not render names or details received from pages or the host.
        next.push(previous.get(token) ?? reactive({token, pending: false, closed: false, detail: ''}));
      }
      torrentRows.value = next;
    });
  }

  function openTorrent(row) {
    if (row.pending || row.closed || !torrentRows.value.includes(row)) return;
    row.pending = true;
    row.detail = '';
    send({type: 'torrent.open', token: row.token}, (reply) => {
      row.pending = false;
      if (reply?.ok === true) {
        row.closed = true;
        row.detail = 'Torrent prompt opened in PDM.';
        return;
      }
      const uncertain = !reply || reply.code === 'torrent-outcome-unknown';
      row.closed = uncertain || reply?.code === 'torrent-link-unavailable';
      row.detail = uncertain ? unknown : torrentErrors.get(reply.code) ?? 'Could not open the torrent prompt in PDM.';
    });
  }

  const changed = ({type} = {}) => { if (type === 'torrent.changed') refresh(); };
  onMounted(() => {
    mounted = true;
    chromeApi.runtime.onMessage?.addListener(changed);
    refresh();
  });
  onUnmounted(() => {
    mounted = false;
    chromeApi.runtime.onMessage?.removeListener(changed);
  });
  return {torrentRows, openTorrent};
}
