import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:download_storage/download_storage.dart';
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:path/path.dart' as p;

import 'torrent_backend.dart';
import 'torrent_input.dart';

final class DTorrentTransfer implements TorrentTransfer {
  DTorrentTransfer(this._metadata, Directory workspace, String workspaceIdentity,
      Set<int> selected, this._newTransport)
      : _storage = _PieceStorage(_metadata, workspace, workspaceIdentity, Set.of(selected)) {
    // The managed transport holds one full piece in memory at a time.
    if (_metadata.pieceLength > 16 * 1024 * 1024) {
      throw UnsupportedError('Torrent pieces exceed the transfer size limit');
    }
    if (selected.isEmpty || selected.any((index) => index < 0 ||
        index >= _metadata.files.length || _metadata.files[index].isPadding)) {
      throw ArgumentError('Invalid torrent file selection');
    }
    // A caller can stop before observing this future. Do not leak an unhandled error.
    unawaited(_complete.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
  }

  final TorrentMetadata _metadata;
  final _PieceStorage _storage;
  final ManagedPieceTransfer Function(Uint8List infoHash, int pieceCount) _newTransport;
  final _complete = Completer<void>();
  // Deliver a verified piece before requesting the next one. A subscriber may
  // synchronously fence the session by requesting pause at that boundary.
  final _progress = StreamController<TorrentProgress>.broadcast(sync: true);
  final _elapsed = Stopwatch();
  Future<void>? _starting;
  Future<void>? _running;
  Future<void>? _stopping;
  ManagedPieceTransfer? _transport;
  bool _stopped = false;
  int _selectedBytes = 0;
  int _networkBytes = 0;

  @override
  Stream<TorrentProgress> get progress => _progress.stream;

  @override
  Future<void> get selectedComplete => _complete.future;

  @override
  Future<void> start() {
    if (_starting != null || _stopped) throw StateError('Torrent transfer already used');
    return _starting = _start();
  }

  Future<void> _start() async {
    try {
      await _storage.prepare();
      final missing = SplayTreeSet<int>();
      for (final index in _storage.selectedPieces) {
        if (_stopped) return;
        if (await _storage.isVerified(index)) {
          _selectedBytes += _storage.selectedBytes(index);
        } else {
          missing.add(index);
        }
      }
      if (_stopped) return;
      _emitProgress();
      if (_stopped) return;
      if (missing.isEmpty) {
        _complete.complete();
        return;
      }
      _elapsed.start();
      final transport = _transport = _newTransport(
        Uint8List.fromList(sha1.convert(_metadata.infoBytes).bytes), _storage.pieceCount,
      );
      _running = _run(transport, missing);
    } on Object {
      final failure = StateError('Torrent staging is unavailable');
      if (!_complete.isCompleted) _complete.completeError(failure);
      throw failure;
    }
  }

  Future<void> _run(ManagedPieceTransfer transport, SplayTreeSet<int> missing) async {
    Object? failure;
    try {
      await transport.run(missing, pieceSize: _storage.pieceSize,
        left: () => _metadata.totalLength - _selectedBytes,
        accept: (index, bytes) async {
          if (_stopped || !_storage.matches(index, bytes)) return false;
          await _storage.save(index, bytes);
          _networkBytes += bytes.length;
          _selectedBytes += _storage.selectedBytes(index);
          if (!_stopped) _emitProgress();
          return true;
        },
      );
    } on Object {
      failure = StateError('Torrent payload unavailable');
    } finally {
      try {
        await transport.stop();
      } on Object {
        failure ??= StateError('Torrent transport did not close');
      }
      if (!_stopped) {
        if (failure == null && missing.isEmpty) {
          _complete.complete();
        } else {
          _complete.completeError(failure ?? StateError('Incomplete torrent selection'));
        }
      }
    }
  }

  void _emitProgress() {
    final micros = _elapsed.elapsedMicroseconds;
    _progress.add(TorrentProgress(verifiedSelectedBytes: _selectedBytes,
      bytesPerSecond: micros == 0 ? 0 : _networkBytes * 1000000 / micros));
  }

  @override
  Future<void> stop({required bool checkpoint}) => _stopping ??= _stop();

  Future<void> _stop() async {
    _stopped = true;
    try {
      // Each accepted piece is flushed before progress is emitted. The engine
      // owns the workspace and deletes it separately when discarding a job.
      await _transport?.stop();
    } finally {
      try {
        await _starting;
      } on Object {
        // The caller of start owns the error.
      }
      try {
        await _running;
      } finally {
        _storage.close();
        if (!_complete.isCompleted) _complete.completeError(StateError('Torrent transfer stopped'));
        unawaited(_progress.close());
      }
    }
  }
}

/// v1 byte layout is taken only from validated metainfo, including on resume.
/// Store selected file ranges in payload/ and keep only unselected bytes shared
/// with selected pieces in boundary/. Padding contributes virtual zeroes.
final class _PieceStorage {
  _PieceStorage(this.metadata, Directory workspace, this._identity, this.selected)
      : _workspacePath = workspace.absolute.path {
    var offset = 0;
    for (final file in metadata.files) {
      if (file.length != 0) _files.add(_FileRange(file, offset));
      offset += file.length;
    }
  }

  final TorrentMetadata metadata;
  final Set<int> selected;
  final String _workspacePath;
  final String _identity;
  final _files = <_FileRange>[];
  AnchoredDirectory? _root;

  void close() {
    _root?.close();
    _root = null;
  }

  int get pieceCount => metadata.pieceHashes.length ~/ 20;

