import '../repositories/download_preferences.dart';

class RememberDownloadDirectory {
  const RememberDownloadDirectory(this._preferences);

  final DownloadPreferences _preferences;

  void call(String chosen, {required String defaultDirectory}) {
    if (chosen == defaultDirectory) return;
    final recent = [
      chosen,
      ..._preferences.loadRecentDirectories().where(
        (directory) => directory != chosen,
      ),
    ].take(5).toList();
    _preferences.saveRecentDirectories(recent);
  }
}
