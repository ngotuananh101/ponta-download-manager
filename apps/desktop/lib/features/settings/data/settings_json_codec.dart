import 'dart:convert';

import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart' show normalizeExcludedSite;
import 'package:path/path.dart' as p;

import '../domain/app_settings.dart';

abstract final class SettingsJsonCodec {
  static AppSettings decode(Map<String, Object?> json) {
    int count(String key, int fallback) {
      final value = json[key];
      return value is int && value >= 1 && value <= 32 ? value : fallback;
    }

    final directory = json['downloadDirectory'];
    return AppSettings(
      downloadDirectory:
          directory is String &&
              directory.trim().isNotEmpty &&
              p.isAbsolute(directory)
          ? directory
          : null,
      maxConcurrentDownloads: count('maxConcurrentDownloads', 3),
      maxConnectionsPerDownload: count('maxConnectionsPerDownload', 8),
      fileConflictPolicy: switch (json['fileConflictPolicy']) {
        'overwrite' => FileConflictPolicy.overwrite,
        'rename' => FileConflictPolicy.rename,
        _ => null,
      },
      launchAtStartup: json['launchAtStartup'] == true,
      systemLoggingEnabled: json['systemLoggingEnabled'] == true,
      windowAction: json['windowAction'] == 'quit'
          ? WindowAction.quit
          : WindowAction.tray,
      startupState: json['startupState'] == 'tray'
          ? StartupState.tray
          : StartupState.normal,
      excludedSites: _sites(json['excludedSites']),
      deleteAction: switch (json['deleteAction']) {
        'removeOnly' => DeleteAction.removeOnly,
        'deleteFile' => DeleteAction.deleteFile,
        _ => DeleteAction.ask,
      },
    );
  }

  static Map<String, Object?> encode(AppSettings settings) => {
    'downloadDirectory': settings.downloadDirectory,
    'maxConcurrentDownloads': settings.maxConcurrentDownloads,
    'maxConnectionsPerDownload': settings.maxConnectionsPerDownload,
    'fileConflictPolicy': settings.fileConflictPolicy?.name,
    'launchAtStartup': settings.launchAtStartup,
    'systemLoggingEnabled': settings.systemLoggingEnabled,
    'windowAction': settings.windowAction.name,
    'startupState': settings.startupState.name,
    'deleteAction': settings.deleteAction.name,
    'excludedSites': _sites(settings.excludedSites),
  };

  static List<String> _sites(Object? value) {
    if (value is! List) return const [];
    return List.unmodifiable(
      value.whereType<String>().map(normalizeExcludedSite).nonNulls.toSet(),
    );
  }

  static Map<String, Object?>? decodeObject(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  static List<String> decodeRecentDirectories(Map<String, Object?> json) {
    final list = json['recentSaveDirectories'];
    return list is List ? list.whereType<String>().toList() : const [];
  }

  static ({AppSettings settings, List<String> recentDirectories})? decodeImport(
    String text,
  ) {
    final json = decodeObject(text);
    if (json == null) return null;
    return (
      settings: decode(json),
      recentDirectories: decodeRecentDirectories(json),
    );
  }
}
