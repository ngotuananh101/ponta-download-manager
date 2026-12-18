import 'dart:io';

import 'package:path/path.dart' as p;

String windowsExtendedPath(String path) {
  // Extended-length paths are passed without normalizing dot segments or
  // converting forward slashes. Normalize before adding the prefix.
  final absolute = p.windows.normalize(File(path).absolute.path);
  if (absolute.startsWith(r'\\?\') || absolute.startsWith(r'\\.\')) {
    return absolute;
  }
  return absolute.startsWith(r'\\')
      ? r'\\?\UNC\' + absolute.substring(2)
      : r'\\?\' + absolute;
}
