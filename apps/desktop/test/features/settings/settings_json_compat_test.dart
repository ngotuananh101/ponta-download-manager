import 'dart:convert';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/features/settings/data/json_settings_repository.dart';

import 'settings_test_utils.dart';

void main() {
  group('JsonSettingsRepository export/import', () {
    late Directory tempDir;
    late String settingsPath;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync();
      settingsPath = '${tempDir.path}/settings.json';
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('exportJson round-trips the policy and recent directories', () {
      File(settingsPath).writeAsStringSync(
        jsonEncode({
          'fileConflictPolicy': 'rename',
          'recentSaveDirectories': ['/tmp/a', '/tmp/b'],
        }),
      );
      final settings = JsonSettingsRepository(filePath: settingsPath);
      final decoded = jsonDecode(settings.exportJson()) as Map<String, Object?>;
      expect(decoded['fileConflictPolicy'], 'rename');
      expect(decoded['recentSaveDirectories'], ['/tmp/a', '/tmp/b']);
    });

    test('excluded sites import and export only unique valid hostnames', () {
      final settings = JsonSettingsRepository(filePath: settingsPath);
      expect(
        importSettings(
          settings,
          jsonEncode({
            'excludedSites': [
              'https://EXAMPLE.com/files',
              'example.com',
              null,
              'bad host',
              4,
              'cdn.example.org',
            ],
          }),
        ),
        isTrue,
      );
      const expected = ['example.com', 'cdn.example.org'];
      expect(
        jsonDecode(File(settingsPath).readAsStringSync())['excludedSites'],
        expected,
      );
      expect(jsonDecode(settings.exportJson())['excludedSites'], expected);
      File(settingsPath).writeAsStringSync('{"excludedSites":42}');
      expect(jsonDecode(settings.exportJson())['excludedSites'], isEmpty);
    });

    test('exportJson with no settings file exports empty values', () {
      final settings = JsonSettingsRepository(filePath: settingsPath);
      final decoded = jsonDecode(settings.exportJson()) as Map<String, Object?>;
      expect(decoded['fileConflictPolicy'], isNull);
      expect(decoded['recentSaveDirectories'], isEmpty);
    });

    test('importJson persists the policy and recent directories', () {
      final settings = JsonSettingsRepository(filePath: settingsPath);
      expect(
        importSettings(
          settings,
          jsonEncode({
            'fileConflictPolicy': 'overwrite',
            'recentSaveDirectories': ['/tmp/x'],
          }),
        ),
        isTrue,
      );
      expect(
        settings.loadSettings().fileConflictPolicy,
        FileConflictPolicy.overwrite,
      );
      expect(settings.loadRecentDirectories(), ['/tmp/x']);
    });

    test('importJson drops an unknown policy value but keeps the rest', () {
      final settings = JsonSettingsRepository(filePath: settingsPath);
      expect(
        importSettings(
          settings,
          jsonEncode({
            'fileConflictPolicy': 'bogus',
            'recentSaveDirectories': ['/tmp/x'],
          }),
        ),
        isTrue,
      );
      expect(settings.loadSettings().fileConflictPolicy, isNull);
      expect(settings.loadRecentDirectories(), ['/tmp/x']);
    });

    test('importJson rejects text that is not a JSON object', () {
      final settings = JsonSettingsRepository(filePath: settingsPath);
      expect(importSettings(settings, 'not json at all'), isFalse);
      expect(importSettings(settings, '[1, 2]'), isFalse);
      expect(File(settingsPath).existsSync(), isFalse);
    });
  });
}
