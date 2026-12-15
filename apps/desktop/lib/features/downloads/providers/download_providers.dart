import 'package:download_api/download_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fpdart/fpdart.dart';
import 'package:pdm/core/error/failures.dart';
import 'package:pdm/core/services/external_tools_service.dart';
import 'package:pdm/features/downloads/data/services/disk_space_service.dart';
import 'package:pdm/features/downloads/data/services/download_file_access.dart';
import 'package:pdm/features/downloads/data/services/file_opener.dart';
import 'package:pdm/features/downloads/data/services/thumbnail_service.dart';
import 'package:pdm/features/downloads/domain/entities/download.dart';
import 'package:pdm/features/downloads/domain/repositories/download_repository.dart';

final downloadRepositoryProvider = Provider<DownloadRepository>(
  (ref) =>
      throw StateError('Download repository must be bound at the app root'),
);

final downloadsActionsProvider = Provider<DownloadsActions>((ref) {
  return DownloadsActions(ref.watch(downloadRepositoryProvider));
});

/// Whether the native drag-and-drop target is available.
///
/// The target lives in the platform runners (`linux/runner/drop_target.cc`,
/// `windows/runner/drop_target.cpp`), not in a plugin, and a widget
/// test has no runner behind the `pdm/drop_target` channel. Tests
/// override this to false so the screen renders without subscribing.
final dropTargetEnabledProvider = Provider<bool>((ref) => true);

/// Opens a downloaded file or shows it in the file manager. A
/// separate provider so tests can record launches instead of opening
/// real files.
final fileOpenerProvider =
    Provider<
      ({
        Future<void> Function(String) openFile,
        Future<void> Function(String) showInFolder,
      })
    >((ref) {
      const opener = FileOpener();
      return (openFile: opener.openFile, showInFolder: opener.showInFolder);
    });

final readDownloadTextProvider = Provider<Future<String> Function(String)>(
  (ref) => readDownloadText,
);
final downloadFileExistsProvider = Provider<bool Function(String)>(
  (ref) => downloadFileExists,
);
final suggestUniqueDownloadPathProvider = Provider<String Function(String)>(
  (ref) => suggestUniqueDownloadPath,
);
final downloadFreeSpaceProvider = Provider<Future<int?> Function(String)>(
  (ref) => const DiskSpaceService().freeBytes,
);
final downloadThumbnailProvider = Provider<Future<String?> Function(Download)>(
  (ref) =>
      ThumbnailService(resolveTools: ref.watch(externalToolsResolverProvider))
          .thumbnailFor,
);

/// The user-facing download actions
/// (add/pause/resume/cancel/retry/delete/priority).
class DownloadsActions {
  DownloadsActions(this._repository);

  final DownloadRepository _repository;

  Future<Either<Failure, ProbeResult>> probeUrl(String url) =>
      _repository.probeUrl(url);

  Future<Either<Failure, Unit>> pauseDownload(String id) =>
      _repository.pauseDownload(id);

  Future<Either<Failure, Unit>> resumeDownload(String id) =>
      _repository.resumeDownload(id);

  Future<Either<Failure, Unit>> cancelDownload(String id) =>
      _repository.cancelDownload(id);

  Future<Either<Failure, Unit>> retryDownload(String id) =>
      _repository.retryDownload(id);

  Future<Either<Failure, Unit>> setPriority(String id, int priority) =>
      _repository.setPriority(id, priority);

  Future<Either<Failure, Unit>> deleteDownload(
    String id, {
    bool deleteFile = false,
  }) => _repository.deleteDownload(id, deleteFile: deleteFile);

  Future<Either<Failure, Unit>> deleteFile(String id) =>
      _repository.deleteFile(id);

  Future<Either<Failure, Unit>> renameFile(String id, String newFileName) =>
      _repository.renameFile(id, newFileName);

  Future<Either<Failure, Unit>> moveFile(String id, String directory) =>
      _repository.moveFile(id, directory);

  Future<Either<Failure, Unit>> changeUrl(String id, String url) =>
      _repository.changeUrl(id, url);

  Future<Either<Failure, Unit>> addMirror(String id, String url) =>
      _repository.addMirror(id, url);
  Future<Either<Failure, Unit>> addTag(String id, String tag) =>
      _repository.addTag(id, tag);
  Future<Either<Failure, Unit>> removeTag(String id, String tag) =>
      _repository.removeTag(id, tag);

  Future<Either<Failure, UpdateCheckResult>> checkForUpdate(String id) =>
      _repository.checkForUpdate(id);

  Future<Either<Failure, IntegrityResult>> verifyFile(String id) =>
      _repository.verifyFile(id);

  Future<Either<Failure, Unit>> setGlobalBandwidthLimit(int? bytesPerSecond) =>
      _repository.setGlobalBandwidthLimit(bytesPerSecond);

  Future<Either<Failure, List<DownloadSegment>>> getSegments(String id) =>
      _repository.getSegments(id);
}
