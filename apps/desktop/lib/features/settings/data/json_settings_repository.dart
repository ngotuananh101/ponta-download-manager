import 'dart:convert';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:path/path.dart' as p;
import 'package:pdm/core/app_data_dir.dart';

import '../domain/app_settings.dart';
import '../domain/settings_repository.dart';
import 'settings_json_codec.dart';

/// Shared JSON preference storage. Legacy conflict/recent-folder writes
/// preserve every other preference, including keys from future versions.
class JsonSettingsRepository implements SettingsRepository {
  JsonSettingsRepository({String? filePath})
    : _filePath = filePath ?? p.join(defaultAppDataDir(), 'settings.json');

  final String _filePath;
  String get directory => p.dirname(_filePath);

  @override
  AppSettings loadSettings() => SettingsJsonCodec.decode(_readJson());

  @override
  List<String> loadRecentDirectories() =>
      SettingsJsonCodec.decodeRecentDirectories(_readJson());

  @override
  AppSettings syncExclusions(Map<String, bool> edits) {
    // IPC supplies validated hostnames. Never replace unreadable preferences
    // with defaults or rewrite unrelated fields during a browser edit.
    final file = File(_filePath);
    final existing = file.existsSync()
        ? SettingsJsonCodec.decodeObject(file.readAsStringSync())
        : <String, Object?>{};
    if (existing == null) throw const FormatException('Invalid settings file');
    final current = SettingsJsonCodec.decode(existing);
    final sites = current.editedSites(edits);
    if (current.hasSameExclusions(sites)) return current;
    final next = {...existing, 'excludedSites': sites};
    _write(next);
    return SettingsJsonCodec.decode(next);
  }

  @override
  void saveConflictPolicy(FileConflictPolicy? policy) =>
      _write({..._readJson(), 'fileConflictPolicy': policy?.name});

  @override
  void saveRecentDirectories(List<String> directories) =>
      _write({..._readJson(), 'recentSaveDirectories': directories});

  @override
  void saveSettings(AppSettings settings, {List<String>? recentDirectories}) {
    settings.validate();
    final existing = _readJson();
    _write({
      ...existing,
      ...SettingsJsonCodec.encode(settings),
      'recentSaveDirectories':
          recentDirectories ??
          SettingsJsonCodec.decodeRecentDirectories(existing),
    });
  }

  @override
  String exportJson() {
    final existing = _readJson();
    return jsonEncode({
      ...SettingsJsonCodec.encode(SettingsJsonCodec.decode(existing)),
      'recentSaveDirectories': SettingsJsonCodec.decodeRecentDirectories(
        existing,
      ),
    });
  }

  Map<String, Object?> _readJson() {
    try {
      return SettingsJsonCodec.decodeObject(
            File(_filePath).readAsStringSync(),
          ) ??
          const {};
    } catch (_) {
      return const {};
    }
  }

  void _write(Map<String, Object?> json) {
    final file = File(_filePath);
    file.parent.createSync(recursive: true);
    // Write beside the destination then rename: a failed write cannot leave
    // a half-serialized preference file behind.
    final temporary = File('$_filePath.tmp');
    try {
      temporary.writeAsStringSync(jsonEncode(json), flush: true);
      temporary.renameSync(_filePath);
    } finally {
      if (temporary.existsSync()) temporary.deleteSync();
    }
  }
}
