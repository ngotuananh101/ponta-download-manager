import 'package:download_api/download_api.dart';

import '../repositories/download_preferences.dart';
import '../repositories/download_repository.dart';

class AddDownloadBatch {
  const AddDownloadBatch(this._repository, this._preferences);

  final DownloadRepository _repository;
  final DownloadPreferences _preferences;

  Future<({int added, int failed})> call(List<String> urls) async {
    if (urls.isEmpty) return (added: 0, failed: 0);
    final policy =
        _preferences.loadConflictPolicy() ?? FileConflictPolicy.rename;
    var added = 0;
    var failed = 0;
    for (final url in urls) {
      final result = await _repository.addDownload(url, conflictPolicy: policy);
      result.match((_) => failed++, (_) => added++);
    }
    return (added: added, failed: failed);
  }
}
