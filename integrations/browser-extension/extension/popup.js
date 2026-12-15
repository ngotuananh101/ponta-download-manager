// PDM popup: one list of everything downloadable on the active tab —
// the formats the yt-dlp probe found for the page and the video/audio
// the content script scanned — plus the Settings menu: the
// download-interception and playlist switches and the excluded sites.
// The probe helpers live in popup_probe.js (loaded before this file);
// in node tests they come from require('./popup_probe.js') instead.
const probeHelpers =
  typeof module !== 'undefined' && module.exports
    ? require('./popup_probe.js')
    : globalThis;

function initPopup(doc, chromeApi, {
  now = Date.now, setTimer = setTimeout, clearTimer = clearTimeout,
} = {}) {
  const listEl = doc.getElementById('list');
  const emptyEl = doc.getElementById('empty');
  const toggleEl = doc.getElementById('intercept');
  const captureToggle = doc.getElementById('playlist-capture');
  const captureHint = doc.getElementById('playlist-hint');
  const siteForm = doc.getElementById('excluded-form');
  const siteInput = doc.getElementById('excluded-site');
  const siteAdd = doc.getElementById('excluded-add');
  const siteList = doc.getElementById('excluded-list');
  const siteStatus = doc.getElementById('excluded-status');
  const siteSync = doc.getElementById('excluded-sync');
  function showSync(reply) {
    siteSync.hidden = !reply.syncPending;
    siteSync.textContent = reply.syncPending ? 'Desktop sync pending. Local rules apply.' : '';
  }
  let excludedSites = [];
  let exclusionsReady = false;
  let exclusionSaving = false;
  let captureJustEnabled = false;

  // The two sources render into the same list. Page media is known as
  // soon as storage answers; the yt-dlp formats arrive later, after the
  // probe, and outrank the page scan (the probe knows the real streams
  // behind a player page, which a scan cannot see). Re-rendering the
  // whole list on every update keeps one ordering rule: formats on top,
  // then page media, never two half-lists side by side.
  let mediaItems = [];
  let formatRows = [];
  // Probe responses rebuild rows; retain each stream button's send state.
  const buttons = new Map();
  const qualities = new Map();
  const rowKey = (item) => item.source === 'network' ? `stream:${item.candidateId}` : item.url;
  let lazyProbes = 0;
  let probing = 0;
  const waiting = [];

  function runQualityProbes() {
    while (probing < 2 && waiting.length) {
      const {candidateId, select} = waiting.shift();
      if (qualities.get(candidateId) !== select) continue;
      probing++;
      chromeApi.runtime.sendMessage({type: 'playlist.probe', candidateId}, (reply) => {
        const error = chromeApi.runtime.lastError;
        probing--;
        if (qualities.get(candidateId) === select) {
          probeHelpers.setQualityOptions(doc, select, !error && reply?.ok ? reply.heights : []);
        }
        runQualityProbes();
      });
    }
  }

  function qualitySelector(item) {
    const {candidateId} = item;
    if (qualities.has(candidateId)) return qualities.get(candidateId);
    const select = doc.createElement('select');
    qualities.set(candidateId, select);
    select.className = 'quality';
    select.setAttribute?.('aria-label', `${item.streamKind.toUpperCase()} video quality`);
    probeHelpers.setQualityOptions(doc, select, []);
    let requested = false;
    const probe = () => {
      if (requested) return;
      requested = true;
      select.disabled = true;
      select.children[0].textContent = 'Loading…';
      select.title = 'Checking video qualities…';
      waiting.push({candidateId, select});
      runQualityProbes();
    };
    // Never automatically start a probe for every playlist on a busy page.
    if (lazyProbes++ < 2) probe();
    else {
      select.disabled = false;
      select.title = 'Focus to check available qualities';
      select.addEventListener('focus', probe);
    }
    return select;
  }
  // Whether the probe has answered (or will never run). Until then the
  // page scan's empty list proves nothing about the page.
  let probeSettled = false;

  function renderMediaRow(item) {
    const row = doc.createElement('li');
    const network = item.source === 'network';
    const badge = doc.createElement('span');
    badge.className = network ? 'badge' : 'badge ' + item.type;
    badge.textContent = network ? item.streamKind.toUpperCase() : item.type;
    const name = doc.createElement('span');
    name.className = 'name';
    name.textContent = network
      ? item.title || (item.streamKind === 'dash' ? 'DASH manifest' : 'HLS playlist')
      : item.fileName || item.url;
    if (!network) name.title = item.url;
    row.append(badge, name);
    if (network && !item.downloadAvailable && !item.domId) return row;
    const stream = network && item.downloadAvailable;
    const quality = stream ? qualitySelector(item) : null;
    if (quality) row.append(quality);
    if (!network && item.type === 'video' && Number.isInteger(item.height) && item.height > 0) {
      const label = doc.createElement('span');
      label.className = 'resolution';
      label.textContent = `${item.height}p`;
      row.append(label);
    }
    const key = rowKey(item);
    if (buttons.has(key)) {
      row.append(buttons.get(key));
      return row;
    }
    const button = doc.createElement('button');
    buttons.set(key, button);
    button.textContent = 'Download';
    button.addEventListener('click', () => {
      button.disabled = true;
      button.textContent = 'Sending…';
      // The background answers with PDM's own result, so the button
      // reports what happened instead of assuming it worked.
      chromeApi.runtime.sendMessage(
        stream ? {type: 'playlist.download', candidateId: item.candidateId,
          ...(quality.value && {height: Number(quality.value)})}
          : network ? {type: 'media.download', domId: item.domId} : {
          type: 'media.download',
          url: item.url,
          fileName: item.fileName,
          referrer: item.referrer,
        },
        (reply) => {
          const disconnected = chromeApi.runtime.lastError;
          if (stream && (disconnected || !reply || reply.code === 'stream-outcome-unknown')) {
            button.textContent = 'Not confirmed';
            button.title = 'Check PDM before trying to add this stream again.';
            return;
          }
          probeHelpers.markDownloadButton(button, reply);
        },
      );
    });
    row.append(button);
    return row;
  }

  function renderCaptureHint() {
    if (!captureToggle || !captureHint) return;
    captureHint.hidden = captureToggle.disabled || !captureToggle.checked || !captureJustEnabled ||
      mediaItems.some(({source}) => source === 'network');
    if (!captureHint.hidden) captureHint.textContent = 'Reload this tab to detect stream playlists.';
  }

  // Excluded sites: the background owns the list (it validates and
  // stores it), so the popup only renders what it last confirmed. One
  // save at a time keeps the rendered list and storage from diverging;
  // a rejected save leaves both the list and the typed text untouched.
  function showExclusionStatus(message) {
    siteStatus.hidden = !message;
    siteStatus.textContent = message;
    siteStatus.className = message ? 'error' : '';
  }

  function renderExclusions() {
    const locked = !exclusionsReady || exclusionSaving;
    siteInput.disabled = locked;
    siteAdd.disabled = locked;
    siteList.innerHTML = '';
    for (const site of excludedSites) {
      const row = doc.createElement('li');
      const name = doc.createElement('span');
      name.className = 'site';
      name.textContent = site;
      name.title = site;
      const remove = doc.createElement('button');
      remove.type = 'button';
      remove.className = 'remove';
      remove.textContent = 'Remove';
      remove.setAttribute?.('aria-label', `Remove ${site}`);
      remove.disabled = locked;
      remove.addEventListener('click', () => saveExclusion('remove', site));
      row.append(name, remove);
      siteList.append(row);
    }
  }

  function saveExclusion(action, site) {
    if (!exclusionsReady || exclusionSaving) return;
    exclusionSaving = true;
    renderExclusions();
    chromeApi.runtime.sendMessage({type: 'intercept.exclusions.update', action, site}, (reply) => {
      const error = chromeApi.runtime.lastError;
      exclusionSaving = false;
      if (!error && reply?.ok && Array.isArray(reply.excludedSites)) {
        excludedSites = reply.excludedSites;
        showSync(reply);
        if (action === 'add') siteInput.value = '';
        showExclusionStatus('');
      } else {
        showExclusionStatus(!error && reply?.code === 'invalid-site'
          ? 'Enter a valid domain, like example.com.'
          : 'Excluded sites could not be saved. Try again.');
      }
      renderExclusions();
      siteInput.focus?.();
    });
  }

  // The empty message speaks for both sources: it may only claim
  // nothing was found once neither has anything to show. While the
  // probe is still running the page scan's result alone decides, so a
  // popup with media never flashes the message.
  function render() {
    listEl.innerHTML = '';
    for (const row of formatRows) {
      listEl.append(row);
    }
    for (const item of mediaItems) {
      listEl.append(renderMediaRow(item));
    }
    emptyEl.hidden =
      formatRows.length > 0 || mediaItems.length > 0 || !probeSettled;
    renderCaptureHint();
  }

  let mediaVersion = 0;
  let expiryTimer;
  function refreshMedia() {
    const version = ++mediaVersion;
    clearTimer(expiryTimer);
    chromeApi.runtime.sendMessage({type: 'media.list'}, (reply) => {
      const error = chromeApi.runtime.lastError;
      if (version !== mediaVersion) return;
      const current = now();
      mediaItems = error ? [] : (reply?.items || []).filter((item) =>
        item.source !== 'network' || item.expiresAt == null || item.expiresAt > current);
      const currentKeys = new Set(mediaItems.map(rowKey));
      for (const key of buttons.keys()) if (!currentKeys.has(key)) buttons.delete(key);
      for (const id of qualities.keys()) if (!currentKeys.has(`stream:${id}`)) qualities.delete(id);
      const next = Math.min(...mediaItems.filter((item) => item.source === 'network')
        .map(({expiresAt}) => expiresAt ?? Infinity));
      if (Number.isFinite(next)) expiryTimer = setTimer(refreshMedia, next - current);
      render();
    });
  }
  chromeApi.runtime.onMessage?.addListener((message) => {
    if (message?.type === 'media.changed') refreshMedia();
    if (message?.type === 'exclusions.changed' && Array.isArray(message.excludedSites)) {
      excludedSites = message.excludedSites;
      showSync(message);
      renderExclusions();
    }
  });

  chromeApi.runtime.sendMessage({type: 'intercept.get'}, (reply) => {
    const error = chromeApi.runtime.lastError;
    if (error || !reply || reply.ok === false) {
      toggleEl.checked = false;
      toggleEl.disabled = true;
      showExclusionStatus('Settings could not be loaded.');
    } else {
      toggleEl.checked = reply.enabled !== false;
      excludedSites = Array.isArray(reply.excludedSites) ? reply.excludedSites : [];
      showSync(reply);
      exclusionsReady = true;
    }
    renderExclusions();
  });
  toggleEl.addEventListener('change', () => {
    chromeApi.runtime.sendMessage({
      type: 'intercept.set',
      enabled: toggleEl.checked,
    });
  });
  siteForm.addEventListener('submit', (event) => {
    event.preventDefault();
    const site = siteInput.value.trim();
    if (site) saveExclusion('add', site);
  });
  if (captureToggle) {
    let captureEnabled = false;
    chromeApi.runtime.sendMessage({type: 'playlist.capture.status'}, (reply) => {
      if (chromeApi.runtime.lastError || typeof reply?.enabled !== 'boolean') return;
      captureToggle.checked = captureEnabled = reply.enabled;
      captureToggle.disabled = false;
      renderCaptureHint();
    });
    captureToggle.addEventListener('change', () => {
      captureToggle.disabled = true;
      renderCaptureHint();
      chromeApi.runtime.sendMessage({type: 'playlist.capture.set', enabled: captureToggle.checked}, (reply) => {
        if (!chromeApi.runtime.lastError && typeof reply?.enabled === 'boolean') {
          captureJustEnabled = !captureEnabled && reply.enabled;
          captureEnabled = reply.enabled;
        }
        captureToggle.checked = captureEnabled;
        captureToggle.disabled = false;
        refreshMedia();
        renderCaptureHint();
      });
    });
  }
  refreshMedia();

  // yt-dlp probe: resolve the active tab first — its URL is the video
  // URL the ytdlp.download message needs, and the page the video came
  // from (the referrer) — then ask the background to probe it. A tab
  // that is not http(s) (chrome://, about:, file:, ...) is never
  // probed and shows no error: there is no probe result to show.
  let tabUrl = null;
  const onProbeDownload = (choice, button) => {
    chromeApi.runtime.sendMessage(
      {
        type: 'ytdlp.download',
        url: tabUrl,
        formatId: choice.format.formatId,
        fileName: choice.fileName,
        referrer: tabUrl,
      },
      (reply) => {
        probeHelpers.markDownloadButton(button, reply);
      },
    );
  };
  function isHttpUrl(url) {
    return typeof url === 'string' && /^https?:\/\//i.test(url);
  }

  const applyProbeState = (state) => {
    probeSettled = state.state !== 'loading';
    formatRows = probeHelpers.probeView(doc, state, onProbeDownload);
    render();
  };

  const sendProbe = () => {
    chromeApi.runtime.sendMessage({type: 'ytdlp.probe'}, (reply) => {
      applyProbeState(probeHelpers.probeState(reply));
    });
  };

  const startProbe = () => {
    applyProbeState({state: 'loading'});
    sendProbe();
  };
  if (chromeApi.tabs && chromeApi.tabs.query) {
    chromeApi.tabs.query({active: true, currentWindow: true}, (tabs) => {
      tabUrl = tabs && tabs[0] && tabs[0].url ? tabs[0].url : null;
      if (isHttpUrl(tabUrl)) {
        startProbe();
      } else {
        // No probe will run, so the page scan is the only source: let
        // the empty message account for its result now.
        probeSettled = true;
        render();
      }
    });
  } else {
    startProbe();
  }
}

if (typeof chrome !== 'undefined' && typeof document !== 'undefined') {
  initPopup(document, chrome);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {initPopup};
}
