import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:download_core/download_core.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _MemorySink implements ChunkSink {
  final bytes = <int>[];

  @override
  String? get filePath => null;

  @override
  Future<void> write(int offset, List<int> chunk) async {
    final needed = offset + chunk.length;
    if (bytes.length < needed) {
      bytes.addAll(List<int>.filled(needed - bytes.length, 0));
    }
    bytes.setRange(offset, offset + chunk.length, chunk);
  }

  @override
  Future<void> close() async {}
}

class _FakeTransport implements DownloadTransport {
  _FakeTransport({
    required this.data,
    this.chunkDelay = const Duration(milliseconds: 10),
  });

  final List<int> data;
  final Duration chunkDelay;
  final chunkSize = 256;

  final openedRanges = <({int start, int? end, String? ifRange})>[];

  @override
  Future<ResourceInfo> probe(Uri url, {Map<String, String>? headers}) async {
    return ResourceInfo(
      finalUrl: url,
      statusCode: 200,
      contentLength: data.length,
      supportsRange: true,
      eTag: '"v1"',
      lastModified: null,
      contentDisposition: null,
      contentType: 'application/octet-stream',
      fileName: 'file.bin',
    );
  }

  @override
  Future<RangeValidation> validateRange(
    Uri url, {
    required int start,
    required int end,
    Map<String, String>? headers,
  }) async {
    return RangeValidation.valid(totalBytes: data.length);
  }

  @override
  Stream<List<int>> openStream(
    Uri url, {
    int? start,
    int? end,
    String? ifRange,
    Uri? expectedFinalUrl,
    int? expectedTotalBytes,
    void Function(int? contentLength)? onFullResponse,
    Map<String, String>? headers,
  }) async* {
    openedRanges.add((start: start ?? 0, end: end, ifRange: ifRange));
    final from = start ?? 0;
    final to = end ?? data.length - 1;
    var offset = from;
    while (offset <= to) {
      await Future<void>.delayed(chunkDelay);
      final next = (offset + chunkSize - 1).clamp(0, to);
      yield data.sublist(offset, next + 1);
      offset = next + 1;
    }
  }

  @override
  void close() {}
}

List<int> bytesOf(int length, [int seed = 0]) =>
    List<int>.generate(length, (i) => (i + seed) % 256);

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

DownloadRecord makeRecord({
  String id = 'dl-1',
  String url = 'http://example.test/f.bin',
  String fileName = 'f.bin',
  String directory = '/tmp',
  DownloadStatus status = DownloadStatus.paused,
  int downloadedBytes = 0,
  int totalBytes = 1024,
  int maxConnections = 4,
  int priority = 0,
  List<String> mirrors = const [],
  List<String> tags = const [],
}) {
  return DownloadRecord(
    id: id,
    url: url,
    fileName: fileName,
    directory: directory,
    status: status,
    downloadedBytes: downloadedBytes,
    totalBytes: totalBytes,
    maxConnections: maxConnections,
    priority: priority,
    mirrors: mirrors,
    tags: tags,
  );
}

