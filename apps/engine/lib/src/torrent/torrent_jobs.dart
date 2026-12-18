import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:path/path.dart' as p;

import 'dtorrent_backend.dart';
import 'torrent_backend.dart';
import 'torrent_input.dart';
import 'torrent_workspace.dart';

/// Owns the foreground draft and the single FIFO slot, independently of HTTP.
final class TorrentJobs {
  TorrentJobs(this._store, this._backend, this._snapshot, this._emit);

  final DownloadStore _store;
  final TorrentBackend _backend;
  final DownloadInfo Function(DownloadRecord) _snapshot;
  final void Function(DownloadEvent) _emit;
  final _queue = <String>{};
  final _commands = <String, Future<void>>{};
  final _random = Random.secure();
  ({String id, TorrentMetadata metadata})? _draft;
  _Lookup? _lookup;
  _Run? _active;
  bool _closing = false;
  String? _undrainedId;

  Future<TorrentDraft> prepareMagnet(String magnet, {required Future<void> cancelled}) async {
    _checkForeground();
    final input = _parse(() => parseMagnet(magnet));
    final lookup = _lookup = _Lookup();
    void Function()? cancel = lookup.cancel;
    unawaited(cancelled.then<void>((_) => cancel?.call(),
      onError: (Object _, StackTrace _) => cancel?.call()));
    try {
      final metadata = await _backend.resolveMagnet(input, cancelled: lookup.cancelled.future);
      if (lookup.cancelled.isCompleted || _closing) throw _lookupCancelled;
      return _setDraft(metadata);
    } on TorrentLookupFailure catch (error) {
      if (lookup.cancelled.isCompleted || _closing) throw _lookupCancelled;
      throw switch (error.reason) {
        TorrentLookupFailureReason.cancelled => _lookupCancelled,
        TorrentLookupFailureReason.timedOut => const DownloadError(
          'torrent-lookup-timeout', 'Torrent metadata lookup timed out.'),
        TorrentLookupFailureReason.privateMetadataRequiresFile => const DownloadError(
          'torrent-private-file-required', 'Open the original .torrent file for this private torrent.'),
        TorrentLookupFailureReason.unavailable => _lookupUnavailable,
      };
    } on Object {
      if (lookup.cancelled.isCompleted || _closing) throw _lookupCancelled;
      throw _lookupUnavailable;
    } finally {
      cancel = null;
      _lookup = null;
      lookup.done.complete();
    }
  }

  Future<TorrentDraft> prepareTorrentFile(Uint8List bytes) async {
    _checkForeground();
    return _setDraft(_parse(() => parseMetainfo(bytes)));
  }

  void _checkForeground() {
    if (_closing || _lookup != null) {
      throw const DownloadError('torrent-busy', 'Torrent preparation is not available right now.');
    }
  }

  static T _parse<T>(T Function() read) {
    try {
      return read();
    } on UnsupportedError {
      throw const DownloadError('torrent-unsupported', 'This torrent is not supported.');
    } on FormatException {
      throw const DownloadError('torrent-invalid', 'The torrent input is invalid.');
    }
  }

  TorrentDraft _setDraft(TorrentMetadata metadata) {
    final id = _id('draft');
    _draft = (id: id, metadata: metadata);
    return TorrentDraft(id: id, name: metadata.name, isMultiFile: metadata.isMultiFile,
      files: metadata.files.where((file) => !file.isPadding).map((file) => TorrentDraftFile(
        index: file.index, path: file.path.join('/'), length: file.length,
      )),
    );
  }

  Future<void> discardDraft(String id) async {
    if (_draft?.id == id) _draft = null;
  }

