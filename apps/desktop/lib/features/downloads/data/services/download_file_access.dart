import 'dart:io';

import 'package:pdm_engine/pdm_engine.dart' show resolveUniquePath;

Future<String> readDownloadText(String path) => File(path).readAsString();
bool downloadFileExists(String path) => File(path).existsSync();
String suggestUniqueDownloadPath(String path) => resolveUniquePath(path);
