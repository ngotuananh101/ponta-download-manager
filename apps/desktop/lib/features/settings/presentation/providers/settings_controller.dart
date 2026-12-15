import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/app_settings.dart';
import '../../domain/use_cases/save_settings.dart';
import '../../providers/settings_dependencies.dart';
import '../../providers/settings_runtime_dependencies.dart';

final appSettingsProvider = NotifierProvider<SettingsController, AppSettings>(
  SettingsController.new,
);

/// Persistence is committed before observers (engine, directory, UI) update.
class SettingsController extends Notifier<AppSettings> {
  @override
  AppSettings build() => ref.read(settingsRepositoryProvider).loadSettings();

  Map<String, Object?> syncExclusions(Map<String, bool> edits) {
    final saved = ref.read(settingsRepositoryProvider).syncExclusions(edits);
    if (edits.isNotEmpty && !state.hasSameExclusions(saved.excludedSites)) {
      state = saved;
    }
    return {'excludedSites': saved.excludedSites};
  }

  Future<void> save(
    AppSettings settings, {
    List<String>? recentDirectories,
    Map<String, bool>? exclusionEdits,
    bool keepLatestConflict = false,
  }) async {
    final result = await ref.read(saveSettingsProvider)(
      settings,
      recentDirectories: recentDirectories,
      exclusionEdits: exclusionEdits,
      keepLatestConflict: keepLatestConflict,
    );
    result.match(
      (failure) {
        if (failure is SettingsSaveFailure) {
          Error.throwWithStackTrace(failure.cause, failure.stackTrace);
        }
        throw StateError(failure.message);
      },
      (_) {
        // The draft may have been rebased, or IPC may have committed another
        // edit between the synchronous write and this continuation.
        if (ref.mounted) {
          state = ref.read(settingsRepositoryProvider).loadSettings();
        }
      },
    );
  }

  Future<bool> importJson(String text) async {
    final imported = ref.read(decodeSettingsImportProvider)(text);
    if (imported == null) return false;
    await save(
      imported.settings,
      recentDirectories: imported.recentDirectories,
    );
    return true;
  }
}
