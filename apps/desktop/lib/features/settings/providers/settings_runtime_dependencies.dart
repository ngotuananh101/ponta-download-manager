import 'package:download_ipc/download_ipc.dart' show normalizeExcludedSite;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdm/core/services/autostart_service.dart';
import 'package:pdm/features/settings/providers/system_log_providers.dart';
import 'package:pdm/core/services/system_log_state.dart';

import '../data/settings_json_codec.dart';
import '../domain/app_settings.dart';
import '../domain/use_cases/save_settings.dart';
import 'settings_dependencies.dart';

typedef DecodeSettingsImport =
    ({AppSettings settings, List<String> recentDirectories})? Function(
      String text,
    );

final normalizeExcludedSiteProvider = Provider<String? Function(String)>(
  (ref) => normalizeExcludedSite,
);

final decodeSettingsImportProvider = Provider<DecodeSettingsImport>(
  (ref) => SettingsJsonCodec.decodeImport,
);

final saveSettingsProvider = Provider<SaveSettings>(
  (ref) => SaveSettings(
    repository: ref.watch(settingsRepositoryProvider),
    setAutostart: (value) =>
        ref.read(autostartServiceProvider).setEnabled(value),
    isLoggingEnabled: () => ref.read(systemLogServiceProvider).enabled,
    setLoggingEnabled: (value) =>
        ref.read(systemLogServiceProvider).setEnabled(value),
  ),
);

final autostartAvailableProvider = Provider<bool>(
  (ref) => ref.watch(autostartServiceProvider).canEnable,
);

final settingsLogStatusProvider =
    Provider<({Listenable changes, SystemLogState Function() read})>((ref) {
      final service = ref.watch(systemLogServiceProvider);
      return (changes: service.status, read: () => service.state);
    });

final settingsLogPathProvider = Provider<String>(
  (ref) => ref.watch(systemLogServiceProvider).filePath,
);