  Iterable<int> get selectedPieces sync* {
    var last = -1;
    for (final range in _files) {
      if (!selected.contains(range.file.index)) continue;
      final end = (range.end - 1) ~/ metadata.pieceLength;
      for (var index = max(last + 1, range.start ~/ metadata.pieceLength); index <= end; index++) {
        yield index;
      }
      last = end;
    }
  }

  Future<void> prepare() async {
    final root = _root = AnchoredDirectory.open(_workspacePath);
    try {
      if (root.identity != _identity) throw StateError('Torrent workspace changed');
      for (final file in metadata.files) {
        if (!selected.contains(file.index)) continue;
        final handle = _openFile(_filePath(file), update: file.length == 0);
        if (handle == null) continue;
        try {
          if (await handle.length() > file.length) {
            throw StateError('Staged file exceeds metainfo size');
          }
        } finally {
          await handle.close();
        }
      }
    } on Object {
      close();
      rethrow;
    }
  }

  List<String> _filePath(TorrentFile file) => [
    'payload', if (metadata.isMultiFile) metadata.name, ...file.path,
  ];

  int pieceSize(int index) => min(metadata.pieceLength,
      metadata.totalLength - index * metadata.pieceLength);

  int selectedBytes(int index) => _slices(index)
      .where((slice) => selected.contains(slice.file.index))
      .fold(0, (total, slice) => total + slice.length);

  Iterable<_Slice> _slices(int index) sync* {
    final begin = index * metadata.pieceLength;
    final end = begin + pieceSize(index);
    var lower = 0;
    var upper = _files.length;
    while (lower < upper) {
      final middle = (lower + upper) ~/ 2;
      if (_files[middle].end <= begin) {
        lower = middle + 1;
      } else {
        upper = middle;
      }
    }
    for (var i = lower; i < _files.length && _files[i].start < end; i++) {
      final range = _files[i];
      final start = max(begin, range.start);
      yield _Slice(range.file, start - range.start, start - begin, min(end, range.end) - start);
    }
  }

  bool matches(int index, Uint8List bytes) {
    if (bytes.length != pieceSize(index)) return false;
    final actual = sha1.convert(bytes).bytes;
    final start = index * 20;
    for (var i = 0; i < actual.length; i++) {
      if (metadata.pieceHashes[start + i] != actual[i]) return false;
    }
    for (final slice in _slices(index)) {
      if (!slice.file.isPadding) continue;
      for (var i = slice.pieceOffset; i < slice.pieceOffset + slice.length; i++) {
        if (bytes[i] != 0) return false;
      }
    }
    return true;
  }

  Future<bool> isVerified(int index) async {
    final bytes = Uint8List(pieceSize(index));
    var boundaryOffset = 0;
    for (final slice in _slices(index)) {
      if (slice.file.isPadding) continue;
      final isSelected = selected.contains(slice.file.index);
      final path = isSelected ? _filePath(slice.file) : ['boundary', '$index'];
      final offset = isSelected ? slice.fileOffset : boundaryOffset;
      final handle = _openFile(path);
      if (handle == null) return false;
      try {
        await handle.setPosition(offset);
        var read = 0;
        while (read < slice.length) {
          final count = await handle.readInto(bytes,
            slice.pieceOffset + read, slice.pieceOffset + slice.length);
          if (count == 0) return false;
          read += count;
        }
      } finally {
        await handle.close();
      }
      if (!isSelected) boundaryOffset += slice.length;
    }
    return matches(index, bytes);
  }

  Future<void> save(int index, Uint8List bytes) async {
    var boundaryOffset = 0;
    for (final slice in _slices(index)) {
      if (slice.file.isPadding) continue;
      final isSelected = selected.contains(slice.file.index);
      final path = isSelected ? _filePath(slice.file) : ['boundary', '$index'];
      final offset = isSelected ? slice.fileOffset : boundaryOffset;
      final handle = _openFile(path, update: true)!;
      try {
        await handle.setPosition(offset);
        await handle.writeFrom(bytes, slice.pieceOffset, slice.pieceOffset + slice.length);
        await handle.flush();
      } finally {
        await handle.close();
      }
      if (!isSelected) boundaryOffset += slice.length;
    }
  }

  RandomAccessFile? _openFile(List<String> parts, {bool update = false}) {
    final root = _root ?? (throw StateError('Torrent workspace is closed'));
    var parent = root;
    try {
      for (final part in parts.take(parts.length - 1)) {
        final exists = FileSystemEntity.typeSync(p.join(parent.path, part),
          followLinks: false) != FileSystemEntityType.notFound;
        if (!exists && !update) return null;
        final child = exists ? parent.openChild(part) : parent.createChild(part);
        if (!identical(parent, root)) parent.close();
        parent = child;
      }
      final name = parts.last;
      final exists = FileSystemEntity.typeSync(p.join(parent.path, name),
        followLinks: false) != FileSystemEntityType.notFound;
      if (!exists) return update ? parent.createFileForWrite(name) : null;
      return update ? parent.openFileForUpdate(name) : parent.openFileForRead(name);
    } finally {
      if (!identical(parent, root)) parent.close();
    }
  }
}

final class _FileRange {
  const _FileRange(this.file, this.start);
  final TorrentFile file;
  final int start;
  int get end => start + file.length;
}

final class _Slice {
  const _Slice(this.file, this.fileOffset, this.pieceOffset, this.length);
  final TorrentFile file;
  final int fileOffset;
  final int pieceOffset;
  final int length;
}
