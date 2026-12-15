import 'dart:io';

import 'package:test/test.dart';

void main() {
  test(
    'Core runtime does not import or declare a dependency on the HTTP adapter',
    () {
      final manifest = File('pubspec.yaml').readAsStringSync();
      expect(
        RegExp(
          r'^  download_transport:',
          multiLine: true,
        ).hasMatch(manifest.split('dev_dependencies:').first),
        isFalse,
      );
      for (final file in Directory(
        'lib',
      ).listSync(recursive: true).whereType<File>()) {
        if (file.path.endsWith('.dart')) {
          expect(
            file.readAsStringSync(),
            isNot(contains('package:download_transport/')),
            reason: file.path,
          );
        }
      }
    },
  );
}
