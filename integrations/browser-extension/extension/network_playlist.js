// Inspect response metadata only. The original query can be signed, so
// use the parsed URL for validation, not for reconstructing the URL.
function classifyPlaylistResponse({url, method, statusCode, responseHeaders}) {
  if (method !== 'GET' || (statusCode !== 200 && statusCode !== 206) ||
      typeof url !== 'string' || url.length > 4096 ||
      !/^https?:\/\/[^/\\?#@]+(?:[/?#]|$)/i.test(url)) return null;
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    return null;
  }
  if (!parsed.hostname || parsed.username || parsed.password) return null;

  const value = responseHeaders?.find(({name}) =>
    name.toLowerCase() === 'content-type')?.value;
  const mime = (value || '').split(';', 1)[0].trim().toLowerCase();
  let streamKind;
  switch (mime) {
    case 'application/vnd.apple.mpegurl':
    case 'application/x-mpegurl':
    case 'audio/mpegurl':
    case 'audio/x-mpegurl':
      streamKind = 'hls';
      break;
    case 'application/dash+xml':
      streamKind = 'dash';
      break;
    case '':
    case 'application/octet-stream':
    case 'binary/octet-stream':
    case 'text/plain': {
      const path = parsed.pathname.toLowerCase();
      if (path.endsWith('.m3u8')) streamKind = 'hls';
      if (path.endsWith('.mpd')) streamKind = 'dash';
      break;
    }
  }
  return streamKind ? {url: url.split('#', 1)[0], streamKind} : null;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {classifyPlaylistResponse};
}
