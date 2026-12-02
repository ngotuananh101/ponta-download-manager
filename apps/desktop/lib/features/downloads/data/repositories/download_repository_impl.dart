import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:fpdart/fpdart.dart';
import 'package:pdm/core/error/failures.dart';
import 'package:pdm/features/downloads/data/datasources/download_mapper.dart';
import 'package:pdm/features/downloads/data/datasources/engine_download_datasource.dart';
import 'package:pdm/features/downloads/domain/entities/download.dart';
import 'package:pdm/features/downloads/domain/repositories/download_repository.dart';

/// The repository over the in-process engine datasource. The engine
/// is the source of truth: no state is flipped locally, and a
/// download created here comes back with the engine's id.
class DownloadRepositoryImpl implements DownloadRepository {
  DownloadRepositoryImpl(this._datasource);

  final EngineDownloadDatasource _datasource;

  @override
  Stream<List<Download>> watchDownloads() => _datasource.watchDownloads();

  @override
  Future<Either<Failure, ProbeResult>> probeUrl(String url) {
    if (!_isHttpUrl(url)) {
      return Future.value(
        const Left(
          ValidationFailure('URL must start with http:// or https://'),
        ),
      );
    }
    return _guard(() => _datasource.probeUrl(url));
  }

  @override
  Future<Either<Failure, Download>> addDownload(
    String url, {
    String? directory,
    String? fileName,
    FileConflictPolicy? conflictPolicy,
    bool paused = false,
  }) {
    if (!_isHttpUrl(url)) {
      return Future.value(
        const Left(
          ValidationFailure('URL must start with http:// or https://'),
        ),
      );
    }
    return _guard(() async {
      final info = await _datasource.addDownload(
        url,
        directory: directory,
        fileName: fileName,
        conflictPolicy: conflictPolicy,
        paused: paused,
      );
      return downloadFromInfo(info);
    });
  }

  /// An http(s) URL with a real host. `Uri` accepts `http:///f.bin`
  /// and `http://:9/f.bin` with an empty host; sending those to the
  /// engine (and then `HttpClient.openUrl`) would fail outside the
  /// failure path, leaving the Add dialog stuck.
  bool _isHttpUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  @override
  Future<Either<Failure, Unit>> pauseDownload(String id) =>
      _act(() => _datasource.pauseDownload(id));

  @override
  Future<Either<Failure, Unit>> resumeDownload(String id) =>
      _act(() => _datasource.resumeDownload(id));

  @override
  Future<Either<Failure, Unit>> cancelDownload(String id) =>
      _act(() => _datasource.cancelDownload(id));

  @override
  Future<Either<Failure, Unit>> retryDownload(String id) =>
      _act(() => _datasource.retryDownload(id));

  @override
  Future<Either<Failure, Unit>> setPriority(String id, int priority) =>
      _act(() => _datasource.setPriority(id, priority));

  @override
  Future<Either<Failure, Unit>> deleteDownload(
    String id, {
    bool deleteFile = false,
  }) =>
      _act(() => _datasource.deleteDownload(id, deleteFile: deleteFile));

  @override
  Future<Either<Failure, Unit>> deleteFile(String id) =>
      _act(() => _datasource.deleteFile(id));

  @override
  Future<Either<Failure, Unit>> renameFile(String id, String newFileName) =>
      _act(() => _datasource.renameFile(id, newFileName));

  @override
  Future<Either<Failure, Unit>> moveFile(String id, String directory) =>
      _act(() => _datasource.moveFile(id, directory));

  @override
  Future<Either<Failure, Unit>> changeUrl(String id, String url) =>
      _act(() => _datasource.changeUrl(id, url));

  @override
  Future<Either<Failure, Unit>> addMirror(String id, String url) =>
      _act(() => _datasource.addMirror(id, url));
  @override
  Future<Either<Failure, Unit>> addTag(String id, String tag) =>
      _act(() => _datasource.addTag(id, tag));
  @override
  Future<Either<Failure, Unit>> removeTag(String id, String tag) =>
      _act(() => _datasource.removeTag(id, tag));

  @override
  Future<Either<Failure, UpdateCheckResult>> checkForUpdate(String id) =>
      _guard(() => _datasource.checkForUpdate(id));

  @override
  Future<Either<Failure, IntegrityResult>> verifyFile(String id) =>
      _guard(() => _datasource.verifyFile(id));

  @override
  Future<Either<Failure, Unit>> setGlobalBandwidthLimit(
    int? bytesPerSecond,
  ) => _act(() => _datasource.setGlobalBandwidthLimit(bytesPerSecond));

  @override
  Future<Either<Failure, List<DownloadSegment>>> getSegments(
    String id,
  ) =>
      _guard(() => _datasource.getSegments(id));

  Future<Either<Failure, Unit>> _act(Future<void> Function() call) =>
      _guard(() async {
        await call();
        return unit;
      });

  /// Runs [call] behind the repository's failure boundary. A
  /// [DownloadError] is a known engine failure; anything else (for
  /// example a `StateError` from a disposed engine, or a filesystem
  /// exception from a file action) must still become a `Left` —
  /// otherwise the UI action throws and the user gets no feedback.
  Future<Either<Failure, T>> _guard<T>(Future<T> Function() call) async {
    try {
      return Right(await call());
    } on DownloadError catch (e) {
      return Left(_toFailure(e));
    } catch (e) {
      return Left(UnexpectedFailure(e.toString()));
    }
  }

  Failure _toFailure(DownloadError error) {
    if (error.code == 'file-exists') {
      // The conflict dialog needs the actual final path. An occupied
      // temporary work path is a different failure, not an invitation
      // to overwrite or rename the destination.
      const prefix = 'Destination already exists: ';
      if (error.message.startsWith(prefix)) {
        final destination = error.message.substring(prefix.length);
        if (destination.isNotEmpty) return FileExistsFailure(destination);
      }
    }
    if (error.code == IpcErrorCode.notFound) {
      return const ValidationFailure('Download not found');
    }
    return UnexpectedFailure(error.message);
  }
}
