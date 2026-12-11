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
