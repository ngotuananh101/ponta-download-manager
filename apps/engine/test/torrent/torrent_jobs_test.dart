import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:path/path.dart' as p;
import 'package:pdm_engine/pdm_engine.dart';
import 'package:pdm_engine/src/torrent/torrent_backend.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:pdm_engine/src/torrent/torrent_workspace.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late String dbPath;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('pdm-torrent-jobs-');
    addTearDown(() => temp.deleteSync(recursive: true));
    dbPath = p.join(temp.path, 'jobs.db');
  });

  void seed(DownloadStatus status) {
    final store = DownloadStore.open(dbPath);
    try {
      store.saveTorrent(
        DownloadRecord(
          id: 'torrent-1', url: 'magnet:?secret=passkey', fileName: 'bundle',
          directory: temp.path, status: status, downloadedBytes: 1, totalBytes: 3,
        ),
        TorrentRecord(
          downloadId: 'torrent-1', infoHash: 'a' * 40, metainfo: Uint8List(0),
          selectedIndices: {0}, workspacePath: p.join(temp.path, 'staging'),
          workspaceIdentity: 'unavailable', outputIsDirectory: true,
        ),
      );
    } finally {
      store.close();
    }
  }

  for (final status in [DownloadStatus.queued, DownloadStatus.downloading, DownloadStatus.paused]) {
    test('disabled engine keeps a ${status.name} torrent out of HTTP recovery', () async {
      seed(status);
      final engine = PdmEngine.open(databasePath: dbPath);
      addTearDown(engine.dispose);
      final row = (await engine.listDownloads()).single;
      expect(row.status, status);
      expect(row.downloadedBytes, 1);
      expect(row.sourceKind, DownloadSourceKind.torrent);
      expect(row.outputIsDirectory, isTrue);
      expect(row.url, isEmpty);
      expect(jsonEncode(row), isNot(contains('passkey')));
      expect((await engine.getSegments(row.id)), isEmpty);
    });
  }

  test('headless lifecycle commands cannot mutate a stored torrent', () async {
    seed(DownloadStatus.downloading);
    final engine = PdmEngine.open(databasePath: dbPath);
    addTearDown(engine.dispose);
    final actions = <Future<void> Function(String)>[
      engine.pauseDownload, engine.resumeDownload, engine.cancelDownload,
      engine.retryDownload, engine.deleteDownload, engine.deleteFile,
      (id) => engine.addTag(id, 'tag'),
      (id) => engine.removeTag(id, 'tag'),
    ];
    for (final action in actions) {
      await expectLater(Future.sync(() => action('torrent-1')),
        throwsA(isA<DownloadError>()));
    }
    final row = (await engine.listDownloads()).single;
    expect(row.status, DownloadStatus.downloading);
    expect(row.tags, isEmpty);
  });

  test('HTTP-only commands reject a torrent through the IPC boundary', () async {
    seed(DownloadStatus.completed);
    final engine = PdmEngine.open(databasePath: dbPath);
    addTearDown(engine.dispose);
    final output = Directory(p.join(temp.path, 'bundle'))..createSync();
    final file = File(p.join(output.path, 'selected.txt'))..writeAsStringSync('yes');
    final incoming = StreamController<List<int>>();
    final outgoing = StreamController<List<int>>();
    final serverSide = IpcChannel(incoming.stream, outgoing.sink);
    final clientSide = IpcChannel(outgoing.stream, incoming.sink);
    final server = IpcServer(engine: engine, connections: Stream.value(serverSide), token: 'test');
    addTearDown(server.close);
    final client = await IpcClient.connect(channelFactory: () async => clientSide, token: 'test');
    addTearDown(client.close);
    await expectLater(client.setPriority('torrent-1', 9), throwsA(isA<DownloadError>()));
    await expectLater(client.setDownloadBandwidthLimit('torrent-1', 1),
      throwsA(isA<DownloadError>()));
    for (final action in <Future<Object?> Function()>[
      () => engine.changeUrl('torrent-1', 'https://example.invalid/new'),
      () => engine.addMirror('torrent-1', 'https://example.invalid/mirror'),
      () => engine.renameFile('torrent-1', 'renamed'),
      () => engine.moveFile('torrent-1', temp.path),
      () => engine.checkForUpdate('torrent-1'),
      () => engine.verifyFile('torrent-1'),
      () => engine.deleteDownload('torrent-1', deleteFile: true),
    ]) {
      await expectLater(Future.sync(action), throwsA(isA<DownloadError>()));
    }
    expect((await engine.listDownloads()).single.priority, 0);
    expect(file.readAsStringSync(), 'yes');
  });

  group('torrent recovery', skip: !PdmEngine.supportsTorrents, () {
    void seedJob(String name, DownloadStatus status, {bool missing = false, bool replaced = false}) {
      final store = DownloadStore.open(dbPath);
      try {
        final metadata = parseMetainfo(_metainfo(name));
        final workspace = TorrentWorkspace.create(temp, store: store, downloadId: name);
        store.saveTorrent(
          DownloadRecord(id: name, url: '', fileName: name, directory: temp.path,
            status: status, totalBytes: 3),
          TorrentRecord(downloadId: name, infoHash: metadata.infoHash,
            metainfo: missing ? Uint8List(0) : metadata.bytes, selectedIndices: {1},
            workspacePath: workspace.directory.path, workspaceIdentity: workspace.identity,
            outputIsDirectory: true),
        );
        if (replaced) {
          workspace.directory.renameSync('${workspace.directory.path}.original');
          workspace.directory.createSync();
          File(p.join(workspace.directory.path, 'unrelated')).writeAsStringSync('keep');
        }
      } finally {
        store.close();
      }
    }

    PdmEngine restart(_Backend backend) {
      final engine = PdmEngine.open(databasePath: dbPath,
        config: const EngineConfig(enableTorrents: true), torrentBackend: backend);
      addTearDown(engine.dispose);
      addTearDown(backend.release);
      return engine;
    }

    test('paused stays paused; interrupted and queued resume from stored metadata', () async {
      seedJob('paused', DownloadStatus.paused);
      seedJob('interrupted', DownloadStatus.downloading);
      seedJob('queued', DownloadStatus.queued);
      final backend = _Backend();
      final engine = restart(backend);
      final active = await backend.transfer(0);
      expect(active.metadata.name, 'interrupted');
      expect(backend.lookupStarted.isCompleted, isFalse);
      final rows = {for (final row in await engine.listDownloads()) row.id: row.status};
      expect(rows, {'paused': DownloadStatus.paused, 'interrupted': DownloadStatus.downloading,
        'queued': DownloadStatus.queued});
      final paused = engine.pauseDownload('interrupted');
      await active.stopping.future;
      active.allowStop();
      await paused;
      expect((await backend.transfer(1)).metadata.name, 'queued');
    });

    test('restart commits an already published journal without another transfer', () async {
      const id = 'published';
      seedJob(id, DownloadStatus.downloading);
      final target = p.join(temp.path, id);
      final store = DownloadStore.open(dbPath);
      late final String staging;
      try {
        final record = store.getTorrent(id)!;
        final workspace = TorrentWorkspace.reopen(store, record);
        staging = workspace.directory.path;
        File(p.join(staging, 'payload', id, 'keep.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('yes', flush: true);
        final prepared = await workspace.prepareOutput(parseMetainfo(record.metainfo), {1});
        await workspace.publish(prepared, target);
        expect(store.getDownload(id)?.status, DownloadStatus.downloading);
      } finally {
        store.close();
      }
      seedJob('next', DownloadStatus.queued);
      final backend = _Backend();
      final engine = restart(backend);
      expect((await backend.transfer(0)).metadata.name, 'next');
      final row = (await engine.listDownloads()).firstWhere((row) => row.id == id);
      expect(row.status, DownloadStatus.completed);
      expect(row.downloadedBytes, 3);
      expect(row.filePath, target);
      expect(File(p.join(target, 'keep.txt')).readAsStringSync(), 'yes');
      expect(Directory(staging).existsSync(), isFalse);
    });

    test('bad metadata or ownership fails only that job and leaves unrelated data', () async {
      seedJob('invalid', DownloadStatus.queued, missing: true);
      seedJob('replaced', DownloadStatus.downloading, replaced: true);
      seedJob('valid', DownloadStatus.queued);
      final backend = _Backend();
      final engine = restart(backend);
      expect((await backend.transfer(0)).metadata.name, 'valid');
      final rows = {for (final row in await engine.listDownloads()) row.id: row};
      expect(rows['invalid']?.errorCode, 'torrent-state-invalid');
      expect(rows['replaced']?.errorCode, 'torrent-state-invalid');
      expect(rows['valid']?.status, DownloadStatus.downloading);
      final store = DownloadStore.open(dbPath);
      addTearDown(store.close);
      final path = store.getTorrent('replaced')!.workspacePath;
      expect(File(p.join(path, 'unrelated')).readAsStringSync(), 'keep');
    });
  });

  group('enabled engine', skip: !PdmEngine.supportsTorrents, () {
    late _Backend backend;
    late PdmEngine engine;
    late List<DownloadEvent> events;

    setUp(() {
      backend = _Backend();
      engine = PdmEngine.open(
        databasePath: dbPath,
        config: const EngineConfig(enableTorrents: true),
        torrentBackend: backend,
      );
      addTearDown(engine.dispose);
      addTearDown(backend.release);
      events = [];
      final subscription = engine.events.listen(events.add);
      addTearDown(subscription.cancel);
    });

    Future<DownloadInfo> create(String name) async {
      final draft = await engine.prepareTorrentFile(_metainfo(name));
      expect(draft.isMultiFile, isTrue);
      expect(draft.files.map((file) => (file.index, file.path, file.length)),
        [(0, 'skip.txt', 1), (1, 'keep.txt', 3)]);
      return engine.createTorrent(draftId: draft.id, selected: {1}, directory: temp.path);
    }

    test('one FIFO slot publishes only after stop and only selected output', () async {
      final first = await create('alpha');
      final transfer = await backend.transfer(0);
      final second = await create('bravo');
      final third = await create('delta');
      expect(backend.transfers, hasLength(1));
      expect(second.status, DownloadStatus.queued);
      expect(first.totalBytes, 3);
      final reader = DownloadStore.open(dbPath);
      addTearDown(reader.close);
      expect(reader.getTorrent(first.id)?.selectedIndices, {1});
      transfer.finish();
      await transfer.stopping.future;
      expect(Directory(first.filePath!).existsSync(), isFalse);
      expect((await engine.listDownloads()).first.status, DownloadStatus.downloading);
      final completed = engine.events.firstWhere((event) =>
        event is DownloadCompleted && event.downloadId == first.id);
      transfer.allowStop();
      await completed;
      expect(File(p.join(first.filePath!, 'keep.txt')).readAsStringSync(), 'yes');
      expect(File(p.join(first.filePath!, 'skip.txt')).existsSync(), isFalse);
      expect(reader.getDownload(first.id)?.status, DownloadStatus.completed);
      final creationIndex = events.indexWhere((event) => event is DownloadStateChanged &&
        event.downloadId == first.id && event.status == DownloadStatus.queued);
      final progressIndex = events.indexWhere((event) => event is DownloadProgress &&
        event.downloadId == first.id);
      expect(creationIndex, greaterThanOrEqualTo(0));
      expect(progressIndex, greaterThan(creationIndex));
      final next = await backend.transfer(1);
      expect(next.metadata.name, 'bravo');
      final cancelled = engine.cancelDownload(second.id);
      await next.stopping.future;
      next.allowStop();
      await cancelled;
      expect((await backend.transfer(2)).metadata.name, 'delta');
      expect((await engine.listDownloads()).last.id, third.id);
    });

    test('pause waits for pending start and stop; late completion cannot publish', () async {
      backend.holdStart = true;
      final row = await create('alpha');
      final transfer = await backend.transfer(0);
      var acknowledged = false;
      final pause = engine.pauseDownload(row.id).then((_) => acknowledged = true);
      await transfer.stopping.future;
      transfer.allowStop();
      await Future<void>(() {});
      expect(acknowledged, isFalse);
      transfer.finish();
      transfer.allowStart();
      await pause;
      final paused = (await engine.listDownloads()).single;
      expect(paused.status, DownloadStatus.paused);
      expect(paused.downloadedBytes, 0);
      expect(Directory(row.filePath!).existsSync(), isFalse);
      expect(events.whereType<DownloadCompleted>(), isEmpty);
    });

    test('cancel during pending start drains before discarding owned staging', () async {
      backend.holdStart = true;
      final row = await create('alpha');
      final transfer = await backend.transfer(0);
      final cancel = engine.cancelDownload(row.id);
      await transfer.stopping.future;
      transfer.allowStart();
      expect(transfer.workspace.existsSync(), isTrue);
      transfer.allowStop();
      await cancel;
      expect(transfer.workspace.existsSync(), isFalse);
      expect((await engine.listDownloads()).single.status, DownloadStatus.cancelled);
      expect(transfer.checkpoint, isFalse);
    });

    test('transfer failure is reported only after teardown', () async {
      final row = await create('alpha');
      final transfer = await backend.transfer(0);
      final failed = engine.events.firstWhere((event) => event is DownloadFailed);
      transfer.fail();
      await transfer.stopping.future;
      expect((await engine.listDownloads()).single.status, DownloadStatus.downloading);
      transfer.allowStop();
      expect((await failed as DownloadFailed).downloadId, row.id);
    });

    test('failed teardown keeps staging and blocks a successor', () async {
      final row = await create('alpha');
      final transfer = await backend.transfer(0);
      final next = await create('bravo');
      final cancelled = expectLater(engine.cancelDownload(row.id), throwsA(isA<DownloadError>()));
      await transfer.stopping.future;
      transfer.rejectStop();
      await cancelled;
      await expectLater(engine.deleteDownload(row.id), throwsA(isA<DownloadError>()));
      expect(transfer.workspace.existsSync(), isTrue);
      final rows = {for (final row in await engine.listDownloads()) row.id: row};
      expect(rows[row.id]?.status, DownloadStatus.failed);
      expect(rows[next.id]?.status, DownloadStatus.queued);
      expect(jsonEncode(rows[row.id]), isNot(contains('private diagnostic')));
    });

    test('concurrent quit calls wait for the same transfer teardown', () async {
      await create('alpha');
      final transfer = await backend.transfer(0);
      final first = engine.dispose();
      await transfer.stopping.future;
      var returned = false;
      final second = engine.dispose().then((_) => returned = true);
      try {
        await Future<void>(() {});
        expect(returned, isFalse);
      } finally {
        transfer.allowStop();
        await Future.wait([first, second]);
      }
    });

    test('quit waits for stop and keeps interrupted workspace for restart', () async {
      final row = await create('alpha');
      final transfer = await backend.transfer(0);
      var disposed = false;
      final quit = engine.dispose().then((_) => disposed = true);
      await transfer.stopping.future;
      await Future<void>(() {});
      expect(disposed, isFalse);
      transfer.allowStop();
      await quit;
      expect(transfer.workspace.existsSync(), isTrue);
      expect(transfer.checkpoint, isTrue);
      final reader = DownloadStore.open(dbPath);
      addTearDown(reader.close);
      expect(reader.getDownload(row.id)?.status, DownloadStatus.downloading);
    });

    test('destination with a trailing dot segment publishes and cleans staging', () async {
      final draft = await engine.prepareTorrentFile(_metainfo('alpha'));
      final row = await engine.createTorrent(draftId: draft.id, selected: {1},
        directory: '${temp.path}/.');
      final transfer = await backend.transfer(0);
      final terminal = engine.events.firstWhere((event) =>
        event is DownloadCompleted || event is DownloadFailed);
      transfer.finish();
      transfer.allowStop();
      expect(await terminal, isA<DownloadCompleted>().having((event) => event.filePath,
        'filePath', p.join(temp.path, 'alpha')));
      expect(File(p.join(temp.path, 'alpha', 'keep.txt')).readAsStringSync(), 'yes');
      expect(transfer.workspace.existsSync(), isFalse);
      expect((await engine.listDownloads()).single.id, row.id);
    });

    test('duplicate live torrent does not leave an extra workspace', () async {
      final first = await create('alpha');
      final second = await engine.prepareTorrentFile(_metainfo('alpha'));
      await expectLater(engine.createTorrent(draftId: second.id, selected: {1}, directory: temp.path),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'torrent-duplicate')));
      expect((await engine.listDownloads()).single.id, first.id);
      expect(temp.listSync().where((entry) => p.basename(entry.path).startsWith('.pdm-torrent-')),
        hasLength(1));
    });

    test('publication retry changes destination and rechecks selected bytes', () async {
      final row = await create('alpha');
      Directory(row.filePath!).createSync();
      final original = File(p.join(row.filePath!, 'existing'))..writeAsStringSync('keep');
      final transfer = await backend.transfer(0);
      final failed = engine.events.firstWhere((event) => event is DownloadFailed);
      transfer.finish();
      transfer.allowStop();
      expect((await failed as DownloadFailed).code, 'torrent-destination-taken');
      expect(original.readAsStringSync(), 'keep');
      expect(transfer.workspace.listSync().where((entry) =>
        p.basename(entry.path).startsWith('output-')), isEmpty,
        reason: 'A failed publication must not leave a second full copy of the payload.');
      final alternate = Directory(p.join(temp.path, 'alternate'))..createSync();
      final alternateConflict = File(p.join(alternate.path, 'alpha'))..writeAsStringSync('keep too');
      await engine.retryTorrentPublication(row.id, directory: alternate.path, name: 'alpha');
      final retry = await backend.transfer(1);
      expect(retry.workspace.path, transfer.workspace.path);
      expect(File(p.join(retry.workspace.path, 'payload', 'alpha', 'keep.txt')).readAsStringSync(), 'yes');
      final failedAgain = engine.events.firstWhere((event) => event is DownloadFailed);
      retry.finish();
      retry.allowStop();
      expect((await failedAgain as DownloadFailed).code, 'torrent-destination-taken');
      expect(alternate.listSync().map((entry) => entry.path), [alternateConflict.path]);
      expect(alternateConflict.readAsStringSync(), 'keep too');

      await engine.retryTorrentPublication(row.id, directory: alternate.path, name: 'corrected');
      final corrected = await backend.transfer(2);
      final completed = engine.events.firstWhere((event) => event is DownloadCompleted);
      corrected.finish();
      corrected.allowStop();
      expect((await completed as DownloadCompleted).filePath, p.join(alternate.path, 'corrected'));
      final selected = File(p.join(alternate.path, 'corrected', 'keep.txt'));
      expect(selected.readAsStringSync(), 'yes');
      expect(original.readAsStringSync(), 'keep');
      await engine.deleteDownload(row.id);
      expect(selected.existsSync(), isTrue);
    });

    test('retry rejects a failed row when the same hash is now live', () async {
      final first = await create('alpha');
      final transfer = await backend.transfer(0);
      final failed = engine.events.firstWhere((event) => event is DownloadFailed);
      transfer.fail();
      transfer.allowStop();
      await failed;
      await create('alpha');
      await expectLater(engine.retryDownload(first.id), throwsA(isA<DownloadError>()
        .having((e) => e.code, 'code', 'torrent-duplicate')));
      expect((await engine.listDownloads()).first.status, DownloadStatus.failed);
    });

    test('magnet lookup is exclusive and cancel drains without creating a row', () async {
      const magnet = 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&tr=https%3A%2F%2Ftracker.example%2Fpasskey';
      final cancelled = Completer<void>();
      final result = engine.prepareMagnet(magnet, cancelled: cancelled.future);
      final failure = expectLater(result, throwsA(isA<DownloadError>()
        .having((e) => e.code, 'code', 'torrent-cancelled')));
      await backend.lookupStarted.future;
      await expectLater(engine.prepareTorrentFile(_metainfo('alpha')), throwsA(isA<DownloadError>()));
      cancelled.complete();
      await backend.lookupCancelled.future;
      await expectLater(engine.prepareTorrentFile(_metainfo('alpha')), throwsA(isA<DownloadError>()));
      backend.endLookup.completeError(StateError('passkey'));
      await failure;
      final draft = await engine.prepareTorrentFile(_metainfo('alpha'));
      await engine.discardTorrentDraft(draft.id);
      await expectLater(engine.createTorrent(draftId: draft.id, selected: {1}, directory: temp.path),
        throwsA(isA<DownloadError>()));
      expect(await engine.listDownloads(), isEmpty);
    });
  });
}

