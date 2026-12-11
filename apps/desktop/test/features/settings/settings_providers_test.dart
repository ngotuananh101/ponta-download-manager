import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';
import 'package:pdm/features/settings/providers/system_log_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/core/services/autostart_service.dart';
import 'package:pdm/features/settings/data/json_settings_repository.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';

void main() {
  test('saved logging preference applies live and reloads on startup', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-log-prefs-');
    final settingsPath = '${temp.path}/settings.json';
    final container = ProviderContainer(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    final service = container.read(systemLogServiceProvider);
    try {
      await container.read(appSettingsProvider.notifier).importJson('{"systemLoggingEnabled":true}');
      expect(service.enabled, isTrue);
      Logger('SettingsTest').fine('live diagnostics');
      await service.flush();
      expect(File(service.filePath).readAsStringSync(), contains('live diagnostics'));
      await container.read(appSettingsProvider.notifier).importJson('{"systemLoggingEnabled":false}');
      expect(service.enabled, isFalse);
    } finally {
      await service.dispose();
      container.dispose();
      temp.deleteSync(recursive: true);
    }
  });

  test('persisted logging starts before the settings notifier or engine is read', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-log-startup-');
    final settingsPath = '${temp.path}/settings.json';
    final store = JsonSettingsRepository(filePath: settingsPath);
    store.saveSettings(const AppSettings(systemLoggingEnabled: true));
    final container = ProviderContainer(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    final service = container.read(systemLogServiceProvider);
    try {
      expect(service.enabled, isTrue);
      Logger('StartupTest').fine('early startup record');
      await service.flush();
      expect(File(service.filePath).readAsStringSync(), contains('early startup record'));
    } finally {
      await service.dispose();
      container.dispose();
      temp.deleteSync(recursive: true);
    }
  });

  test('failed persistence restores the previous disabled logging state', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-log-rollback-');
    final blocked = '${temp.path}/settings.json';
    Directory(blocked).createSync();
    final container = ProviderContainer(overrides: [
      settingsFilePathProvider.overrideWithValue(blocked),
    ]);
    final service = container.read(systemLogServiceProvider);
    try {
      await expectLater(container.read(appSettingsProvider.notifier).importJson(
          '{"systemLoggingEnabled":true}'), throwsA(isA<FileSystemException>()));
      expect(service.enabled, isFalse);
      expect(container.read(appSettingsProvider).systemLoggingEnabled, isFalse);
    } finally {
      await service.dispose();
      container.dispose();
      temp.deleteSync(recursive: true);
    }
  });

  test('a runtime write failure keeps the preference but reports inactive state',
      () async {
    final temp = Directory.systemTemp.createTempSync('pdm-log-runtime-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settingsPath = '${temp.path}/settings.json';
    final store = JsonSettingsRepository(filePath: settingsPath);
    final container = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    final service = container.read(systemLogServiceProvider);
    await container.read(appSettingsProvider.notifier)
        .importJson('{"systemLoggingEnabled":true}');
    expect(service.state.active, isTrue);
    // Put a directory where the log file goes: the next append fails.
    File(service.filePath).deleteSync();
    Directory(service.filePath).createSync();
    Logger('SettingsTest').info('cannot be written');
    await service.flush();
    expect(service.state.active, isFalse);
    expect(service.state.error, contains('Could not write system log'));
    // The user's preference is untouched; only the runtime state changed.
    expect(container.read(appSettingsProvider).systemLoggingEnabled, isTrue);
    expect(store.loadSettings().systemLoggingEnabled, isTrue);
    // The preference is separate from the runtime state, so the next launch
    // retries it. While the destination is still unwritable that retry fails
    // visibly instead of pretending logging is active.
    final blockedAgain = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    addTearDown(blockedAgain.dispose);
    final blockedService = blockedAgain.read(systemLogServiceProvider);
    expect(blockedService.state.active, isFalse);
    expect(blockedService.state.error, contains('Could not enable system logging'));
    await blockedService.dispose();
    // Once the destination works again, the stored preference applies.
    Directory(service.filePath).deleteSync();
    final fresh = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    addTearDown(fresh.dispose);
    final restarted = fresh.read(systemLogServiceProvider);
    expect(restarted.enabled, isTrue);
    await restarted.dispose();
  });

  test('re-enabling through a save clears a session write failure', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-log-retry-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settingsPath = '${temp.path}/settings.json';
    final container = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    final service = container.read(systemLogServiceProvider);
    await container.read(appSettingsProvider.notifier)
        .importJson('{"systemLoggingEnabled":true}');
    File(service.filePath).deleteSync();
    Directory(service.filePath).createSync();
    Logger('SettingsTest').info('cannot be written');
    await service.flush();
    expect(service.state.active, isFalse);
    // Repair the destination and save the same preference again.
    Directory(service.filePath).deleteSync();
    await container.read(appSettingsProvider.notifier)
        .save(const AppSettings(systemLoggingEnabled: true));
    expect(service.state.active, isTrue);
    expect(service.state.error, isNull);
    expect(container.read(appSettingsProvider).systemLoggingEnabled, isTrue);
  });

  test('saved and imported preferences publish only after persistence', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-prefs-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settingsPath = '${temp.path}/settings.json';
    final store = JsonSettingsRepository(filePath: settingsPath);
    final container = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
    ]);
    await container.read(appSettingsProvider.notifier).save(
      const AppSettings(maxConcurrentDownloads: 7));
    expect(container.read(appSettingsProvider).maxConcurrentDownloads, 7);
    expect(store.loadSettings().maxConcurrentDownloads, 7);
    expect(await container.read(appSettingsProvider.notifier).importJson('[]'), isFalse);
    expect(container.read(appSettingsProvider).maxConcurrentDownloads, 7);
    expect(await container.read(appSettingsProvider.notifier).importJson(
      '{"maxConcurrentDownloads":4,"recentSaveDirectories":["/recent"]}'), isTrue);
    expect(container.read(appSettingsProvider).maxConcurrentDownloads, 4);
    expect(store.loadRecentDirectories(), ['/recent']);
  });

  test('failed registration never persists or publishes enabled preference', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-prefs-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settingsPath = '${temp.path}/settings.json';
    final store = JsonSettingsRepository(filePath: settingsPath);
    final container = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(settingsPath),
      autostartServiceProvider.overrideWithValue(AutostartService(
        platform: 'windows', isRelease: true,
        runProcess: (_, args) async => ProcessResult(1, 5, '', 'denied'),
      )),
    ]);
    await expectLater(container.read(appSettingsProvider.notifier).save(
      const AppSettings(launchAtStartup: true)), throwsStateError);
    expect(container.read(appSettingsProvider).launchAtStartup, isFalse);
    expect(store.loadSettings().launchAtStartup, isFalse);
  });

  test('failed persistence rolls back actual isolated autostart registration', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-prefs-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final blocked = '${temp.path}/blocked';
    Directory(blocked).createSync();
    final container = ProviderContainer.test(overrides: [
      settingsFilePathProvider.overrideWithValue(blocked),
      autostartServiceProvider.overrideWithValue(AutostartService(
        platform: 'linux', isRelease: true, executable: '/opt/pdm',
        environment: {'XDG_CONFIG_HOME': temp.path},
      )),
    ]);
    await expectLater(container.read(appSettingsProvider.notifier).save(
      const AppSettings(launchAtStartup: true)), throwsA(isA<FileSystemException>()));
    expect(File('${temp.path}/autostart/com.ponta.pdm.desktop').existsSync(), isFalse);
    expect(container.read(appSettingsProvider).launchAtStartup, isFalse);
  });
}
