import {expect, test} from 'vitest';
import {formatLabel, sanitizeFileName} from '../probeFormats.mjs';

test('sanitizeFileName strips repeated edge dots and keeps inner dots', () => {
  expect(sanitizeFileName('...')).toBe('video');
  expect(sanitizeFileName('name...')).toBe('name');
  expect(sanitizeFileName('..name..mp4...')).toBe('name.mp4');
  expect(sanitizeFileName('a.b')).toBe('a.b');
});

test('formatLabel does not repeat a marker already shown as the note', () => {
  expect(formatLabel({note: 'audio only', ext: 'm4a', vcodec: 'none', acodec: 'aac'}))
    .toBe('audio only · m4a');
});
