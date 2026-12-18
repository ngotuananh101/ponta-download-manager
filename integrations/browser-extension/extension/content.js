// PDM media capture (content script). Scans the page for video and
// audio URLs — <video>/<audio> src and <source> children, plus links
// to media files — and reports them to the background script, which
// the popup lists per tab. Images are deliberately not captured.
// Streaming playlists (m3u8 for HLS, mpd for DASH) are caught as
// video too: downloading one saves the playlist file itself.
// Only http(s) URLs are reported: blob: and data: URLs cannot be
// downloaded by PDM.

const VIDEO_EXTS = new Set([
  'mp4', 'webm', 'mkv', 'mov', 'avi', 'm4v', 'mpg', 'mpeg', '3gp',
  'm3u8', 'mpd',
]);
const AUDIO_EXTS = new Set([
  'mp3', 'flac', 'wav', 'ogg', 'm4a', 'aac', 'wma', 'opus',
]);

function mediaType(url) {
  let path;
  try {
    path = new URL(url).pathname;
  } catch {
    return null;
  }
  const ext = path.split('.').pop().toLowerCase();
  if (VIDEO_EXTS.has(ext)) {
    return 'video';
  }
  if (AUDIO_EXTS.has(ext)) {
    return 'audio';
  }
  return null;
}

function isMediaUrl(url) {
  return mediaType(url) !== null;
}

function fileNameFromMediaUrl(url) {
  try {
    const parsed = new URL(url);
    const last = parsed.pathname.split('/').at(-1);
    if (!last) {
      return 'media';
    }
    try {
      return decodeURIComponent(last);
    } catch {
      return last;
    }
  } catch {
    return 'media';
  }
}

function resolveMediaUrl(raw, baseURI) {
  if (!raw) return undefined;
  try {
    const url = new URL(raw, baseURI || 'http://localhost/');
    if (url.protocol === 'http:' || url.protocol === 'https:') return url.href;
  } catch { /* Ignore malformed URLs. */ }
  return undefined;
}

// Scans a document-like object ({querySelectorAll, baseURI}) and
// returns deduped {url, fileName, type} items. Kept pure so node
// tests can drive it with a fake DOM.
function collectMedia(doc) {
  const seen = new Map();
  const items = [];
  const add = (raw, type, {videoTitle, ...dimensions} = {}) => {
    const url = resolveMediaUrl(raw, doc.baseURI);
    if (!url) return;
    const previous = seen.get(url);
    if (previous) {
      if (dimensions.width || (!previous.height && dimensions.height)) {
        Object.assign(previous, {type}, dimensions);
      }
      if (videoTitle && !previous.videoTitle) previous.videoTitle = videoTitle;
      return;
    }
    const resolvedType = type || mediaType(url);
    if (!resolvedType) {
      return;
    }
    const item = {
      url,
      fileName: fileNameFromMediaUrl(url),
      type: resolvedType,
      referrer: doc.baseURI,
      ...dimensions,
      ...(videoTitle && {videoTitle}),
    };
    seen.set(url, item);
    items.push(item);
  };
  for (const media of doc.querySelectorAll('video, audio')) {
    const tagType =
      media.tagName.toLowerCase() === 'video' ? 'video' : 'audio';
    add(media.getAttribute('src'), tagType);
    for (const source of media.querySelectorAll('source')) {
      const explicit = /^(\d{1,5})p$/i.exec(source.getAttribute('label')?.trim()) ||
        /^(\d{1,5})$/.exec(source.getAttribute('size')?.trim());
      const height = Number(explicit?.[1]);
      add(source.getAttribute('src'), tagType,
        tagType === 'video' && height > 0 && height <= 16384 ? {height} : {});
    }
    if (tagType === 'video') {
      // currentSrc identifies the selected resource, not the layout box or a sibling.
      const {videoWidth: width, videoHeight: height} = media;
      const active = media.currentSrc || media.getAttribute('src');
      add(active, tagType, {
        ...(width > 0 && height > 0 && {width, height}),
        videoTitle: media.getAttribute('title')?.trim().slice(0, 512),
      });
    }
  }
  for (const link of doc.querySelectorAll('a[href]')) {
    add(link.getAttribute('href'));
  }
  return items;
}

function collectTorrentMagnets(doc) {
  const magnets = new Set();
  const encoder = new TextEncoder();
  for (const link of doc.querySelectorAll('a[href]')) {
    const href = link.getAttribute('href');
    if (!href || href.length > 16384 || !/^magnet:\?/i.test(href) ||
        encoder.encode(href).length > 16384) continue;
    magnets.add(href);
    if (magnets.size === 64) break;
  }
  return [...magnets];
}

let lastScan;
function scanAndSend() {
  // After the extension is reloaded, the content script in an
  // already-open page is orphaned: chrome.runtime still exists but
  // chrome.runtime.id is undefined, and sendMessage throws
  // 'Extension context invalidated.' Bail out silently — a page
  // refresh re-injects a fresh script. The try/catch covers the race
  // where invalidation lands between the check and the call.
  if (typeof chrome === 'undefined' || !chrome.runtime?.id) {
    return;
  }
  try {
    const items = collectMedia(document);
    const signature = JSON.stringify(items);
    if (signature === lastScan) return;
    chrome.runtime.sendMessage({type: 'media.found', items});
    lastScan = signature;
  } catch {
    // Orphaned content script; nothing to report to.
  }
}

// In the real extension, scan once at load and re-scan (debounced)
// when the DOM changes, so dynamically added media is picked up.
if (typeof chrome !== 'undefined' && chrome.runtime?.id) {
  let torrentGeneration;
  let torrentSignature;
  const readMagnets = () => collectTorrentMagnets(document);
  chrome.runtime.onMessage?.addListener((message, sender, reply) => {
    if (sender.id !== chrome.runtime.id) return;
    if (message?.type === 'torrent.scan' && typeof message.generation === 'string' &&
        /^[\da-f]{32}$/.test(message.generation)) {
      const magnets = readMagnets();
      torrentGeneration = message.generation;
      torrentSignature = JSON.stringify(magnets);
      reply({type: 'torrent.discovered', generation: torrentGeneration, magnets});
      return;
    }
    if (message?.type !== 'media.rescan' || message.url !== document.location.href) return;
    // The background cleared its list even if this document and its media stayed the same.
    lastScan = undefined;
    scanAndSend();
  });
  scanAndSend();
  let scanTimer = null;
  const scheduleScan = () => {
    if (scanTimer) {
      return;
    }
    scanTimer = setTimeout(() => {
      scanTimer = null;
      scanAndSend();
      if (!torrentGeneration || !chrome.runtime?.id) return;
      const signature = JSON.stringify(readMagnets());
      if (signature === torrentSignature) return;
      torrentSignature = signature;
      try {
        chrome.runtime.sendMessage({type: 'torrent.changed', generation: torrentGeneration},
          () => { void chrome.runtime.lastError; });
      } catch { /* Extension context was invalidated. */ }
    }, 500);
  };
  for (const event of ['loadedmetadata', 'resize', 'emptied', 'loadstart']) {
    document.addEventListener(event, ({target}) => {
      if (target.tagName === 'VIDEO') scheduleScan();
    }, true);
  }
  if (typeof MutationObserver !== 'undefined' && document.body) {
    new MutationObserver(scheduleScan).observe(document.body, {
      childList: true,
      subtree: true,
      attributeFilter: ['src', 'href', 'label', 'size', 'title'],
    });
  }
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
  collectMedia,
  collectTorrentMagnets,
  isMediaUrl,
  mediaType,
  fileNameFromMediaUrl,
  scanAndSend,
};
}