Uint8List _metainfo(String name) => Uint8List.fromList(ascii.encode(
  'd8:announce32:https://tracker.example/passkey/4:infod5:filesl'
  'd6:lengthi1e4:pathl8:skip.txtee'
  'd6:lengthi3e4:pathl8:keep.txtee'
  'e4:name${name.length}:$name'
  '12:piece lengthi4e6:pieces20:${'x' * 20}ee',
));

class _Backend implements TorrentBackend {
  final transfers = <_Transfer>[];
  final _nextTransfer = <int, Completer<_Transfer>>{};
  final lookupStarted = Completer<void>();
  final lookupCancelled = Completer<void>();
  final endLookup = Completer<TorrentMetadata>();
  bool holdStart = false;

  void release() {
    if (lookupStarted.isCompleted && !endLookup.isCompleted) {
      endLookup.completeError(StateError('Test finished'));
    }
    for (final transfer in transfers) {
      transfer.allowStart();
      transfer.allowStop();
    }
  }

  Future<_Transfer> transfer(int index) => index < transfers.length
      ? Future.value(transfers[index])
      : (_nextTransfer[index] ??= Completer<_Transfer>()).future;

  @override
  Future<TorrentMetadata> resolveMagnet(MagnetInput input, {required Future<void> cancelled}) {
    lookupStarted.complete();
    unawaited(cancelled.then((_) => lookupCancelled.complete()));
    return endLookup.future;
  }

