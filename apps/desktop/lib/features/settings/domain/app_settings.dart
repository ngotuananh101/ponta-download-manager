import 'package:download_api/download_api.dart';
import 'package:path/path.dart' as p;

/// The action shared by the minimize and close controls.
enum WindowAction { tray, quit }

enum StartupState { normal, tray }

/// What the Delete button does with the download's finished file.
enum DeleteAction { removeOnly, deleteFile, ask }

/// Persisted preferences. A null directory follows the OS Downloads folder.
class AppSettings {
  const AppSettings({
    this.downloadDirectory,
    this.maxConcurrentDownloads = 3,
    this.maxConnectionsPerDownload = 8,
    this.fileConflictPolicy,
    this.launchAtStartup = false,
    this.systemLoggingEnabled = false,
    this.windowAction = WindowAction.tray,
    this.startupState = StartupState.normal,
    this.deleteAction = DeleteAction.ask,
    this.excludedSites = const [],
  });

  final String? downloadDirectory;
  final int maxConcurrentDownloads;
  final int maxConnectionsPerDownload;
  final FileConflictPolicy? fileConflictPolicy;
  final bool launchAtStartup;
  final bool systemLoggingEnabled;
  final WindowAction windowAction;
  final StartupState startupState;
  final DeleteAction deleteAction;
  final List<String> excludedSites;

  bool hasSameExclusions(List<String> other) {
    final sites = excludedSites.toSet();
    return other.length == excludedSites.length && other.every(sites.contains);
  }

  List<String> editedSites(Map<String, bool> edits) {
    final sites = excludedSites.toSet();
    for (final entry in edits.entries) {
      if (entry.value) {
        sites.add(entry.key);
      } else {
        sites.remove(entry.key);
      }
    }
    return List.unmodifiable(sites);
  }

  /// Only the conflict dialog and browser can write while Settings is open.
  /// Rebase those fields at commit time, after any async startup changes.
  AppSettings mergeConcurrentChanges(
    AppSettings latest,
    Map<String, bool> edits, {
    required bool keepLatestConflict,
  }) => AppSettings(
    downloadDirectory: downloadDirectory,
    maxConcurrentDownloads: maxConcurrentDownloads,
    maxConnectionsPerDownload: maxConnectionsPerDownload,
    fileConflictPolicy: keepLatestConflict
        ? latest.fileConflictPolicy
        : fileConflictPolicy,
    launchAtStartup: launchAtStartup,
    systemLoggingEnabled: systemLoggingEnabled,
    windowAction: windowAction,
    startupState: startupState,
    deleteAction: deleteAction,
    excludedSites: latest.editedSites(edits),
  );

  Map<String, bool> exclusionChangesFrom(AppSettings previous) {
    final before = previous.excludedSites.toSet();
    final after = excludedSites.toSet();
    return {
      for (final site in before.difference(after)) site: false,
      for (final site in after.difference(before)) site: true,
    };
  }

  void validate() {
    for (final value in [maxConcurrentDownloads, maxConnectionsPerDownload]) {
      if (value < 1 || value > 32) {
        throw ArgumentError('Download limits must be integers from 1 to 32');
      }
    }
    final directory = downloadDirectory;
    if (directory != null &&
        (directory.trim().isEmpty || !p.isAbsolute(directory))) {
      throw ArgumentError('Download folder must be an absolute path');
    }
  }
}
