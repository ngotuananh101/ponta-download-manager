import 'dart:io';

import 'package:download_storage/download_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('anchored directory', () {
    late Directory parent;

    setUp(() {
      parent = Directory.systemTemp.createTempSync('pdm-anchor-');
      addTearDown(() => parent.deleteSync(recursive: true));
    });

    test('keeps addressing an open directory after it is moved', () {
      final original = Directory(p.join(parent.path, 'original'))..createSync();
      File(p.join(original.path, 'data')).writeAsStringSync('payload');
      final handle = AnchoredDirectory.open(original.path);
      addTearDown(handle.close);
      final moved = original.renameSync(p.join(parent.path, 'moved'));
      expect(handle.identity, publicationIdentity(moved.path, directory: true));
      expect(File(p.join(handle.path, 'data')).readAsStringSync(), 'payload');
    });

    test('rejects opening a path through a directory symlink', () {
      final actual = Directory(p.join(parent.path, 'actual'))..createSync();
      Directory(p.join(actual.path, 'child')).createSync();
      final alias = Link(p.join(parent.path, 'alias'))..createSync(actual.path);
      expect(
        () => AnchoredDirectory.open(p.join(alias.path, 'child')),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('opens a child relative to the held directory, not its former path', () {
      final original = Directory(p.join(parent.path, 'original'))..createSync();
      final child = Directory(p.join(original.path, 'child'))..createSync();
      final expected = publicationIdentity(child.path, directory: true);
      final root = AnchoredDirectory.open(original.path);
      addTearDown(root.close);
      original.renameSync(p.join(parent.path, 'moved'));
      Directory(p.join(original.path, 'child')).createSync(recursive: true);
      final opened = root.openChild('child');
      addTearDown(opened.close);
      expect(opened.identity, expected);
    });

    test('refuses links and non-component names in child operations', () {
      final dir = Directory(p.join(parent.path, 'dir'))..createSync();
      Link(p.join(dir.path, 'alias')).createSync(parent.path);
      final root = AnchoredDirectory.open(dir.path);
      addTearDown(root.close);
      expect(() => root.openChild('alias'), throwsA(isA<FileSystemException>()));
      for (final name in ['', '.', '..', '../dir', '/tmp']) {
        expect(() => root.openChild(name), throwsArgumentError);
        expect(() => root.createChild(name), throwsArgumentError);
      }
    });

    test('creates an exclusive child without claiming an existing directory', () {
      final root = AnchoredDirectory.open(parent.path);
      addTearDown(root.close);
      final child = root.createChild('new');
      addTearDown(child.close);
      expect(child.identity, publicationIdentity(p.join(parent.path, 'new'), directory: true));
      expect(() => root.createChild('new'), throwsA(isA<FileSystemException>()));
    });

    test('reads a regular child without following a link', () {
      final file = File(p.join(parent.path, 'safe'))..writeAsStringSync('ok');
      Link(p.join(parent.path, 'alias')).createSync(file.path);
      final root = AnchoredDirectory.open(parent.path);
      addTearDown(root.close);
      final reader = root.openFileForRead('safe');
      addTearDown(reader.closeSync);
      expect(reader.readSync(2), 'ok'.codeUnits);
      expect(() => root.openFileForRead('alias'), throwsA(isA<FileSystemException>()));
      expect(() => root.openFileForRead('../safe'), throwsArgumentError);
    });

    test('creates new files without opening an existing name or link', () {
      final root = AnchoredDirectory.open(parent.path);
      addTearDown(root.close);
      final writer = root.createFileForWrite('new');
      writer.writeStringSync('keep');
      writer.closeSync();
      final file = File(p.join(parent.path, 'new'));
      Link(p.join(parent.path, 'alias')).createSync(file.path);
      expect(() => root.createFileForWrite('new'), throwsA(isA<FileSystemException>()));
      expect(() => root.createFileForWrite('alias'), throwsA(isA<FileSystemException>()));
      expect(file.readAsStringSync(), 'keep');
    });

    test('opens a private staged file for updates without truncating existing bytes', () {
      final file = File(p.join(parent.path, 'safe'))..writeAsStringSync('abc');
      final root = AnchoredDirectory.open(parent.path);
      addTearDown(root.close);
      final writer = root.openFileForUpdate('safe');
      try {
        writer.setPositionSync(1);
        writer.writeStringSync('X');
      } finally {
        writer.closeSync();
      }
      expect(file.readAsStringSync(), 'aXc');
    });

    test('rejects shared inodes when opening private staged files', () async {
      final file = File(p.join(parent.path, 'safe'))..writeAsStringSync('keep');
      final alias = p.join(parent.path, 'other');
      expect((await Process.run('ln', [file.path, alias])).exitCode, 0);
      final root = AnchoredDirectory.open(parent.path);
      addTearDown(root.close);
      expect(() => root.openFileForRead('safe'), throwsA(isA<FileSystemException>()));
      expect(() => root.openFileForUpdate('safe'), throwsA(isA<FileSystemException>()));
      expect(file.readAsStringSync(), 'keep');
    });

    test('closing a handle prevents later use of its descriptor path', () {
      final handle = AnchoredDirectory.open(parent.path);
      handle.close();
      handle.close();
      expect(() => handle.path, throwsStateError);
    });
  }, skip: !Platform.isLinux);
}
