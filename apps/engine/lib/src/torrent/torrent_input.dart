import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const maxMagnetBytes = 16 * 1024;
const maxMetainfoBytes = 8 * 1024 * 1024;
const _maxTrackers = 32;
const _maxFiles = 4096;
const _maxLength = 1 << 40;
const _badInput = FormatException('Invalid torrent input');
final _hexHash = RegExp(r'^[0-9a-f]{40}$', caseSensitive: false);
final _base32Hash = RegExp(r'^[a-z2-7]{32}$', caseSensitive: false);
final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
final _unsafePath = RegExp(r'[<>:"/\\|?*]');
final _deviceName = RegExp(
    r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(COM|LPT)[0-9¹²³])$');

final class MagnetInput {
  const MagnetInput._(this.infoHash, this.trackers, this.displayName);

  final String infoHash;
  final List<Uri> trackers;
  final String displayName;
}

final class TorrentFile {
  const TorrentFile._(this.index, this.path, this.length, this.isPadding);

  final int index;
  final List<String> path;
  final int length;
  final bool isPadding;
}

final class TorrentMetadata {
  const TorrentMetadata._({
    required this.bytes,
    required this.infoBytes,
    required this.infoHash,
    required this.name,
    required this.files,
    required this.trackers,
    required this.isPrivate,
    required this.isMultiFile,
    required this.isHybrid,
    required this.totalLength,
    required this.pieceLength,
    required this.pieceHashes,
  });

  final Uint8List bytes;
  final Uint8List infoBytes;
  final String infoHash;
  final String name;
  final List<TorrentFile> files;
  final List<Uri> trackers;
  final bool isPrivate;
  final bool isMultiFile;
  final bool isHybrid;
  final int totalLength;
  final int pieceLength;
  final Uint8List pieceHashes;
}

MagnetInput parseMagnet(String uri) {
  if (uri.length > maxMagnetBytes || utf8.encode(uri).length > maxMagnetBytes ||
      _control.hasMatch(uri)) {
    throw _badInput;
  }
  try {
    final magnet = Uri.parse(uri);
    if (magnet.scheme != 'magnet' || magnet.hasAuthority ||
        magnet.path.isNotEmpty || magnet.hasFragment) {
      throw _badInput;
    }
    final parameters = magnet.queryParametersAll;
    String? hash;
    var hasV2 = false;
    for (final topic in parameters['xt'] ?? const <String>[]) {
      final lower = topic.toLowerCase();
      if (lower.startsWith('urn:btmh:')) hasV2 = true;
      if (!lower.startsWith('urn:btih:')) continue;
      final current = _normalizeHash(lower.substring(9));
      if (hash != null && hash != current) throw _badInput;
      hash = current;
    }
    if (hash == null) {
      if (hasV2) throw UnsupportedError('BitTorrent v2-only is not supported');
      throw _badInput;
    }
    final label = (parameters['dn']?.first ?? '').replaceAll(_control, '').trim();
    return MagnetInput._(
      hash,
      _parseTrackers(parameters['tr'] ?? const []),
      label.isEmpty ? 'Magnet download' : String.fromCharCodes(label.runes.take(160)),
    );
  } on FormatException {
    throw _badInput;
  } on ArgumentError {
    throw _badInput;
  }
}

String _normalizeHash(String value) {
  if (_hexHash.hasMatch(value)) return value.toLowerCase();
  if (!_base32Hash.hasMatch(value)) throw _badInput;
  const alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
  var bits = 0;
  var buffer = 0;
  final result = StringBuffer();
  for (final char in value.toLowerCase().split('')) {
    buffer = (buffer << 5) | alphabet.indexOf(char);
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      result.write((buffer >> bits).toRadixString(16).padLeft(2, '0'));
      buffer &= (1 << bits) - 1;
    }
  }
  return result.toString();
}

List<Uri> _parseTrackers(List<String> values) {
  if (values.length > _maxTrackers) throw _badInput;
  final trackers = <Uri>{};
  for (final value in values) {
    final uri = Uri.parse(value);
    if (_control.hasMatch(value) ||
        !const {'http', 'https', 'udp'}.contains(uri.scheme) ||
        !uri.hasAuthority || uri.host.isEmpty || uri.authority.contains('@') ||
        uri.hasFragment || uri.port < 1 || uri.port > 65535) {
      throw _badInput;
    }
    trackers.add(uri);
  }
  return List.unmodifiable(trackers);
}

