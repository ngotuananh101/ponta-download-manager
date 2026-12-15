import 'dart:convert';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/features/settings/data/json_settings_repository.dart';
import 'package:pdm/features/settings/data/settings_json_codec.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';

import 'settings_test_utils.dart';

void main() {
  late Directory temp;
  late File file;
  late JsonSettingsRepository store;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('pdm-settings-');
    file = File('${temp.path}/settings.json');
    store = JsonSettingsRepository(filePath: file.path);
  });
  tearDown(() => temp.deleteSync(recursive: true));

  test('missing and corrupt settings resolve to safe defaults', () {
    for (final text in [null, 'broken', '[]', '{"maxConcurrentDownloads":0}']) {
      if (text != null) file.writeAsStringSync(text);
      final settings = store.loadSettings();
      expect(settings.downloadDirectory, isNull);
      expect(settings.maxConcurrentDownloads, 3);
      expect(settings.maxConnectionsPerDownload, 8);
      expect(settings.launchAtStartup, isFalse);
      expect(settings.windowAction, WindowAction.tray);
      expect(settings.startupState, StartupState.normal);
      expect(settings.deleteAction, DeleteAction.ask);
    }
  });

  test('legacy writes preserve new settings and unknown keys', () {
    file.writeAsStringSync(
      jsonEncode({
        'downloadDirectory': temp.path,
        'maxConcurrentDownloads': 5,
        'futureKey': 'keep',
      }),
    );
    store.saveConflictPolicy(FileConflictPolicy.rename);
    store.saveRecentDirectories(['/one', '/two']);
    expect(store.loadSettings().maxConcurrentDownloads, 5);
    expect(store.loadSettings().downloadDirectory, temp.path);
    expect(jsonDecode(file.readAsStringSync())['futureKey'], 'keep');
  });

  test('all preferences export and import together with recent folders', () {
    final settings = AppSettings(
      downloadDirectory: temp.path,
      maxConcurrentDownloads: 6,
      maxConnectionsPerDownload: 12,
      fileConflictPolicy: FileConflictPolicy.overwrite,
      launchAtStartup: true,
      windowAction: WindowAction.quit,
      startupState: StartupState.tray,
      deleteAction: DeleteAction.deleteFile,
    );
    store.saveRecentDirectories(['/recent']);
    store.saveSettings(settings);
    final exported = store.exportJson();
    file.deleteSync();
    expect(importSettings(store, exported), isTrue);
    expect(
      SettingsJsonCodec.encode(store.loadSettings()),
      SettingsJsonCodec.encode(settings),
    );
    expect(store.loadRecentDirectories(), ['/recent']);
    expect(importSettings(store, '[]'), isFalse);
    expect(
      SettingsJsonCodec.encode(store.loadSettings()),
      SettingsJsonCodec.encode(settings),
    );
  });

  test('invalid imported values are normalized without throwing', () {
    expect(
      importSettings(
        store,
        jsonEncode({
          'downloadDirectory': 'relative',
          'maxConcurrentDownloads': 33,
          'maxConnectionsPerDownload': 1.5,
          'launchAtStartup': 'true',
          'windowAction': 'unknown',
          'startupState': 'unknown',
          'deleteAction': 'unknown',
          'recentSaveDirectories': ['/good', 7],
        }),
      ),
      isTrue,
    );
    expect(store.loadSettings().maxConcurrentDownloads, 3);
    expect(store.loadSettings().maxConnectionsPerDownload, 8);
    expect(store.loadSettings().downloadDirectory, isNull);
    expect(store.loadSettings().launchAtStartup, isFalse);
    expect(store.loadSettings().deleteAction, DeleteAction.ask);
    expect(store.loadRecentDirectories(), ['/good']);
  });

  test('system logging is opt-in and survives persistence and export', () {
    expect(
      SettingsJsonCodec.encode(store.loadSettings())['systemLoggingEnabled'],
      isFalse,
    );
    expect(importSettings(store, '{"systemLoggingEnabled":true}'), isTrue);
    expect(
      SettingsJsonCodec.encode(store.loadSettings())['systemLoggingEnabled'],
      isTrue,
    );
    final exported = store.exportJson();
    file.deleteSync();
    expect(importSettings(store, exported), isTrue);
    expect(
      SettingsJsonCodec.encode(store.loadSettings())['systemLoggingEnabled'],
      isTrue,
    );
    importSettings(store, '{"systemLoggingEnabled":"true"}');
    expect(
      SettingsJsonCodec.encode(store.loadSettings())['systemLoggingEnabled'],
      isFalse,
    );
  });

  test('invalid saves are rejected before modifying the file', () {
    store.saveSettings(const AppSettings());
    final before = file.readAsStringSync();
    for (final settings in [
      const AppSettings(maxConcurrentDownloads: 0),
      const AppSettings(maxConnectionsPerDownload: 33),
      const AppSettings(downloadDirectory: 'relative'),
    ]) {
      expect(() => store.saveSettings(settings), throwsArgumentError);
      expect(file.readAsStringSync(), before);
    }
  });
}
