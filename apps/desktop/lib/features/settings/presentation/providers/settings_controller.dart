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

  Future<void> save(AppSettings settings, {List<String>? recentDirectories}) async {
    final result = await ref.read(saveSettingsProvider)(settings, recentDirectories: recentDirectories);
    result.match((failure) {
      if (failure is SettingsSaveFailure) {
        Error.throwWithStackTrace(failure.cause, failure.stackTrace);
      }
      throw StateError(failure.message);
    }, (_) {
      if (ref.mounted) state = settings;
    });
  }

  Future<bool> importJson(String text) async {
    final imported = ref.read(decodeSettingsImportProvider)(text);
    if (imported == null) return false;
    await save(imported.settings, recentDirectories: imported.recentDirectories);
    return true;
  }
}