Future<Uint8List> readTorrentFile(File file) async {
  final handle = await file.open();
  try {
    final bytes = BytesBuilder(copy: false);
    while (bytes.length <= maxMetainfoBytes) {
      final remaining = maxMetainfoBytes + 1 - bytes.length;
      final part = await handle.read(remaining < 65536 ? remaining : 65536);
      if (part.isEmpty) return bytes.takeBytes();
      bytes.add(part);
    }
    throw _badInput;
  } finally {
    await handle.close();
  }
}

TorrentMetadata parseMetainfo(Uint8List bytes, {String? expectedInfoHash}) {
  if (bytes.isEmpty || bytes.length > maxMetainfoBytes) throw _badInput;
  try {
    return _parseMetainfo(bytes, expectedInfoHash);
  } on FormatException {
    throw _badInput;
  } on ArgumentError {
    throw _badInput;
  }
}

TorrentMetadata _parseMetainfo(Uint8List source, String? expectedInfoHash) {
  final bytes = Uint8List.fromList(source).asUnmodifiableView();
  final reader = _BencodeReader(bytes);
  final root = reader.read();
  if (root is! Map<String, Object> || reader.offset != bytes.length) throw _badInput;
  final info = root['info'];
  if (info is! Map<String, Object>) throw _badInput;
  final infoBytes = Uint8List.sublistView(bytes, reader.infoStart, reader.infoEnd)
      .asUnmodifiableView();
  final infoHash = sha1.convert(infoBytes).toString();
  if (expectedInfoHash != null && expectedInfoHash != infoHash) throw _badInput;
  final version = info['meta version'];
  if ((version == 2 && !info.containsKey('pieces')) ||
      (version != null && version != 2)) {
    throw UnsupportedError('Unsupported BitTorrent metainfo version');
  }
  final name = _pathPart(info['name']);
  if (info.containsKey('name.utf-8') && _pathPart(info['name.utf-8']) != name) {
    throw _badInput;
  }
  final private = info['private'];
  if (private != null && private != 0 && private != 1) throw _badInput;

  final files = <TorrentFile>[];
  final multiFile = info.containsKey('files');
  final paths = _LayoutNode('');
  var total = 0;
  void addFile(List<String> path, Map<String, Object> entry) {
    final length = entry['length'];
    if (length is! int || length < 0 || length > _maxLength - total) {
      throw _badInput;
    }
    final attr = entry.containsKey('attr') ? _text(entry['attr']) : '';
    if (attr.contains('l') || entry.containsKey('symlink path')) throw _badInput;
    final padding = attr.contains('p');
    if (!multiFile && padding) throw _badInput;
    paths.add(path);
    files.add(TorrentFile._(files.length, List.unmodifiable(path), length, padding));
    total += length;
  }

  if (multiFile) {
    final entries = info['files'];
    if (info.containsKey('length') || entries is! List<Object> ||
        entries.isEmpty || entries.length > _maxFiles) {
      throw _badInput;
    }
    for (final entry in entries) {
      if (entry is! Map<String, Object>) throw _badInput;
      final path = _path(entry['path']);
      if (entry.containsKey('path.utf-8') &&
          !_samePath(path, _path(entry['path.utf-8']))) {
        throw _badInput;
      }
      addFile(path, entry);
    }
    if (files.every((file) => file.isPadding)) throw _badInput;
  } else {
    addFile([name], info);
  }

  final pieceLength = info['piece length'];
  final hashes = info['pieces'];
  if (pieceLength is! int || pieceLength < 1 || pieceLength > _maxLength ||
      hashes is! Uint8List) {
    throw _badInput;
  }
  final pieceCount = total == 0 ? 0 : 1 + (total - 1) ~/ pieceLength;
  if (hashes.length % 20 != 0 || hashes.length ~/ 20 != pieceCount) throw _badInput;
  final trackers = <String>[];
  final announce = root['announce'];
  final tiers = root['announce-list'];
  if (tiers != null) {
    if (tiers is! List<Object>) throw _badInput;
    for (final tier in tiers) {
      if (tier is! List<Object>) throw _badInput;
      for (final url in tier) {
        if (trackers.length >= _maxTrackers) throw _badInput;
        trackers.add(_text(url));
      }
    }
  }
  if (announce != null) {
    final primary = _text(announce);
    if (!trackers.contains(primary)) trackers.add(primary);
  }
  return TorrentMetadata._(
    bytes: bytes,
    infoBytes: infoBytes,
    infoHash: infoHash,
    name: name,
    files: List.unmodifiable(files),
    trackers: _parseTrackers(trackers),
    isPrivate: private == 1,
    isMultiFile: multiFile,
    isHybrid: version == 2,
    totalLength: total,
    pieceLength: pieceLength,
    pieceHashes: hashes.asUnmodifiableView(),
  );
}

