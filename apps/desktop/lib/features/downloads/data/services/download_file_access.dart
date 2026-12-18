import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:pdm_engine/pdm_engine.dart' show resolveUniquePath;

Future<String> readDownloadText(String path) => File(path).readAsString();
bool downloadFileExists(String path) => File(path).existsSync();
bool downloadDirectoryExists(String path) => Directory(path).existsSync();
String suggestUniqueDownloadPath(String path) => resolveUniquePath(path);

/// Read at most one byte past the cap, including if the file grows after picking.
Future<Uint8List> readLocalTorrent(String path) async {
  const limit = 8 * 1024 * 1024;
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in File(path).openRead(0, limit + 1)) {
    bytes.add(chunk);
    if (bytes.length > limit) {
      throw const DownloadError('torrent-file-too-large', 'The .torrent file is too large.');
    }
  }
  return bytes.takeBytes();
}