  Future<DownloadInfo> create({required String draftId, required Set<int> selected,
      required String directory}) async {
    _checkForeground();
    final draft = _draft;
    if (draft == null || draft.id != draftId) {
      throw const DownloadError('torrent-draft-expired', 'Prepare the torrent file list again.');
    }
    final metadata = draft.metadata;
    final selection = Set<int>.of(selected);
    final total = _selectedSize(metadata, selection);
    final parent = _destinationDirectory(directory);
    final id = _id('torrent');
    final record = DownloadRecord(id: id, url: '', fileName: metadata.name,
      directory: parent.path, totalBytes: total, maxConnections: 1);
    TorrentWorkspace? workspace;
    try {
      workspace = TorrentWorkspace.create(parent, store: _store, downloadId: id);
      _store.saveTorrent(record, TorrentRecord(
        downloadId: id, infoHash: metadata.infoHash, metainfo: metadata.bytes,
        selectedIndices: selection, workspacePath: workspace.directory.path,
        workspaceIdentity: workspace.identity, outputIsDirectory: metadata.isMultiFile,
      ));
    } on DuplicateLiveTorrent {
      workspace?.discardUncommitted();
      throw _duplicate;
    } on Object {
      workspace?.discardUncommitted();
      throw const DownloadError('torrent-create-failed', 'Could not create torrent staging or save the job.');
    }
    _draft = null;
    _enqueue(record);
    return _snapshot(record);
  }

  static int _selectedSize(TorrentMetadata metadata, Set<int> selected) {
    if (selected.isEmpty || selected.any((i) => i < 0 || i >= metadata.files.length ||
        metadata.files[i].isPadding)) {
      throw const DownloadError('torrent-selection-invalid', 'Select at least one valid torrent file.');
    }
    return selected.fold(0, (total, i) => total + metadata.files[i].length);
  }

  static Directory _destinationDirectory(String directory) {
    if (directory.trim().isEmpty || directory.contains('\u0000') ||
        p.split(directory).contains('..')) {
      throw const DownloadError('torrent-destination-invalid', 'Choose a valid torrent download directory.');
    }
    return Directory(p.normalize(p.absolute(directory)));
  }

  void recover() {
    for (final record in _store.listNonTerminal()) {
      if (record.status == DownloadStatus.paused ||
          _store.torrentOutputIsDirectory(record.id) == null) {
        continue;
      }
      final queued = _withoutError(record, DownloadStatus.queued);
      _store.upsertDownload(queued);
      _enqueue(queued);
    }
  }

  void _enqueue(DownloadRecord record) {
    _queue.add(record.id);
    _state(record.id, DownloadStatus.queued);
    scheduleMicrotask(_pump);
  }

  void _pump() {
    if (_closing || _undrainedId != null || _active != null || _queue.isEmpty) return;
    final id = _queue.first;
    if (_commands.containsKey(id)) return;
    _queue.remove(id);
    final record = _store.getDownload(id);
    if (record == null || record.status != DownloadStatus.queued) {
      scheduleMicrotask(_pump);
      return;
    }
    final run = _active = _Run(id);
    unawaited(_run(run, record));
  }

  Future<void> _run(_Run run, DownloadRecord record) async {
    var failure = _stateInvalid;
    DownloadError? runError;
    TorrentWorkspace? publicationWorkspace;
    try {
      final torrent = _store.getTorrent(record.id)!;
      final metadata = parseMetainfo(torrent.metainfo, expectedInfoHash: torrent.infoHash);
      final total = _selectedSize(metadata, torrent.selectedIndices);
      if (metadata.isMultiFile != torrent.outputIsDirectory) throw _stateInvalid;
      final workspace = TorrentWorkspace.reopen(_store, torrent);
      if (await workspace.recoverPublication()) {
        _complete(record, torrent.publication!.destination, total, workspace);
        return;
      }
      if (run.interrupted) return;
      failure = _transferFailed;
      final transfer = run.transfer = _backend.prepareTransfer(metadata,
        workspace: workspace.directory, workspaceIdentity: workspace.identity,
        selected: torrent.selectedIndices,
      );
      // Observe completion before start, even if start itself later fails.
      final completion = transfer.selectedComplete.then((_) => true,
        onError: (Object _, StackTrace _) => false);
      run.progress = transfer.progress.listen(
        (progress) => _progress(run, total, progress),
        onError: (Object _, StackTrace _) {},
      );
      _store.upsertDownload(record.copyWith(status: DownloadStatus.downloading, totalBytes: total));
      _state(run.id, DownloadStatus.downloading);
      await transfer.start();
      final verified = await Future.any([completion, run.interrupt.future.then((_) => false)]);
      if (run.interrupted) return;
      if (!verified) throw _transferFailed;
      await run.stop(checkpoint: true);
      if (run.interrupted) return;
      failure = _publicationFailed;
      publicationWorkspace = workspace;
      final prepared = await workspace.prepareOutput(metadata, torrent.selectedIndices,
        publicationParent: p.equals(p.dirname(workspace.directory.path), record.directory)
          ? null : Directory(record.directory));
      if (run.interrupted) return;
      await workspace.publish(prepared, record.destinationPath);
      publicationWorkspace = null;
      // Publication won once the no-replace rename succeeded. A later stop
      // waits for this commit rather than leaving a published file untracked.
      _complete(record, record.destinationPath, total, workspace);
    } on Object catch (error) {
      runError = failure == _publicationFailed && error is DownloadError &&
        error.code == 'file-exists' ? _destinationTaken : failure;
    } finally {
      try {
        await run.stop(checkpoint: true);
      } on Object {
        // A failed drain cannot authorize staging cleanup or slot reuse.
        _undrainedId = run.id;
        runError = _transferFailed;
      }
      try {
        if (runError != null || run.interrupted) {
          publicationWorkspace?.discardOutputCopy();
        }
        if (runError != null && (!run.interrupted || _undrainedId == run.id)) {
          _fail(run.id, runError);
        }
      } finally {
        _active = null;
        run.done.complete();
        scheduleMicrotask(_pump);
      }
    }
  }

