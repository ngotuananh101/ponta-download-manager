import 'package:download_api/download_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:pdm/core/providers/window_action_providers.dart';
import 'package:pdm/features/downloads/data/datasources/engine_download_datasource.dart';
import 'package:pdm/features/downloads/data/repositories/download_repository_impl.dart';
import 'package:pdm/features/downloads/presentation/providers/download_state.dart';
import 'package:pdm/features/downloads/providers/download_providers.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/domain/external_tools_maintenance.dart';
import 'package:pdm/features/settings/presentation/providers/external_tools_controller.dart';
import 'package:pdm/features/settings/presentation/settings_screen.dart';
import 'package:pdm/features/settings/providers/external_tools_dependencies.dart';
import 'package:pdm/features/downloads/domain/repositories/download_preferences.dart';
import 'package:pdm/features/downloads/domain/repositories/download_repository.dart';
import 'package:pdm/features/downloads/presentation/providers/download_workflows.dart';
import 'package:pdm/features/settings/domain/settings_repository.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';

import '../window_service.dart';
import 'engine_runtime_providers.dart';

List<Override> featureBindings({
  DownloadRepository? downloadRepository,
  Future<void> Function()? quitApp,
}) => [
  if (downloadRepository != null)
    downloadRepositoryProvider.overrideWithValue(downloadRepository)
  else
    downloadRepositoryProvider.overrideWith(
      (ref) => DownloadRepositoryImpl(ref.watch(downloadDatasourceProvider)),
    ),
  if (downloadRepository == null)
    torrentEngineProvider.overrideWith((ref) {
      final engine = ref.watch(downloadDatasourceProvider).engine;
      return engine.config.enableTorrents ? engine : null;
    }),
  downloadDirectoryProvider.overrideWith(
    (ref) => ref.watch(effectiveDownloadDirectoryProvider),
  ),
  downloadDeleteChoiceProvider.overrideWith(
    (ref) => switch (ref.watch(appSettingsProvider).deleteAction) {
      DeleteAction.ask => null,
      DeleteAction.deleteFile => true,
      DeleteAction.removeOnly => false,
    },
  ),
  openSettingsProvider.overrideWith(
    (ref) => (context) async {
      await Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
    },
  ),
  settingsHasUpdatesProvider.overrideWith(
    (ref) => ref.watch(
      externalToolsControllerProvider.select((state) => state.hasUpdates),
    ),
  ),
  externalToolsMaintenanceProvider.overrideWith(
    (ref) =>
        _EngineExternalToolsMaintenance(ref.watch(downloadDatasourceProvider)),
  ),
  minimizeAppProvider.overrideWith(
    (ref) =>
        () => ref.read(windowServiceProvider.notifier).minimizeWindow(),
  ),
  if (quitApp != null)
    quitAppProvider.overrideWithValue(quitApp)
  else
    quitAppProvider.overrideWith(
      (ref) =>
          () => ref.read(windowServiceProvider.notifier).quit(),
    ),
  downloadPreferencesProvider.overrideWith(
    (ref) =>
        _SettingsDownloadPreferences(ref.watch(settingsRepositoryProvider)),
  ),
  exportSettingsTextProvider.overrideWith(
    (ref) => ref.read(settingsRepositoryProvider).exportJson,
  ),
  importSettingsTextProvider.overrideWith(
    (ref) =>
        (text) => ref.read(appSettingsProvider.notifier).importJson(text),
  ),
];

class _EngineExternalToolsMaintenance implements ExternalToolsMaintenance {
  const _EngineExternalToolsMaintenance(this._datasource);

  final EngineDownloadDatasource _datasource;

  @override
  Stream<bool> get busyChanges => _datasource.externalToolsBusyChanges;

  @override
  Future<T> withExternalToolsMaintenance<T>(
    Future<T> Function(Future<void> Function() refresh) action,
  ) => _datasource.withExternalToolsMaintenance(action);
}

class _SettingsDownloadPreferences implements DownloadPreferences {
  const _SettingsDownloadPreferences(this._repository);

  final SettingsRepository _repository;

  @override
  FileConflictPolicy? loadConflictPolicy() =>
      _repository.loadSettings().fileConflictPolicy;

  @override
  void saveConflictPolicy(FileConflictPolicy? policy) =>
      _repository.saveConflictPolicy(policy);

  @override
  List<String> loadRecentDirectories() => _repository.loadRecentDirectories();

  @override
  void saveRecentDirectories(List<String> directories) =>
      _repository.saveRecentDirectories(directories);
}
