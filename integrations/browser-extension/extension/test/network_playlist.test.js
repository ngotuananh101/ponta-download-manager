const assert = require('node:assert/strict');
const {test} = require('node:test');
const {classifyPlaylistResponse: classify} = require('../network_playlist.js');

const origin = 'https://media.example';
function response(path, mime, overrides) {
  return {
    url: origin + path,
    method: 'GET',
    statusCode: 200,
    responseHeaders: mime == null ? [] : [{name: 'cOnTeNt-TyPe', value: mime}],
    ...overrides,
  };
}

test('recognizes extensionless playlists by MIME without rewriting their query', () => {
  assert.deepEqual(classify(response('/stream?id=7&sig=a%2fb#player',
    'Application/Vnd.Apple.MpegURL; charset=UTF-8')), {
    url: origin + '/stream?id=7&sig=a%2fb', streamKind: 'hls',
  });
  assert.equal(classify(response('/manifest', 'application/dash+xml',
    {statusCode: 206})).streamKind, 'dash');
});

test('uses pathname only for absent or generic MIME', () => {
  assert.equal(classify(response('/LIVE.M3U8?x=.mpd', 'application/octet-stream')).streamKind, 'hls');
  assert.equal(classify(response('/live.mpd')).streamKind, 'dash');
  assert.equal(classify(response('/live.m3u8', 'application/dash+xml')).streamKind, 'dash');
  assert.equal(classify(response('/live.m3u8', 'text/html')), null);
  assert.equal(classify(response('/api?next=live.m3u8', 'text/plain')), null);
});

test('ignores segments, keys, POST requests, redirects, and HTTP failures', () => {
  for (const input of [
    response('/segment.ts', 'video/mp2t'),
    response('/chunk.m4s', 'video/mp4'),
    response('/key', 'application/octet-stream'),
    response('/live.m3u8', undefined, {method: 'POST'}),
    response('/live.m3u8', undefined, {statusCode: 302}),
    response('/live.m3u8', undefined, {statusCode: 403}),
  ]) assert.equal(classify(input), null);
});

test('rejects userinfo, non-web schemes, and oversized URLs', () => {
  const url = origin + '/x?' + 'a'.repeat(4096 - origin.length - 3);
  const input = response('/x', 'application/vnd.apple.mpegurl');
  assert.equal(classify({...input, url}).url, url);
  for (const invalid of [url + 'a', 'https://user:pass@media.example/live.m3u8',
    'blob:https://media.example/manifest', 'https://@media.example/live.m3u8']) {
    assert.equal(classify({...input, url: invalid}), null);
  }
});