  void _progress(_Run run, int total, TorrentProgress progress) {
    if (run.interrupted || !identical(run, _active)) return;
    final current = _store.getDownload(run.id);
    if (current?.status != DownloadStatus.downloading) return;
    final bytes = progress.verifiedSelectedBytes.clamp(0, total);
    _store.upsertDownload(current!.copyWith(downloadedBytes: bytes));
    final speed = progress.bytesPerSecond;
    _emit(DownloadEvent.progress(downloadId: run.id, downloadedBytes: bytes,
      totalBytes: total, bytesPerSecond: speed.isFinite && speed > 0 ? speed.round() : 0));
  }

  void _complete(DownloadRecord record, String destination, int total, TorrentWorkspace workspace) {
    final current = _store.getDownload(record.id)!;
    _store.upsertDownload(_withoutError(current, DownloadStatus.completed,
      directory: p.dirname(destination), name: p.basename(destination), bytes: total, total: total));
    _emit(DownloadEvent.completed(downloadId: record.id, filePath: destination));
    workspace.discard();
  }

  void _fail(String id, DownloadError error) {
    final current = _store.getDownload(id);
    if (current == null || current.status == DownloadStatus.completed) return;
    _store.upsertDownload(current.copyWith(status: DownloadStatus.failed,
      errorCode: error.code, errorMessage: error.message));
    _emit(DownloadEvent.failed(downloadId: id, code: error.code, message: error.message));
  }

  void _state(String id, DownloadStatus status) =>
      _emit(DownloadEvent.stateChanged(downloadId: id, status: status));

  // Stop requests fence the active worker before their first await. Commands
  // for one row still commit in call order, and the pump skips busy rows.
  Future<void> _command(String id, Future<void> Function() action) {
    final previous = _commands[id];
    late final Future<void> command;
    command = Future<void>.microtask(() async {
      try {
        if (previous != null) {
          try { await previous; } on Object { /* The first caller owns its error. */ }
        }
        await action();
      } finally {
        if (identical(_commands[id], command)) _commands.remove(id);
        scheduleMicrotask(_pump);
      }
    });
    _commands[id] = command;
    return command;
  }

  Future<void> pause(String id) => _halt(id, DownloadStatus.paused);
  Future<void> cancel(String id) => _halt(id, DownloadStatus.cancelled);
  Future<void> remove(String id) => _halt(id, null);

