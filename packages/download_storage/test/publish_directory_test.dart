import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_storage/download_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('directory publication', () {
    late Directory parent;
    late Directory prepared;
    late String destination;

    setUp(() {
      parent = Directory.systemTemp.createTempSync('pdm-directory-publish-');
      addTearDown(() => parent.deleteSync(recursive: true));
      prepared = Directory(p.join(parent.path, 'prepared'))..createSync();
      File(p.join(prepared.path, 'selected.txt')).writeAsStringSync('selected');
      destination = p.join(parent.path, 'finished');
    });

    test('moves the same directory with its selected content', () {
      publishDirectoryWithoutReplacing(prepared, destination);
      expect(prepared.existsSync(), isFalse);
      expect(File(p.join(destination, 'selected.txt')).readAsStringSync(), 'selected');
    });

    test('retains prepared output when even an empty directory occupies the destination', () {
      final existing = Directory(destination)..createSync();
      expect(
        () => publishDirectoryWithoutReplacing(prepared, destination),
        throwsA(isA<DownloadError>().having((error) => error.code, 'code', 'file-exists')),
      );
      expect(existing.listSync(), isEmpty);
      expect(File(p.join(prepared.path, 'selected.txt')).readAsStringSync(), 'selected');
    });

    test('does not publish a regular file as a directory', () {
      final file = File(p.join(parent.path, 'not-a-directory'))
        ..writeAsStringSync('keep');
      expect(
        () => publishDirectoryWithoutReplacing(Directory(file.path), destination),
        throwsA(isA<DownloadError>()),
      );
      expect(file.readAsStringSync(), 'keep');
      expect(FileSystemEntity.typeSync(destination), FileSystemEntityType.notFound);
    });

    test('does not publish a symlink as a directory', () {
      final link = Link(p.join(parent.path, 'alias'))..createSync(prepared.path);
      expect(
        () => publishDirectoryWithoutReplacing(Directory(link.path), destination),
        throwsA(isA<DownloadError>()),
      );
      expect(link.existsSync(), isTrue);
      expect(prepared.existsSync(), isTrue);
      expect(FileSystemEntity.typeSync(destination), FileSystemEntityType.notFound);
    }, skip: !Platform.isLinux);

    test('does not replace an existing file with a directory', () {
      final existing = File(destination)..writeAsStringSync('keep');
      expect(
        () => publishDirectoryWithoutReplacing(prepared, destination),
        throwsA(isA<DownloadError>().having((error) => error.code, 'code', 'file-exists')),
      );
      expect(existing.readAsStringSync(), 'keep');
      expect(prepared.existsSync(), isTrue);
    });
  }, skip: !(Platform.isLinux || Platform.isWindows));
}