  @override
  TorrentTransfer prepareTransfer(TorrentMetadata metadata, {
    required Directory workspace,
    required String workspaceIdentity,
    required Set<int> selected,
  }) {
    final index = transfers.length;
    final transfer = _Transfer(metadata, workspace, selected);
    if (!holdStart) transfer.allowStart();
    transfers.add(transfer);
    _nextTransfer.remove(index)?.complete(transfer);
    return transfer;
  }
}

final class _Transfer implements TorrentTransfer {
  _Transfer(this.metadata, this.workspace, this.selected);

  final TorrentMetadata metadata;
  final Directory workspace;
  final Set<int> selected;
  final _progress = StreamController<TorrentProgress>.broadcast(sync: true);
  final _started = Completer<void>();
  final _complete = Completer<void>();
  final _stopGate = Completer<void>();
  final stopping = Completer<void>();
  bool? checkpoint;
  Future<void>? _stop;

  @override
  Stream<TorrentProgress> get progress => _progress.stream;
  @override
  Future<void> get selectedComplete => _complete.future;
  @override
  Future<void> start() => _started.future;
  @override
  Future<void> stop({required bool checkpoint}) => _stop ??= _drain(checkpoint);

  Future<void> _drain(bool checkpoint) async {
    this.checkpoint = checkpoint;
    stopping.complete();
    await _stopGate.future;
    await _started.future;
    await _progress.close();
  }

  void allowStart() {
    if (!_started.isCompleted) _started.complete();
  }

  void allowStop() {
    if (!_stopGate.isCompleted) _stopGate.complete();
  }

  void rejectStop() => _stopGate.completeError(StateError('private diagnostic'));

  void fail() => _complete.completeError(StateError('Test transfer failed'));

  void finish() {
    final file = File(p.join(workspace.path, 'payload', metadata.name, 'keep.txt'));
    file.createSync(recursive: true);
    file.writeAsStringSync('yes', flush: true);
    _progress.add(const TorrentProgress(verifiedSelectedBytes: 3, bytesPerSecond: 1));
    _complete.complete();
  }
}
