import 'package:download_api/download_api.dart';
import 'package:fpdart/fpdart.dart';
import 'package:pdm/core/error/failures.dart';

import '../entities/download.dart';
import '../repositories/download_preferences.dart';
import '../repositories/download_repository.dart';

class CreateDownload {
  const CreateDownload(this._repository, this._preferences);

  final DownloadRepository _repository;
  final DownloadPreferences _preferences;

  Future<Either<Failure, Download>> call(
    String url, {
    String? directory,
    String? fileName,
    FileConflictPolicy? conflictPolicy,
    bool rememberPolicy = false,
    bool paused = false,
  }) {
    if (rememberPolicy && conflictPolicy != null) {
      _preferences.saveConflictPolicy(conflictPolicy);
    }
    return _repository.addDownload(
      url,
      directory: directory,
      fileName: fileName,
      conflictPolicy: conflictPolicy ?? _preferences.loadConflictPolicy(),
      paused: paused,
    );
  }
}
