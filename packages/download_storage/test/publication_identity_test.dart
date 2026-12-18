import 'dart:io';

import 'package:download_storage/download_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('publication identity', () {
    late Directory parent;
    setUp(() {
      parent = Directory.systemTemp.createTempSync('pdm-identity-');
      addTearDown(() => parent.deleteSync(recursive: true));
    });

    test('directory identity follows a rename, not a replacement path', () {
      final source = Directory(p.join(parent.path, 'before'))..createSync();
      final target = p.join(parent.path, 'after');
      final identity = publicationIdentity(source.path, directory: true);
      expect(identity, isNotNull);
      source.renameSync(target);
      expect(publicationIdentity(target, directory: true), identity);
      expect(publicationIdentity(source.path, directory: true), isNull);
      source.createSync();
      expect(publicationIdentity(source.path, directory: true), isNot(identity));
    });

    test('file identity distinguishes equal content and rejects wrong type', () {
      final source = File(p.join(parent.path, 'one'))..writeAsStringSync('same');
      final other = File(p.join(parent.path, 'two'))..writeAsStringSync('same');
      final identity = publicationIdentity(source.path, directory: false);
      expect(identity, isNotNull);
      expect(publicationIdentity(other.path, directory: false), isNot(identity));
      expect(publicationIdentity(source.path, directory: true), isNull);
      expect(publicationIdentity(parent.path, directory: false), isNull);
    });

    test('does not take ownership of a link to a real directory', () {
      final actual = Directory(p.join(parent.path, 'actual'))..createSync();
      final link = Link(p.join(parent.path, 'alias'))..createSync(actual.path);
      expect(publicationIdentity(actual.path, directory: true), isNotNull);
      expect(publicationIdentity(link.path, directory: true), isNull);
    }, skip: !Platform.isLinux);
  }, skip: !(Platform.isLinux || Platform.isWindows));
}