String _text(Object? value) {
  if (value is! Uint8List) throw _badInput;
  return utf8.decode(value);
}

String _pathPart(Object? value) {
  if (value is! Uint8List || value.isEmpty || value.length > 255) throw _badInput;
  final part = _text(value);
  if (!_isSafePathPart(part)) throw _badInput;
  return part;
}

bool isSafeTorrentName(String name) => name.isNotEmpty && name.length <= 255 &&
    utf8.encode(name).length <= 255 && _isSafePathPart(name);

bool _isSafePathPart(String part) => !(_control.hasMatch(part) || _unsafePath.hasMatch(part) ||
    part.endsWith('.') || part.endsWith(' ') ||
    _deviceName.hasMatch(part.split('.').first.trimRight().toUpperCase()));

List<String> _path(Object? value) {
  if (value is! List<Object> || value.isEmpty || value.length > 64) throw _badInput;
  return value.map(_pathPart).toList();
}

bool _samePath(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

final class _LayoutNode {
  _LayoutNode(this.name);

  final String name;
  final children = <String, _LayoutNode>{};
  bool isFile = false;

  void add(List<String> path) {
    var node = this;
    for (final segment in path) {
      if (node.isFile) throw _badInput;
      node = node.children.putIfAbsent(segment.toUpperCase(), () => _LayoutNode(segment));
      if (node.name != segment) throw _badInput;
    }
    if (node.isFile || node.children.isNotEmpty) throw _badInput;
    node.isFile = true;
  }
}

// Preserve original string slices (including binary keys) and only decode
// fields used by PDM. Bound node count as well as byte length and nesting.
final class _BencodeReader {
  _BencodeReader(this.bytes);

  final Uint8List bytes;
  int offset = 0;
  int infoStart = 0;
  int infoEnd = 0;
  int _nodes = 0;

  int get _next {
    if (offset >= bytes.length) throw _badInput;
    return bytes[offset];
  }

  Object read([int depth = 0]) {
    if (++_nodes > 262144) throw _badInput;
    switch (_next) {
      case 0x64: // d
        if (depth >= 64) throw _badInput;
        offset++;
        final result = <String, Object>{};
        while (_next != 0x65) {
          if (++_nodes > 262144) throw _badInput;
          final key = latin1.decode(_readBytes());
          if (result.containsKey(key)) throw _badInput;
          final start = offset;
          result[key] = read(depth + 1);
          if (depth == 0 && key == 'info') {
            infoStart = start;
            infoEnd = offset;
          }
        }
        offset++;
        return result;
      case 0x6c: // l
        if (depth >= 64) throw _badInput;
        offset++;
        final result = <Object>[];
        while (_next != 0x65) {
          result.add(read(depth + 1));
        }
        offset++;
        return result;
      case 0x69: // i
        offset++;
        final start = offset;
        final negative = _next == 0x2d;
        if (negative) offset++;
        final digits = offset;
        while (_isDigit(_next)) {
          offset++;
          if (offset - digits > 19) throw _badInput;
        }
        if (_next != 0x65 || offset == digits ||
            (bytes[digits] == 0x30 && (negative || offset - digits > 1))) {
          throw _badInput;
        }
        final value = int.tryParse(ascii.decode(bytes.sublist(start, offset)));
        if (value == null) throw _badInput;
        offset++;
        return value;
      default:
        return _readBytes();
    }
  }

  Uint8List _readBytes() {
    final start = offset;
    var length = 0;
    while (_isDigit(_next)) {
      length = length * 10 + _next - 0x30;
      offset++;
      if (length > bytes.length ||
          (offset - start > 1 && bytes[start] == 0x30)) {
        throw _badInput;
      }
    }
    if (_next != 0x3a || start == offset || length > bytes.length - offset - 1) {
      throw _badInput;
    }
    offset++;
    final value = Uint8List.sublistView(bytes, offset, offset + length);
    offset += length;
    return value;
  }

  bool _isDigit(int byte) => byte >= 0x30 && byte <= 0x39;
}
