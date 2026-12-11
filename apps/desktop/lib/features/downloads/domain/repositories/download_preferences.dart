import 'package:download_api/download_api.dart';

abstract interface class DownloadPreferences {
  FileConflictPolicy? loadConflictPolicy();
  void saveConflictPolicy(FileConflictPolicy? policy);
  List<String> loadRecentDirectories();
  void saveRecentDirectories(List<String> directories);
}
