import 'package:download_api/download_api.dart';

import 'app_settings.dart';

abstract interface class SettingsRepository {
  AppSettings loadSettings();
  AppSettings syncExclusions(Map<String, bool> edits);
  List<String> loadRecentDirectories();
  void saveSettings(AppSettings settings, {List<String>? recentDirectories});
  void saveConflictPolicy(FileConflictPolicy? policy);
  void saveRecentDirectories(List<String> directories);
  String exportJson();
}