  Future<void> _halt(String id, DownloadStatus? status) {
    final run = _active?.id == id ? _active : null;
    run?.fence();
    return _command(id, () async {
      if (run != null) {
        try {
          await run.stop(checkpoint: status == DownloadStatus.paused);
        } on Object {
          throw _transferFailed;
        } finally {
          await run.done.future;
        }
      }
      if (_undrainedId == id) throw _transferFailed;
      final current = _store.getDownload(id);
      if (current == null) return;
      if (status == DownloadStatus.paused && current.status != DownloadStatus.queued &&
          current.status != DownloadStatus.downloading) {
        return;
      }
      if (status == DownloadStatus.cancelled && (current.status == DownloadStatus.completed ||
          current.status == DownloadStatus.cancelled)) {
        return;
      }
      _queue.remove(id);
      if (status != DownloadStatus.paused) {
        final torrent = _store.getTorrent(id)!;
        TorrentWorkspace.discardRecorded(_store, torrent);
      }
      if (status == null) {
        _store.deleteDownload(id);
      } else {
        _store.upsertDownload(_withoutError(current, status));
        _state(id, status);
      }
    });
  }

  Future<void> resume(String id) => _command(id, () async {
    final record = _store.getDownload(id);
    if (record?.status != DownloadStatus.paused) return;
    final resumed = _withoutError(record!, DownloadStatus.queued);
    _store.upsertDownload(resumed);
    _enqueue(resumed);
  });

  Future<void> retry(String id, {String? directory, String? name}) => _command(id, () async {
    if (_undrainedId == id) throw _transferFailed;
    final record = _store.getDownload(id);
    if (record == null || record.status != DownloadStatus.failed) return;
    if (name != null && !isSafeTorrentName(name)) {
      throw const DownloadError('torrent-destination-invalid', 'Choose a valid torrent destination name.');
    }
    final queued = _withoutError(record, DownloadStatus.queued,
      directory: directory == null ? null : _destinationDirectory(directory).path, name: name);
    try {
      _store.upsertDownload(queued);
    } on DuplicateLiveTorrent {
      throw _duplicate;
    }
    _enqueue(queued);
  });

  Future<void> shutdown() async {
    _closing = true;
    _draft = null;
    final lookup = _lookup;
    lookup?.cancel();
    final run = _active;
    run?.fence();
    if (run != null) {
      try { await run.stop(checkpoint: true); } on Object { /* The run settles its error. */ }
      await run.done.future;
    }
    await lookup?.done.future;
    for (final command in _commands.values.toList()) {
      try { await command; } on Object { /* The command caller owns the error. */ }
    }
    _queue.clear();
  }

  String _id(String prefix) => '$prefix-${List.generate(16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';

  static DownloadRecord _withoutError(DownloadRecord record, DownloadStatus status,
      {String? directory, String? name, int? bytes, int? total}) => DownloadRecord(
    id: record.id, url: '', fileName: name ?? record.fileName,
    directory: directory ?? record.directory, status: status,
    downloadedBytes: bytes ?? record.downloadedBytes, totalBytes: total ?? record.totalBytes,
    maxConnections: 1, tags: record.tags, createdAt: record.createdAt,
  );
}

final class _Lookup {
  final cancelled = Completer<void>();
  final done = Completer<void>();

  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
  }
}

/// Identity is unique per run; the synchronous fence defeats late callbacks.
final class _Run {
  _Run(this.id);
  final String id;
  final done = Completer<void>();
  final interrupt = Completer<void>();
  TorrentTransfer? transfer;
  StreamSubscription<TorrentProgress>? progress;
  Future<void>? _stop;

  bool get interrupted => interrupt.isCompleted;
  void fence() {
    if (!interrupted) interrupt.complete();
  }

  Future<void> stop({required bool checkpoint}) => _stop ??= _drain(checkpoint);

  Future<void> _drain(bool checkpoint) async {
    try {
      await transfer?.stop(checkpoint: checkpoint);
    } finally {
      await progress?.cancel();
    }
  }
}

const _lookupCancelled = DownloadError('torrent-cancelled', 'Torrent metadata lookup was cancelled.');
const _lookupUnavailable = DownloadError('torrent-lookup-failed', 'Could not get torrent metadata.');
const _duplicate = DownloadError('torrent-duplicate', 'This torrent is already in the queue.');
const _stateInvalid = DownloadError('torrent-state-invalid', 'The saved torrent metadata or staging is unavailable.');
const _transferFailed = DownloadError('torrent-transfer-failed', 'Could not finish the torrent transfer.');
const _publicationFailed = DownloadError('torrent-publication-failed', 'Could not publish the selected torrent files.');
const _destinationTaken = DownloadError('torrent-destination-taken', 'The torrent destination already exists.');
