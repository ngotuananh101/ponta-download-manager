import 'dart:io' show File;

import 'package:material_ui/material_ui.dart';

/// Renders an already-resolved thumbnail path; discovery belongs to Data.
class FileThumbnail extends StatelessWidget {
  const FileThumbnail({required this.path, required this.fallback, super.key});

  final String path;
  final Widget fallback;

  @override
  Widget build(BuildContext context) => Image.file(
    File(path),
    width: 120,
    height: 120,
    fit: BoxFit.cover,
    cacheWidth: 240,
    errorBuilder: (_, _, _) => fallback,
  );
}
