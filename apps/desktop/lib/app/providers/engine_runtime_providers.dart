import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:pdm/core/providers/file_dialog_providers.dart';
import 'package:pdm/core/services/external_tools_service.dart';
import 'package:pdm/features/downloads/data/datasources/engine_download_datasource.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';
import 'package:pdm_engine/pdm_engine.dart';

import '../engine_ipc_host.dart';
import '../torrent_prompt_coordinator.dart';

/// The default download directory. A separate provider so the screen can read
/// it without opening the engine.
final effectiveDownloadDirectoryProvider = Provider<String>(
  (ref) =>
      ref.watch(appSettingsProvider).downloadDirectory ??
      ref.watch(downloadDirectoryResolverProvider)(),
);

/// Injectable engine construction keeps integration tests on temporary DBs.
final engineFactoryProvider = Provider<PdmEngine Function(EngineConfig)>((ref) {
  final resolve = ref.watch(externalToolsResolverProvider);
  return (config) =>
      PdmEngine.open(config: config, resolveExternalTools: resolve);
});

/// Listeners update defaults without disposing a live engine or IPC host.
final downloadDatasourceProvider = Provider<EngineDownloadDatasource>((ref) {
  EngineConfig config() {
    final settings = ref.read(appSettingsProvider);
    return EngineConfig(
      downloadDirectory: ref.read(effectiveDownloadDirectoryProvider),
      maxConcurrentDownloads: settings.maxConcurrentDownloads,
      maxConnectionsPerDownload: settings.maxConnectionsPerDownload,
      enableTorrents: PdmEngine.supportsTorrents,
    );
  }

  final initial = config();
  final datasource = EngineDownloadDatasource(
    engine: ref.read(engineFactoryProvider)(initial),
    downloadDirectory: initial.downloadDirectory,
  );
  ref.listen(appSettingsProvider, (_, _) => datasource.updateConfig(config()));
  ref.onDispose(() => unawaited(datasource.dispose()));
  return datasource;
});

/// The IPC server the browser extension's native host talks to.
/// Started at app startup; closed on quit (and by onDispose).
final engineIpcHostProvider = FutureProvider<EngineIpcHost>((ref) async {
  final engine = ref.watch(downloadDatasourceProvider).engine;
  final host = EngineIpcHost.start(
    engine: engine,
    socketPath: ref.watch(engineIpcSocketPathProvider),
    syncExclusions: ref.read(appSettingsProvider.notifier).syncExclusions,
    offerTorrent: engine.config.enableTorrents
      ? ref.watch(torrentPromptCoordinatorProvider).offer : null,
  );
  ref.onDispose(
    () => unawaited(
      host.then<void>(
        (value) => value.close(),
        onError: (Object _, StackTrace _) {},
      ),
    ),
  );
  return host;
});

final engineIpcSocketPathProvider = Provider<String?>((ref) => null);

/// Quit drains the engine before closing IPC. Provider disposal may also
/// request cleanup; each resource returns its existing shutdown future.
final stopEngineRuntimeProvider = Provider<Future<void> Function()>((ref) {
  Future<void>? pending;
  final log = Logger('EngineRuntime');
  Future<void> stop() async {
    try {
      await ref.read(downloadDatasourceProvider).dispose();
    } catch (error) {
      log.warning('Failed to dispose the engine on quit: $error');
    }
    try {
      await (await ref.read(engineIpcHostProvider.future)).close();
    } catch (error) {
      log.warning('Failed to close the IPC host on quit: $error');
    }
  }

  return () => pending ??= stop();
});
