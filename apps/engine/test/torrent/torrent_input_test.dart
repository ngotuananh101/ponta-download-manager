import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:test/test.dart';

const _hash = '000102030405060708090a0b0c0d0e0f10111213';
const _base32 = 'AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT';
const _magnet = 'magnet:?xt=urn:btih:$_hash';
const _rawHash = 'fe0a9b2ed9007f6dbe0a6a04386f75c4cc56758c';
final _pieces = List.filled(20, 'x').join();

Uint8List _encode(String value) => Uint8List.fromList(utf8.encode(value));
String _string(String value) => '${utf8.encode(value).length}:$value';
String _file(List<String> path, {String attr = '', int length = 1}) =>
    'd4:attr${_string(attr)}6:lengthi${length}e'
    '4:pathl${path.map(_string).join()}ee';
Uint8List _multi(List<String> files) => _encode(
    'd4:infod5:filesl${files.join()}e4:name4:root'
    '12:piece lengthi16384e6:pieces20:${_pieces}ee');
Uint8List _raw({String length = '1', String pieceLength = '16384',
    String? pieces, String extraInfo = ''}) => _encode(
    'd4:infod4:name5:a.txt6:lengthi${length}e12:piece lengthi${pieceLength}e'
    '6:pieces${_string(pieces ?? _pieces)}${extraInfo}ee');

