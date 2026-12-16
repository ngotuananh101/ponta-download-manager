const test = require('node:test');
const assert = require('node:assert/strict');
const {formatBytes, formatBadge, formatLabel, sanitizeFileName, fileNameForProbe, probeState} =
  require('../../ui/probeFormats.mjs');

const supportedProbe = {
  supported: true,
  title: 'My Video: Part 1/2',
  thumbnail: 'https://i.ytimg.com/vi/abc123/hqdefault.jpg',
  durationSeconds: 360,
  formats: [
    {
      formatId: '137',
      ext: 'mp4',
      resolution: '1920x1080',
      width: 1920,
      height: 1080,
      filesize: 104857600,
      filesizeApprox: null,
      vcodec: 'avc1',
      acodec: 'none',
      fps: 30,
      note: '1080p',
    },
    {
      formatId: '18',
      ext: 'mp4',
      resolution: '640x360',
      width: 640,
      height: 360,
      filesize: 12345678,
      filesizeApprox: null,
      vcodec: 'avc1',
      acodec: 'mp4a',
      fps: 30,
      note: '360p',
    },
    {
      formatId: '140',
      ext: 'm4a',
      resolution: null,
      width: null,
      height: null,
      filesize: 4194304,
      filesizeApprox: null,
      vcodec: 'none',
      acodec: 'mp4a',
      fps: null,
      note: 'medium',
    },
  ],
};

test('formatBytes formats byte counts', () => {
  assert.equal(formatBytes(0), '0 B');
  assert.equal(formatBytes(512), '512 B');
  assert.equal(formatBytes(2048), '2.0 KiB');
  assert.equal(formatBytes(12345678), '11.8 MiB');
  assert.equal(formatBytes(3 * 1024 * 1024 * 1024), '3.0 GiB');
  assert.equal(formatBytes(null), '');
});

test('formatLabel shows resolution, ext and size', () => {
  assert.equal(
    formatLabel(supportedProbe.formats[1]),
    '360p · mp4 · 11.8 MiB',
  );
  assert.equal(
    formatLabel(supportedProbe.formats[0]),
    '1080p · video only · mp4 · 100.0 MiB',
  );
  assert.equal(
    formatLabel(supportedProbe.formats[2]),
    'medium · audio only · m4a · 4.0 MiB',
  );
});

test('formatBadge maps a format to the badge it shares with page media', () => {
  assert.equal(formatBadge(supportedProbe.formats[0]), 'video');
  assert.equal(formatBadge(supportedProbe.formats[1]), 'video');
  assert.equal(formatBadge(supportedProbe.formats[2]), 'audio');
});

test('sanitizeFileName strips characters the host rejects', () => {
  assert.equal(sanitizeFileName('My Video: Part 1/2'), 'My Video Part 12');
  assert.equal(sanitizeFileName('a..b'), 'a.b');
  assert.equal(sanitizeFileName(''), 'video');
  assert.equal(sanitizeFileName('  spaced  out  '), 'spaced out');
});

test('fileNameForProbe sanitizes the title and appends the ext', () => {
  assert.equal(
    fileNameForProbe(supportedProbe, supportedProbe.formats[0]),
    'My Video Part 12.mp4',
  );
  assert.equal(
    fileNameForProbe({title: ''}, supportedProbe.formats[2]),
    'video.m4a',
  );
});

test('probeState maps replies to states', () => {
  assert.equal(probeState(undefined).state, 'error');
  assert.match(
    probeState({ok: false, code: 'internal'}).message,
    /Start the app/,
  );
  assert.equal(
    probeState({
      ok: false,
      code: 'yt-dlp-probe-failed',
      message: 'boom',
    }).message,
    'boom',
  );
  assert.equal(
    probeState({
      ok: true,
      probe: {supported: false, errorCode: 'yt-dlp-unsupported'},
    }).state,
    'not-supported',
  );
  assert.equal(
    probeState({
      ok: true,
      probe: {supported: false, errorCode: 'unavailable'},
    }).state,
    'unavailable',
  );
  assert.equal(probeState({ok: true, probe: supportedProbe}).state, 'formats');
  assert.equal(
    probeState({ok: true, probe: {supported: true, formats: []}}).state,
    'not-supported',
  );
});

const FORMAT_UNAVAILABLE =
  'ERROR: [youtube] LftM_19IToM: Requested format is not available. ' +
  'Use --list-formats for a list of available formats';

test('probeState explains the YouTube JS-runtime failure', () => {
  // The raw yt-dlp line tells the user nothing they can act on; the
  // popup should say what is wrong and that updating the app fixes it.
  const state = probeState({
    ok: false,
    code: 'yt-dlp-probe-failed',
    message: FORMAT_UNAVAILABLE,
  });
  assert.equal(state.state, 'error');
  assert.match(state.message, /YouTube/);
  assert.match(state.message, /update|restart/i);
  assert.doesNotMatch(state.message, /--list-formats/);
});

test('probeState explains the bot-check failure', () => {
  const state = probeState({
    ok: false,
    code: 'yt-dlp-probe-failed',
    message:
      'ERROR: [youtube] abc: Sign in to confirm you’re not a bot. ' +
      'Use --cookies-from-browser or --cookies for the authentication.',
  });
  assert.equal(state.state, 'error');
  assert.match(state.message, /YouTube/);
  assert.match(state.message, /sign in|log in/i);
  assert.doesNotMatch(state.message, /--cookies/);
});

test('probeState keeps the message for an unrelated failure', () => {
  // A failure the popup does not understand is still shown verbatim,
  // so the user (and a bug report) keeps the real error.
  assert.equal(
    probeState({
      ok: false,
      code: 'yt-dlp-probe-failed',
      message: 'ERROR: unable to download webpage',
    }).message,
    'ERROR: unable to download webpage',
  );
});
