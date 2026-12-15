import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/app/providers/engine_runtime_providers.dart';
import 'package:pdm/app/providers/feature_bindings.dart';
import 'package:pdm/features/downloads/presentation/providers/download_workflows.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';
import 'package:pdm_engine/pdm_engine.dart';

void main() {
  test('Settings and Downloads do not import each other', () {
    for (final (source, other) in [
      ('downloads', 'settings'),
      ('settings', 'downloads'),
    ]) {
      final files = Directory('lib/features/$source')
          .listSync(recursive: true)
          .whereType<File>();
      final import = RegExp('(?:import|export)\\s+[\'"][^\'"]*/$other/');
      for (final file in files.where((file) => file.path.endsWith('.dart'))) {
        expect(
          import.hasMatch(file.readAsStringSync()),
          isFalse,
          reason: file.path,
        );
      }
    }
  });

  test('settings change reconfigures the same engine and IPC, then runtime closes once', () async {
    final dir = Directory.systemTemp.createTempSync('pdm-composition-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final socketPath = '${dir.path}/ipc';
    var engines = 0;
    final container = ProviderContainer(
      overrides: [
        ...featureBindings(),
        settingsFilePathProvider.overrideWithValue('${dir.path}/settings.json'),
        engineIpcSocketPathProvider.overrideWithValue(socketPath),
        engineFactoryProvider.overrideWithValue((config) {
          engines++;
          return PdmEngine.open(
            config: config,
            databasePath: '${dir.path}/engine.db',
          );
        }),
      ],
    );
    try {
      final datasource = container.read(downloadDatasourceProvider);
      final host = await container.read(engineIpcHostProvider.future);
      expect(File('$socketPath.token').existsSync(), isTrue);
      final stop = container.read(stopEngineRuntimeProvider);
      await container
          .read(appSettingsProvider.notifier)
          .save(
            AppSettings(maxConcurrentDownloads: 5, downloadDirectory: dir.path),
          );
      expect(container.read(downloadDatasourceProvider), same(datasource));
      expect(await container.read(engineIpcHostProvider.future), same(host));
      expect(datasource.engine.config.maxConcurrentDownloads, 5);
      expect(engines, 1);
      final shutdown = stop();
      expect(stop(), same(shutdown));
      await shutdown;
      expect(File('$socketPath.token').existsSync(), isFalse);
      expect(host.close(), same(host.close()));
      expect(datasource.dispose(), same(datasource.dispose()));
    } finally {
      container.dispose();
    }
  });

  test(
    'reading download preferences needs neither Settings state nor engine',
    () {
      final dir = Directory.systemTemp.createTempSync('pdm-download-prefs-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final container = ProviderContainer.test(
        overrides: [
          ...featureBindings(),
          settingsFilePathProvider.overrideWithValue(
            '${dir.path}/settings.json',
          ),
          appSettingsProvider.overrideWith(
            () => throw StateError('must not build settings'),
          ),
          engineFactoryProvider.overrideWithValue(
            (_) => throw StateError('must not open engine'),
          ),
        ],
      );
      expect(
        container.read(downloadPreferencesProvider).loadRecentDirectories(),
        isEmpty,
      );
    },
  );
}
