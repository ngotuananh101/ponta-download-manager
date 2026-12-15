import 'dart:convert';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/features/settings/data/settings_json_codec.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';

void main() {
  test('settings repository merges legacy preferences without exporting unknown keys', () {
    final temp = Directory.systemTemp.createTempSync('pdm-settings-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File('${temp.path}/settings.json')
      ..writeAsStringSync(
        jsonEncode({
          'fileConflictPolicy': 'rename',
          'maxConcurrentDownloads': 6,
          'maxConnectionsPerDownload': 12,
          'recentSaveDirectories': ['/old'],
          'futurePreference': {'enabled': true},
        }),
      );
    final container = ProviderContainer(
      overrides: [settingsFilePathProvider.overrideWithValue(file.path)],
    );
    addTearDown(container.dispose);
    final repository = container.read(settingsRepositoryProvider);

    expect(container.read(settingsDirectoryProvider), temp.path);
    expect(
      repository.loadSettings().fileConflictPolicy,
      FileConflictPolicy.rename,
    );
    expect(repository.loadSettings().maxConcurrentDownloads, 6);
    expect(repository.loadSettings().maxConnectionsPerDownload, 12);
    expect(repository.loadRecentDirectories(), ['/old']);

    repository.saveConflictPolicy(null);
    repository.saveRecentDirectories(['/new']);
    expect(repository.loadSettings().fileConflictPolicy, isNull);
    expect(repository.loadSettings().maxConnectionsPerDownload, 12);
    repository.saveSettings(const AppSettings(maxConcurrentDownloads: 7));
    final persisted =
        jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    expect(persisted['futurePreference'], {'enabled': true});
    expect(persisted['recentSaveDirectories'], ['/new']);
    expect(persisted['maxConcurrentDownloads'], 7);
    expect(persisted['maxConnectionsPerDownload'], 8);

    final exported = repository.exportJson();
    expect(jsonDecode(exported), isNot(contains('futurePreference')));
    final imported = SettingsJsonCodec.decodeImport(exported)!;
    expect(imported.settings.maxConcurrentDownloads, 7);
    expect(imported.settings.systemLoggingEnabled, isFalse);
    expect(imported.recentDirectories, ['/new']);

    file.writeAsStringSync('{');
    expect(repository.loadSettings().maxConcurrentDownloads, 3);
    expect(repository.loadRecentDirectories(), isEmpty);
  });
}