void main() {
  group('magnet', () {
    test('normalizes uppercase hex and lowercase base32 to one hash', () {
      expect(parseMagnet('magnet:?xt=urn:btih:${_hash.toUpperCase()}').infoHash,
          _hash);
      expect(parseMagnet('$_magnet&xt=urn:btih:${_base32.toLowerCase()}').infoHash,
          _hash);
    });

    test('rejects conflicting btih values', () {
      expect(() => parseMagnet('$_magnet&xt=urn:btih:${'f' * 40}'),
          throwsFormatException);
    });

    test('reports v2-only as unsupported', () {
      expect(() => parseMagnet('magnet:?xt=urn:btmh:1220${'a' * 64}'),
          throwsA(isA<UnsupportedError>()));
    });

    test('ignores alternate sources and returns only explicit trackers', () {
      final input = parseMagnet('$_magnet&dn=Sample+files&tr='
          'https%3A%2F%2Ftracker.example%2Fannounce&ws=https%3A%2F%2Fweb.example'
          '&xs=https%3A%2F%2Fother.example&x.pe=192.0.2.1%3A9');
      expect(input.displayName, 'Sample files');
      expect(input.trackers, [Uri.parse('https://tracker.example/announce')]);
    });

    for (final tracker in ['file:/tmp/announce', 'https://user@tracker.example',
      'udp://tracker.example', 'https://tracker.example:0']) {
      test('rejects denied tracker: $tracker', () {
        expect(() => parseMagnet('$_magnet&tr=${Uri.encodeComponent(tracker)}'),
            throwsFormatException);
      });
    }

    test('limits magnet by UTF-8 bytes, not string length', () {
      final prefix = '$_magnet&dn=';
      final room = 16384 - prefix.length;
      final exact = '$prefix${'é' * (room ~/ 2)}${'x' * (room % 2)}';
      expect(parseMagnet(exact).infoHash, _hash);
      expect(() => parseMagnet('${exact}a'), throwsFormatException);
    });

    test('limits the explicit tracker count', () {
      final magnet = '$_magnet${'&tr=https://tracker.example' * 32}';
      expect(parseMagnet(magnet).trackers, hasLength(1));
      expect(() => parseMagnet('$magnet&tr=https://tracker.example'),
          throwsFormatException);
    });
  });

  group('metainfo', () {
    test('hashes the exact info slice and owns immutable metainfo', () {
      final bytes = _raw(); // Deliberately not sorted by key.
      final meta = parseMetainfo(bytes, expectedInfoHash: _rawHash);
      bytes[0] = 0;
      expect(meta.infoHash, _rawHash);
      expect(meta.bytes, _raw());
      expect(() => meta.bytes[0] = 0, throwsA(isA<UnsupportedError>()));
      expect(meta.name, 'a.txt');
      expect(meta.isMultiFile, isFalse);
      expect(meta.files.single.path, ['a.txt']);
    });

    test('rejects metadata that does not match the requested hash', () {
      expect(() => parseMetainfo(_raw(), expectedInfoHash: _hash),
          throwsFormatException);
    });

    test('rejects duplicate keys including a second info dictionary', () {
      expect(() => parseMetainfo(_raw(extraInfo: '4:name5:b.txt')),
          throwsFormatException);
      final doubled = 'd${utf8.decode(_raw()).substring(1, _raw().length - 1)}'
          '4:infodee';
      expect(() => parseMetainfo(_encode(doubled)), throwsFormatException);
    });

    test('reports v2-only as unsupported', () {
      final bytes = _encode('d4:infod12:meta versioni2e9:file treedee' 'e');
      expect(() => parseMetainfo(bytes), throwsA(isA<UnsupportedError>()));
    });

    test('identifies hybrid padding without inferring it from the filename', () {
      final packed = utf8.decode(_multi([
        _file(['.pad', '4'], attr: 'p', length: 4), _file(['.pad', '7']),
      ]));
      final meta = parseMetainfo(_encode(
          '${packed.substring(0, packed.length - 2)}12:meta versioni2e'
          '9:file treedeee'));
      expect(meta.isMultiFile, isTrue);
      expect(meta.isHybrid, isTrue);
      expect(meta.files.map((file) => file.index), [0, 1]);
      expect(meta.files.map((file) => file.isPadding), [true, false]);
      expect(meta.totalLength, 5);
    });

    for (final entry in <String, Uint8List>{
      'negative length': _raw(length: '-1'),
      'integer overflow': _raw(length: '18446744073709551617'),
      'over 1 TiB': _raw(length: '1099511627777'),
      'zero piece length': _raw(pieceLength: '0'),
      'incomplete piece hash': _raw(pieces: 'x' * 19),
      'wrong piece count': _raw(length: '16385'),
      'duplicate layout': _raw(extraInfo: '5:filesle'),
    }.entries) {
      test('rejects ${entry.key}', () {
        expect(() => parseMetainfo(entry.value), throwsFormatException);
      });
    }

    test('allows an empty file without a piece hash', () {
      expect(parseMetainfo(_raw(length: '0', pieces: '')).totalLength, 0);
    });

    for (final segment in ['..', '.', '', '/root', 'a/b', r'a\b', 'C:drive',
      'NUL.txt', 'com¹ .log', 'a:stream', 'a.', 'a ', 'a\x00b', 'a\x7fb']) {
      test('rejects unsafe components (${segment.codeUnits}) in all files', () {
        expect(() => parseMetainfo(_multi([_file(['good']), _file([segment])])),
            throwsFormatException);
      });
    }

    for (final paths in [
      [['Lib', 'a'], ['lib', 'b']],
      [['a'], ['a', 'b']],
      [['a', 'b'], ['a']],
      [['a'], ['a']],
    ]) {
      test('rejects ambiguous output layout $paths', () {
        expect(() => parseMetainfo(_multi(paths.map(_file).toList())),
            throwsFormatException);
      });
    }

    test('rejects filesystem symlink attributes and alternate decoded paths', () {
      expect(() => parseMetainfo(_multi([_file(['good'], attr: 'l')])),
          throwsFormatException);
      expect(() => parseMetainfo(_raw(extraInfo: '10:name.utf-84:evil')),
          throwsFormatException);
    });

    test('rejects more than 4096 files', () {
      expect(() => parseMetainfo(_multi(List.generate(4097,
          (i) => _file(['$i'])))), throwsFormatException);
    });

    test('enforces maximum nesting even in an unused field', () {
      final body = utf8.decode(_raw());
      Uint8List nested(int count) => _encode('${body.substring(0, body.length - 1)}'
          '1:xl${'l' * (count - 1)}0:${'e' * count}e');
      expect(parseMetainfo(nested(63)).infoHash, _rawHash);
      expect(() => parseMetainfo(nested(64)), throwsFormatException);
    });

    test('accepts exactly 8 MiB of metainfo and rejects an additional byte', () {
      const budget = 8 * 1024 * 1024;
      final body = utf8.decode(_raw());
      final prefix = '${body.substring(0, body.length - 1)}1:x';
      Uint8List padded(int size) => _encode('$prefix${_string('x' * size)}e');
      final room = budget - prefix.length - 9;
      expect(parseMetainfo(padded(room)).infoHash, _rawHash);
      expect(() => parseMetainfo(padded(room + 1)), throwsFormatException);
    });

    test('bounds file input independently of the metainfo parser', () async {
      final directory = await Directory.systemTemp.createTemp('pdm-torrent-test');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/test.torrent');
      await file.writeAsBytes(_raw());
      expect(await readTorrentFile(file), _raw());
      final handle = await file.open(mode: FileMode.append);
      await handle.truncate(8 * 1024 * 1024 + 1);
      await handle.close();
      await expectLater(readTorrentFile(file), throwsFormatException);
    });
  });
}
