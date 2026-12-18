import 'dart:convert';
import 'dart:typed_data';

import 'package:download_platform/download_platform.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Resolves the default download directory: whatever the OS reports as the
/// user's Downloads folder (see `download_platform`). A separate provider so
/// tests can answer it instead of depending on the machine's configuration.
final downloadDirectoryResolverProvider = Provider<String Function()>(
  (ref) => defaultDownloadDirectory,
);

/// Picks a directory with the system folder dialog. A separate
/// provider so tests can answer the picker instead of opening a
/// real dialog.
final directoryPickerProvider = Provider<Future<String?> Function()>(
  (ref) =>
      () => FilePicker.getDirectoryPath(),
);

/// Asks the user where to save a text file and writes it there.
///
/// Returns false when the dialog was cancelled. A separate provider so
/// tests can answer the dialog without opening a real one.
///
/// file_picker 13's `saveFile` takes the bytes and writes the file
/// itself; it no longer hands back a path for the caller to write to.
typedef SaveTextFile = Future<bool> Function(String fileName, String contents);

final saveFileProvider = Provider<SaveTextFile>(
  (ref) => (fileName, contents) async {
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      bytes: Uint8List.fromList(utf8.encode(contents)),
      mimeType: fileName.endsWith('.json') ? 'application/json' : 'text/plain',
    );
    return uri != null;
  },
);

final pickTorrentFileProvider = Provider<Future<String?> Function()>(
  (ref) => () async {
    final file = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['torrent']);
    return file?.path;
  },
);

/// Picks a file to read from with the system file dialog. A separate
/// provider so tests can answer the picker instead of opening a
/// real dialog.
final pickFileProvider = Provider<Future<String?> Function()>(
  (ref) => () async {
    final file = await FilePicker.pickFile();
    return file?.path;
  },
);