void main() {
  group('DownloadStore', () {
    for (final hasStreamKind in [false, true]) {
      test(
        'migrates v4 download records (stream_kind exists: $hasStreamKind)',
        () async {
          final temp = await Directory.systemTemp.createTemp(
            'pdm-stream-record-',
          );
          addTearDown(() => temp.delete(recursive: true));
          final path = p.join(temp.path, 'pdm.db');
          final initial = DownloadStore.open(path);
          initial.upsertDownload(makeRecord(directory: temp.path));
          initial.close();
          final db = sqlite3.open(path);
          try {
            if (!hasStreamKind) {
              db.execute('ALTER TABLE downloads DROP COLUMN stream_kind');
            }
            db.userVersion = 4;
          } finally {
            db.close();
          }
          final migrated = DownloadStore.open(path);
          try {
            expect(
              migrated.getDownload('dl-1'),
              makeRecord(directory: temp.path),
            );
            final record = DownloadRecord(
              id: 'yt-1',
              url: 'https://media.example/manifest',
              fileName: 'stream',
              directory: temp.path,
              streamKind: StreamKind.dash,
            );
            migrated.upsertDownload(
              record.copyWith(status: DownloadStatus.paused),
            );
          } finally {
            migrated.close();
          }
          final reopened = DownloadStore.open(path);
          addTearDown(reopened.close);
          expect(reopened.getDownload('yt-1')!.streamKind, StreamKind.dash);
          expect(reopened.getDownload('yt-1')!.status, DownloadStatus.paused);
        },
      );
    }

    test('migrates v5 without changing existing downloads', () {
      final dir = Directory.systemTemp.createTempSync('pdm-v5-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = p.join(dir.path, 'pdm.db');
      final record = makeRecord(directory: dir.path);
      DownloadStore.open(path)
        ..upsertDownload(record)
        ..close();
      final db = sqlite3.open(path);
      if (db
          .select('PRAGMA table_info(downloads)')
          .any((row) => row['name'] == 'stream_height')) {
        db.execute('ALTER TABLE downloads DROP COLUMN stream_height');
      }
      db.userVersion = 5;
      db.close();
      final migrated = DownloadStore.open(path);
      expect(migrated.getDownload(record.id), record);
      migrated.close();
      final check = sqlite3.open(path);
      addTearDown(check.close);
      expect(
        check.select('PRAGMA table_info(downloads)').map((row) => row['name']),
        contains('stream_height'),
      );
    });

    test('reads a download record with an unknown stream kind', () async {
      final temp = await Directory.systemTemp.createTemp('pdm-stream-record-');
      addTearDown(() => temp.delete(recursive: true));
      final path = p.join(temp.path, 'pdm.db');
      final record = makeRecord(directory: temp.path);
      DownloadStore.open(path)
        ..upsertDownload(record)
        ..close();
      final db = sqlite3.open(path);
      try {
        db.execute('UPDATE downloads SET stream_kind = ? WHERE id = ?', [
          'future',
          record.id,
        ]);
      } finally {
        db.close();
      }
      final reopened = DownloadStore.open(path);
      addTearDown(reopened.close);
      expect(reopened.getDownload(record.id), record);
    });
    test('stores and reads back a download and its segments', () {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final record = makeRecord(downloadedBytes: 512);
      store.upsertDownload(record);
      final read = store.getDownload('dl-1')!;
      expect(read.url, record.url);
      expect(read.fileName, record.fileName);
      expect(read.status, DownloadStatus.paused);
      expect(read.downloadedBytes, 512);
      expect(read.totalBytes, 1024);
      store.saveCheckpoint(record, [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 511,
          downloaded: 512,
        ),
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 1,
          start: 512,
          end: 1023,
          downloaded: 0,
        ),
      ]);
      final segments = store.getSegments('dl-1');
      expect(segments.length, 2);
      expect(segments[0].downloaded, 512);
      expect(segments[1].downloaded, 0);
      expect(store.listDownloads().length, 1);
      expect(store.listNonTerminal().length, 1);
      store.upsertDownload(record.copyWith(status: DownloadStatus.completed));
      expect(store.listNonTerminal(), isEmpty);
    });

    test('mirrors and tags round-trip through the store', () {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final record = makeRecord(
        mirrors: ['http://127.0.0.1:9/m1.bin', 'http://127.0.0.1:9/m2.bin'],
        tags: ['iso', 'large'],
      );
      store.upsertDownload(record);
      final read = store.getDownload('dl-1')!;
      expect(read.mirrors, [
        'http://127.0.0.1:9/m1.bin',
        'http://127.0.0.1:9/m2.bin',
      ]);
      expect(read.tags, ['iso', 'large']);
    });

    test('a v1 database gains the mirrors and tags columns', () {
      final dir = Directory.systemTemp.createTempSync('pdm-migrate-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = p.join(dir.path, 'pdm.db');
      // Build a v1 database by hand: the old schema, user_version 1.
      final db = sqlite3.open(dbPath);
      db.execute('''
        CREATE TABLE downloads (
          id TEXT PRIMARY KEY,
          url TEXT NOT NULL,
          final_url TEXT,
          destination_path TEXT NOT NULL,
          partial_path TEXT NOT NULL,
          file_name TEXT NOT NULL,
          directory TEXT NOT NULL,
          total_bytes INTEGER NOT NULL DEFAULT -1,
          downloaded_bytes INTEGER NOT NULL DEFAULT 0,
          etag TEXT,
          last_modified TEXT,
          supports_range INTEGER,
          status TEXT NOT NULL,
          priority INTEGER NOT NULL DEFAULT 0,
          max_connections INTEGER NOT NULL DEFAULT 4,
          error_code TEXT,
          error_message TEXT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );
      ''');
      db.execute('''
        CREATE TABLE segments (
          download_id TEXT NOT NULL,
          segment_index INTEGER NOT NULL,
          start_byte INTEGER NOT NULL,
          end_byte INTEGER,
          written_bytes INTEGER NOT NULL DEFAULT 0,
          status TEXT NOT NULL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (download_id, segment_index),
          FOREIGN KEY (download_id) REFERENCES downloads(id)
            ON DELETE CASCADE
        );
      ''');
      db.execute(
        'INSERT INTO downloads (id, url, destination_path, partial_path,'
        ' file_name, directory, status, created_at, updated_at)'
        " VALUES ('dl-1', 'http://127.0.0.1:9/f.bin', '/tmp/f.bin',"
        " '/tmp/f.bin.partial', 'f.bin', '/tmp', 'paused', 1000, 1000)",
      );
      db.userVersion = 1;
      db.close();
      final store = DownloadStore.open(dbPath);
      addTearDown(store.close);
      final read = store.getDownload('dl-1')!;
      expect(read.url, 'http://127.0.0.1:9/f.bin');
      expect(read.mirrors, isEmpty);
      expect(read.tags, isEmpty);
      expect(read.hasOwnedPartialPath, isFalse);
      expect(read.overwrite, isFalse);
      store.upsertDownload(
        read.copyWith(mirrors: ['http://127.0.0.1:9/m.bin'], tags: ['iso']),
      );
      final reread = store.getDownload('dl-1')!;
      expect(reread.mirrors, ['http://127.0.0.1:9/m.bin']);
      expect(reread.tags, ['iso']);
    });

    test('v3 migration tolerates existing columns without losing records', () {
      final dir = Directory.systemTemp.createTempSync('pdm-migrate-');
      addTearDown(() => dir.deleteSync(recursive: true));
      for (final missingColumn in [false, true]) {
        final path = p.join(dir.path, 'pdm-$missingColumn.db');
        final partialPath = p.join(dir.path, 'owned.partial');
        final store = DownloadStore.open(path);
        store.upsertDownload(
          makeRecord(
            downloadedBytes: 12,
          ).copyWith(partialPath: partialPath, overwrite: true),
        );
        store.close();

        // An older binary resets the version without removing the columns.
        final downgraded = sqlite3.open(path);
        if (missingColumn) {
          downgraded.execute(
            'ALTER TABLE downloads DROP COLUMN overwrite_destination',
          );
        }
        downgraded.userVersion = 2;
        downgraded.close();

        final reopened = DownloadStore.open(path);
        try {
          final record = reopened.getDownload('dl-1')!;
          expect(record.downloadedBytes, 12);
          expect(record.partialPath, partialPath);
          expect(record.hasOwnedPartialPath, isTrue);
          expect(record.overwrite, !missingColumn);
        } finally {
          reopened.close();
        }
        final migrated = sqlite3.open(path);
        try {
          expect(migrated.userVersion, 6);
        } finally {
          migrated.close();
        }
      }
    });

    test('a half-migrated v1 database opens and finishes migrating', () {
      final dir = Directory.systemTemp.createTempSync('pdm-migrate-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = p.join(dir.path, 'pdm.db');
      // Build a v1 database by hand, then apply only the first ALTER:
      // the state a crash between the two ALTERs would leave behind,
      // with user_version still 1.
      final db = sqlite3.open(dbPath);
      db.execute('''
        CREATE TABLE downloads (
          id TEXT PRIMARY KEY,
          url TEXT NOT NULL,
          final_url TEXT,
          destination_path TEXT NOT NULL,
          partial_path TEXT NOT NULL,
          file_name TEXT NOT NULL,
          directory TEXT NOT NULL,
          total_bytes INTEGER NOT NULL DEFAULT -1,
          downloaded_bytes INTEGER NOT NULL DEFAULT 0,
          etag TEXT,
          last_modified TEXT,
          supports_range INTEGER,
          status TEXT NOT NULL,
          priority INTEGER NOT NULL DEFAULT 0,
          max_connections INTEGER NOT NULL DEFAULT 4,
          error_code TEXT,
          error_message TEXT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );
      ''');
      db.execute('''
        CREATE TABLE segments (
          download_id TEXT NOT NULL,
          segment_index INTEGER NOT NULL,
          start_byte INTEGER NOT NULL,
          end_byte INTEGER,
          written_bytes INTEGER NOT NULL DEFAULT 0,
          status TEXT NOT NULL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (download_id, segment_index),
          FOREIGN KEY (download_id) REFERENCES downloads(id)
            ON DELETE CASCADE
        );
      ''');
      db.execute(
        'INSERT INTO downloads (id, url, destination_path, partial_path,'
        ' file_name, directory, status, created_at, updated_at)'
        " VALUES ('dl-1', 'http://127.0.0.1:9/f.bin', '/tmp/f.bin',"
        " '/tmp/f.bin.partial', 'f.bin', '/tmp', 'paused', 1000, 1000)",
      );
      db.execute('ALTER TABLE downloads ADD COLUMN mirrors TEXT;');
      db.userVersion = 1;
      db.close();
      // Must not throw a duplicate column name error.
      final store = DownloadStore.open(dbPath);
      addTearDown(store.close);
      final read = store.getDownload('dl-1')!;
      expect(read.url, 'http://127.0.0.1:9/f.bin');
      expect(read.mirrors, isEmpty);
      expect(read.tags, isEmpty);
      expect(read.hasOwnedPartialPath, isFalse);
      expect(read.overwrite, isFalse);
      store.upsertDownload(
        read.copyWith(mirrors: ['http://127.0.0.1:9/m.bin'], tags: ['iso']),
      );
      final reread = store.getDownload('dl-1')!;
      expect(reread.mirrors, ['http://127.0.0.1:9/m.bin']);
      expect(reread.tags, ['iso']);
    });

    test('delete removes the download and its segments', () {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final record = makeRecord();
      store.saveCheckpoint(record, [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 1023,
          downloaded: 100,
        ),
      ]);
      store.deleteDownload('dl-1');
      expect(store.getDownload('dl-1'), isNull);
      expect(store.getSegments('dl-1'), isEmpty);
    });

    test('persists across reopen', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final path = p.join(tempDir.path, 'pdm.db');
      final first = DownloadStore.open(path);
      first.saveCheckpoint(makeRecord(downloadedBytes: 512), [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 511,
          downloaded: 512,
        ),
      ]);
      first.close();
      final second = DownloadStore.open(path);
      addTearDown(second.close);
      expect(second.getDownload('dl-1')!.downloadedBytes, 512);
      expect(second.getSegments('dl-1').length, 1);
    });
  });

  group('CheckpointWriter', () {
    test('writes a completed checkpoint', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(data: bytesOf(1024));
      final sink = _MemorySink();
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 2,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      await task.run();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // The task alone must not finalize completion: complete() is
      // what the engine calls from the scheduler's post-rename
      // completed event.
      writer.complete('dl-1');
      final record = store.getDownload('dl-1')!;
      expect(record.status, DownloadStatus.completed);
      expect(record.downloadedBytes, 1024);
      expect(record.totalBytes, 1024);
      expect(record.eTag, '"v1"');
      final segments = store.getSegments('dl-1');
      expect(segments.fold(0, (sum, s) => sum + s.downloaded), 1024);
    });

    test('tracking keeps the stored mirrors and tags', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      store.upsertDownload(
        makeRecord(mirrors: ['http://127.0.0.1:9/m.bin'], tags: ['iso']),
      );
      final transport = _FakeTransport(data: bytesOf(1024));
      final sink = _MemorySink();
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 2,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      // track() must not wipe the stored mirrors/tags, and neither
      // must the checkpoint it writes.
      writer.flush();
      final record = store.getDownload('dl-1')!;
      expect(record.mirrors, ['http://127.0.0.1:9/m.bin']);
      expect(record.tags, ['iso']);
    });

    test('a checkpoint does not overwrite tags and priority changed '
        'while running', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(data: bytesOf(1024));
      final sink = _MemorySink();
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 2,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      // Tags and priority changed after tracking started, the way
      // addTag and setPriority write straight to the store.
      final current = store.getDownload('dl-1')!;
      store.upsertDownload(current.copyWith(tags: ['iso'], priority: 1));
      writer.flush();
      final record = store.getDownload('dl-1')!;
      expect(record.tags, ['iso']);
      expect(record.priority, 1);
    });

    test('a checkpoint does not overwrite a stored paused status', () async {
      // The scheduler pauses a job by parking it before its run()
      // starts, so the task itself still reports queued. A checkpoint
      // taken then must not rewrite the store to queued: the store's
      // paused status is what lets the user resume the download, and
      // losing it strands the job (resume is a no-op for queued).
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final task = DownloadTask(
        transport: _FakeTransport(data: bytesOf(1024)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      // The engine recorded the pause while the task was still being
      // created; the task never ran, so it still says queued.
      store.upsertDownload(
        store.getDownload('dl-1')!.copyWith(status: DownloadStatus.paused),
      );
      expect(task.status, DownloadStatus.queued);
      writer.flush();
      expect(store.getDownload('dl-1')!.status, DownloadStatus.paused);
    });

    test(
      'does not report completed before the download is finalized',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'pdm-recovery-test-',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
        final store = DownloadStore.inMemory();
        addTearDown(store.close);
        final writer = CheckpointWriter(store);
        addTearDown(writer.dispose);
        final transport = _FakeTransport(data: bytesOf(1024));
        final sink = _MemorySink();
        final task = DownloadTask(
          transport: transport,
          sink: sink,
          url: Uri.parse('http://example.test/f.bin'),
          id: 'dl-1',
          maxConnections: 2,
          retryDelay: const Duration(milliseconds: 10),
        );
        writer.track(task, directory: tempDir.path, fileName: 'f.bin');
        await task.run();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        // The task reports completion before the sink rename, so the
        // store must not say completed yet: the final file does not
        // exist at this point. Completion is finalized by complete(),
        // which the engine calls from the scheduler's post-rename
        // completed event.
        final before = store.getDownload('dl-1')!;
        expect(before.status, DownloadStatus.downloading);
        expect(before.downloadedBytes, 1024);
        expect(() => writer.complete('missing'), returnsNormally);
        writer.complete('dl-1');
        final after = store.getDownload('dl-1')!;
        expect(after.status, DownloadStatus.completed);
        expect(after.downloadedBytes, 1024);
        expect(after.totalBytes, 1024);
      },
    );

    test('reports a failed finalization instead of completed', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(data: bytesOf(1024));
      final sink = _MemorySink();
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 2,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      await task.run();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(store.getDownload('dl-1')!.status, DownloadStatus.downloading);
      writer.fail('dl-1', 'finish-failed', 'rename failed');
      final record = store.getDownload('dl-1')!;
      expect(record.status, DownloadStatus.failed);
      expect(record.errorCode, 'finish-failed');
      expect(record.errorMessage, 'rename failed');
    });

    test('writes promptly on pause', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(
        data: bytesOf(4096),
        chunkDelay: const Duration(milliseconds: 50),
      );
      final task = DownloadTask(
        transport: transport,
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      final run = task.run();
      await waitFor(() => task.downloadedBytes > 0);
      task.pause();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final record = store.getDownload('dl-1')!;
      expect(record.status, DownloadStatus.paused);
      expect(record.downloadedBytes, greaterThan(0));
      task.cancel();
      await run;
    });

    test('writes progress on its interval', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(
        data: bytesOf(4096),
        chunkDelay: const Duration(milliseconds: 100),
      );
      final task = DownloadTask(
        transport: transport,
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      final run = task.run();
      await waitFor(
        () => (store.getDownload('dl-1')?.downloadedBytes ?? 0) > 0,
        timeout: const Duration(seconds: 5),
      );
      task.cancel();
      await run;
    });

    test('flush writes current progress', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-recovery-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final transport = _FakeTransport(
        data: bytesOf(4096),
        chunkDelay: const Duration(milliseconds: 50),
      );
      final task = DownloadTask(
        transport: transport,
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: tempDir.path, fileName: 'f.bin');
      final run = task.run();
      await waitFor(() => task.downloadedBytes > 0);
      task.pause();
      writer.flush();
      expect(store.getDownload('dl-1')!.downloadedBytes, task.downloadedBytes);
      task.cancel();
      await run;
    });

    test('a retry replaces the abandoned task it shares an id with', () async {
      // The abandoned attempt and the retry share one download id, so
      // the retry's track() used to be refused ("already tracked").
      // The abandoned task was then untracked on its way out and the
      // row had no writer at all: the retry's progress was never
      // checkpointed, and a crash mid-retry lost the transfer. The
      // tracked task must be the one that actually runs.
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      store.upsertDownload(makeRecord(downloadedBytes: 0));
      final abandoned = DownloadTask(
        transport: _FakeTransport(data: bytesOf(64)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      final retry = DownloadTask(
        transport: _FakeTransport(
          data: bytesOf(2048),
          chunkDelay: const Duration(milliseconds: 50),
        ),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(abandoned, directory: '/tmp', fileName: 'f.bin');
      writer.track(retry, directory: '/tmp', fileName: 'f.bin');
      // The abandoned start resolves after the retry is already running.
      writer.untrack('dl-1', task: abandoned);
      final run = retry.run();
      await waitFor(() => retry.downloadedBytes > 0);
      writer.flush();
      expect(
        store.getDownload('dl-1')!.downloadedBytes,
        retry.downloadedBytes,
        reason: 'the retry was not checkpointed at all',
      );
      retry.cancel();
      await run;
    });

    test('untracking another task keeps the tracked one', () async {
      // The retry and the abandoned attempt share an id. An untrack
      // that names no task, or names the other one, must not stop the
      // running task's checkpoints.
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      store.upsertDownload(makeRecord());
      final abandoned = DownloadTask(
        transport: _FakeTransport(data: bytesOf(64)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      final retry = DownloadTask(
        transport: _FakeTransport(
          data: bytesOf(2048),
          chunkDelay: const Duration(milliseconds: 50),
        ),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(retry, directory: '/tmp', fileName: 'f.bin');
      writer.untrack('dl-1', task: abandoned);
      final run = retry.run();
      await waitFor(() => retry.downloadedBytes > 0);
      writer.flush();
      expect(
        store.getDownload('dl-1')!.downloadedBytes,
        retry.downloadedBytes,
        reason: 'a task that was never tracked untracked the live one',
      );
      retry.cancel();
      await run;
    });

    test('an untracked task stops writing over the row', () async {
      // The scheduler builds a task (and tracks it here) before it
      // decides whether to run it. When the start is abandoned — a
      // retry replaced it, or the user cancelled while its factory was
      // building — the task never runs and must stop being written:
      // its snapshot says queued/0 bytes, and every tick wrote that
      // over the cancelled row, reviving a download nobody waits for.
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(
        store,
        checkpointInterval: const Duration(milliseconds: 10),
      );
      addTearDown(writer.dispose);
      store.upsertDownload(makeRecord(status: DownloadStatus.cancelled));
      final task = DownloadTask(
        transport: _FakeTransport(data: bytesOf(64)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: '/tmp', fileName: 'f.bin');
      writer.untrack('dl-1');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        store.getDownload('dl-1')!.status,
        DownloadStatus.cancelled,
        reason: 'the abandoned task kept writing its queued snapshot',
      );
    });

    test('a delete while the sink finalizes is not undone', () async {
      // The scheduler removes the job from its running set, then
      // awaits the sink rename before it announces completion. A
      // delete landing in that window removes the row from the store;
      // the writer used to fall back to its in-memory snapshot and
      // write the row straight back — a deleted download reappeared as
      // completed, and the UI was told so.
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      final task = DownloadTask(
        transport: _FakeTransport(data: bytesOf(64)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
      );
      writer.track(task, directory: '/tmp', fileName: 'f.bin');
      // What deleteDownload does, while the scheduler finalizes.
      store.deleteDownload('dl-1');
      writer.complete('dl-1');
      expect(
        store.getDownload('dl-1'),
        isNull,
        reason: 'the checkpoint writer resurrected a deleted download',
      );
    });
  });

  test(
    'flush before segment planning preserves the existing checkpoint',
    () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final writer = CheckpointWriter(store);
      addTearDown(writer.dispose);
      store.saveCheckpoint(
        makeRecord(downloadedBytes: 50).copyWith(eTag: '"old"'),
        [
          const SegmentRecord(
            downloadId: 'dl-1',
            segmentId: 0,
            start: 0,
            end: 1023,
            downloaded: 50,
          ),
        ],
      );
      final task = DownloadTask(
        transport: _FakeTransport(data: bytesOf(1024)),
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
      );
      writer.track(task, directory: '/tmp', fileName: 'f.bin');
      writer.flush();
      expect(store.getSegments('dl-1').map((s) => s.downloaded), [50]);
      expect(store.getDownload('dl-1')!.downloadedBytes, 50);
      expect(store.getDownload('dl-1')!.eTag, '"old"');
    },
  );

  group('Recovery', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('pdm-recovery-test-');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('resumes a consistent partial download', () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final record = makeRecord(directory: tempDir.path, downloadedBytes: 512);
      store.saveCheckpoint(record, [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 511,
          downloaded: 512,
        ),
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 1,
          start: 512,
          end: 1023,
          downloaded: 0,
        ),
      ]);
      await File(
        p.join(tempDir.path, 'f.bin.partial'),
      ).writeAsBytes(bytesOf(512));
      final decisions = Recovery(store).reconcile();
      expect(decisions.length, 1);
      expect(decisions[0].action, RecoveryAction.resume);
      expect(decisions[0].segments.length, 2);
    });

    test('restarts when the partial file is missing', () {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      store.upsertDownload(makeRecord(directory: tempDir.path));
      final decisions = Recovery(store).reconcile();
      expect(decisions.length, 1);
      expect(decisions[0].action, RecoveryAction.restart);
      expect(decisions[0].reason, contains('missing'));
    });

    test('restarts when the checkpoint is inconsistent', () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      store.saveCheckpoint(makeRecord(directory: tempDir.path), [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 511,
          downloaded: 800,
        ),
      ]);
      await File(
        p.join(tempDir.path, 'f.bin.partial'),
      ).writeAsBytes(bytesOf(512));
      final decisions = Recovery(store).reconcile();
      expect(decisions[0].action, RecoveryAction.restart);
      expect(decisions[0].reason, contains('inconsistent'));
    });

    test(
      'restarts when segments are unknown for a segmented download',
      () async {
        final store = DownloadStore.inMemory();
        addTearDown(store.close);
        store.upsertDownload(
          makeRecord(directory: tempDir.path, downloadedBytes: 512),
        );
        await File(
          p.join(tempDir.path, 'f.bin.partial'),
        ).writeAsBytes(bytesOf(512));
        final decisions = Recovery(store).reconcile();
        expect(decisions[0].action, RecoveryAction.restart);
      },
    );

    test('resumes a single-stream download without segments', () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      store.upsertDownload(
        makeRecord(
          directory: tempDir.path,
          downloadedBytes: 512,
          maxConnections: 1,
        ),
      );
      await File(
        p.join(tempDir.path, 'f.bin.partial'),
      ).writeAsBytes(bytesOf(512));
      final decisions = Recovery(store).reconcile();
      expect(decisions[0].action, RecoveryAction.resume);
      expect(decisions[0].segments.length, 1);
      expect(decisions[0].segments[0].downloaded, 512);
      expect(decisions[0].segments[0].end, isNull);
    });

    test(
      'does not adopt an existing destination for an unstarted row',
      () async {
        final store = DownloadStore.inMemory();
        addTearDown(store.close);
        final record = makeRecord(directory: tempDir.path, totalBytes: -1);
        store.upsertDownload(record);
        await File(record.destinationPath).writeAsBytes([9]);
        await File(record.partialPath).writeAsBytes([8]);

        expect(
          Recovery(store).reconcile().single.action,
          isNot(RecoveryAction.complete),
        );
        expect(store.getDownload(record.id)!.status, DownloadStatus.paused);
        expect(await File(record.destinationPath).readAsBytes(), [9]);
        expect(await File(record.partialPath).readAsBytes(), [8]);
      },
    );

    test(
      'reconciles publication interrupted before removing the work link',
      () async {
        final store = DownloadStore.inMemory();
        addTearDown(store.close);
        final record = makeRecord(
          directory: tempDir.path,
          status: DownloadStatus.downloading,
          downloadedBytes: 1024,
        ).copyWith(partialPath: p.join(tempDir.path, '.pdm-work.partial'));
        final data = bytesOf(1024);
        await File(record.partialPath).writeAsBytes(data);
        final link = await Process.run('ln', [
          record.partialPath,
          record.destinationPath,
        ]);
        expect(link.exitCode, 0, reason: '${link.stderr}');
        store.saveCheckpoint(record, [
          const SegmentRecord(
            downloadId: 'dl-1',
            segmentId: 0,
            start: 0,
            end: 1023,
            downloaded: 1024,
          ),
        ]);

        expect(
          Recovery(store).reconcile().single.action,
          RecoveryAction.complete,
        );
        expect(store.getDownload(record.id)!.status, DownloadStatus.completed);
        expect(await File(record.partialPath).exists(), isFalse);
        expect(await File(record.destinationPath).readAsBytes(), data);
      },
      skip: !(Platform.isLinux || Platform.isMacOS),
    );

    test('matching destination size alone does not prove completion', () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      store.upsertDownload(makeRecord(directory: tempDir.path));
      await File(p.join(tempDir.path, 'f.bin')).writeAsBytes(bytesOf(1024));
      final decisions = Recovery(store).reconcile();
      expect(decisions[0].action, RecoveryAction.restart);
      expect(store.getDownload('dl-1')!.status, DownloadStatus.paused);
    });

    test('a different destination does not invalidate a checkpoint', () async {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      final record = makeRecord(directory: tempDir.path, downloadedBytes: 512);
      store.saveCheckpoint(record, [
        const SegmentRecord(
          downloadId: 'dl-1',
          segmentId: 0,
          start: 0,
          end: 1023,
          downloaded: 512,
        ),
      ]);
      await File(record.destinationPath).writeAsBytes(bytesOf(1024));
      await File(record.partialPath).writeAsBytes(bytesOf(512, 1));
      expect(Recovery(store).reconcile().single.action, RecoveryAction.resume);
      expect(await File(record.partialPath).readAsBytes(), bytesOf(512, 1));
    });

    test('marks a corrupt record unrecoverable', () {
      final store = DownloadStore.inMemory();
      addTearDown(store.close);
      store.upsertDownload(makeRecord(directory: tempDir.path, url: ''));
      final decisions = Recovery(store).reconcile();
      expect(decisions[0].action, RecoveryAction.unrecoverable);
    });
  });

  group('DownloadTask resume', () {
    test('fetches only the missing ranges', () async {
      final data = bytesOf(1024);
      final transport = _FakeTransport(data: data);
      final sink = _MemorySink()..bytes.addAll(data.sublist(0, 512));
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
        resumeETag: '"v1"',
        resumeFrom: const [
          SegmentProgress(segmentId: 0, start: 0, end: 1023, downloaded: 512),
        ],
      );
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(sink.bytes, data);
      expect(transport.openedRanges.map((r) => r.start).toList(), [512]);
      expect(transport.openedRanges.map((r) => r.end).toList(), [1023]);
      expect(task.segments.length, 1);
      expect(task.segments[0].downloaded, 1024);
    });

    test('segments getter reports live progress', () async {
      final transport = _FakeTransport(
        data: bytesOf(4096),
        chunkDelay: const Duration(milliseconds: 50),
      );
      final task = DownloadTask(
        transport: transport,
        sink: _MemorySink(),
        url: Uri.parse('http://example.test/f.bin'),
        id: 'dl-1',
        maxConnections: 2,
        retryDelay: const Duration(milliseconds: 10),
      );
      final run = task.run();
      await waitFor(() => task.segments.any((s) => s.downloaded > 0));
      expect(task.segments.length, 2);
      expect(
        task.segments.fold(0, (sum, s) => sum + s.downloaded),
        task.downloadedBytes,
      );
      await run;
    });
  });
}
