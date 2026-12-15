import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:download_external/download_external.dart';
import 'package:pdm_engine/pdm_engine.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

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

class _TestServer {
  _TestServer({
    required this.data,
    this.chunkDelay = const Duration(milliseconds: 10),
    this.failFirst = 0,
    this.bodyRetryAfter,
    this.chunkSize = 256,
    this.eTag,
  });

  // Mutable on purpose: a test can swap the hosted file between
  // requests, so the same URL reports a different size.
  List<int> data;
  final Duration chunkDelay;
  final int failFirst;
  final String? bodyRetryAfter;
  var bodyRequests = 0;
  String? eTag;

  /// Bytes written per response flush. Must be large (64 KiB) for the
  /// client to see chunks arrive separately: Dart's HttpClient
  /// coalesces small writes into one chunk delivered at close time,
  /// so a pause issued after the first progress event would arrive
  /// after the download already finished.
  final int chunkSize;

  late HttpServer _server;
  var _requests = 0;

  /// Cookie header values seen, one per request, in arrival order.
  final cookiesSeen = <String?>[];

  /// Referer header values seen, one per request, in arrival order.
  final referersSeen = <String?>[];

  int get port => _server.port;

  /// How many requests this server has served (for proving which URL
  /// a download actually tried).
  int get requests => _requests;

  /// Path of every request served, in arrival order.
  final requestPaths = <String>[];
  final ranges = <String>[];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> close() async => _server.close();

  Future<void> _handle(HttpRequest request) async {
    _requests++;
    requestPaths.add(request.uri.path);
    cookiesSeen.add(request.headers.value('cookie'));
    referersSeen.add(request.headers.value('referer'));
    final response = request.response;
    if (_requests <= failFirst) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    response.headers.set('Accept-Ranges', 'bytes');
    if (eTag case final tag?) {
      response.headers.set('ETag', tag);
    }
    response.headers.contentType = ContentType.binary;
    if (request.method == 'HEAD') {
      response.headers.contentLength = data.length;
      await response.close();
      return;
    }
    bodyRequests++;
    if (bodyRetryAfter case final hint?) {
      response.statusCode = HttpStatus.serviceUnavailable;
      response.headers.set('Retry-After', hint);
      await response.close();
      return;
    }
    final range = request.headers.value('range');
    var start = 0;
    var end = data.length - 1;
    if (range != null) {
      ranges.add(range);
      final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (match != null) {
        start = int.parse(match.group(1)!);
        end = match.group(2)!.isEmpty
            ? data.length - 1
            : int.parse(match.group(2)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          'Content-Range',
          'bytes $start-$end/${data.length}',
        );
      }
    }
    response.headers.contentLength = end - start + 1;
    var offset = start;
    while (offset <= end) {
      await Future<void>.delayed(chunkDelay);
      final next = (offset + chunkSize - 1).clamp(0, end);
      response.add(data.sublist(offset, next + 1));
      // Flush per chunk: without this the response is buffered and the
      // client receives everything at once, so a pause issued after the
      // first progress event arrives after the download already finished.
      await response.flush();
      offset = next + 1;
    }
    await response.close();
  }
}

Future<DownloadInfo> waitForInfo(
  PdmEngine engine,
  String id,
  bool Function(DownloadInfo) matches, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final downloads = await engine.listDownloads();
    final found = downloads.where((d) => d.id == id).toList();
    if (found.isNotEmpty && matches(found.first)) {
      return found.first;
    }
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('timed out waiting for $id');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// A yt-dlp downloader whose pause waits for the test before it
/// reaches the real implementation, so the run can finish while the
/// engine is still awaiting the pause.
class _StallingPauseDownloader extends YtDlpDownloader {
  _StallingPauseDownloader({
    required super.ytDlpPath,
    required super.ffmpegDir,
    required this.onPause,
  });

  final Future<void> Function(String downloadId) onPause;

  @override
  Future<void> pause(String downloadId) async {
    await onPause(downloadId);
    return super.pause(downloadId);
  }
}

/// The cancel twin of [_StallingPauseDownloader]: the test holds the
/// downloader's cancel so the run can finish while the engine awaits.
class _StallingCancelDownloader extends YtDlpDownloader {
  _StallingCancelDownloader({
    required super.ytDlpPath,
    required super.ffmpegDir,
    required this.onCancel,
  });

  final Future<void> Function(String downloadId) onCancel;

  @override
  Future<void> cancel(String downloadId) async {
    await onCancel(downloadId);
    return super.cancel(downloadId);
  }
}

/// Like [_StallingCancelDownloader], but faithful to the production
/// downloader: the real cancel starts the teardown immediately (sets
/// cancelled and kills the process) and only then does the test get
/// to hold the engine's await. A test uses this to issue another
/// action while the engine is waiting for a run that is already
/// stopping.
class _DeferredCancelDownloader extends YtDlpDownloader {
  _DeferredCancelDownloader({
    required super.ytDlpPath,
    required super.ffmpegDir,
    required this.onCancel,
  });

  final Future<void> Function(String downloadId) onCancel;

  @override
  Future<void> cancel(String downloadId) async {
    final stopping = super.cancel(downloadId);
    await onCancel(downloadId);
    await stopping;
  }
}

/// A downloader whose runs never emit on their own: the test drives
/// the event streams. Cancelling one run's subscription drops a
/// terminal event on the *other* run, which is what a real run does
/// when its process exits while dispose() drains the subscriptions.
class _ScriptedDownloader extends YtDlpDownloader {
  _ScriptedDownloader({required super.ytDlpPath, required super.ffmpegDir});

  final controllers = <String, StreamController<DownloadEvent>>{};
  final outputTemplates = <String, String>{};

  @override
  Stream<DownloadEvent> start({
    required String downloadId,
    required String url,
    required String outputTemplate,
    bool reportFinishedOnStop = false,
    bool directPlaylist = false,
    String? format,
    String? cookie,
    String? referrer,
  }) {
    final controller = StreamController<DownloadEvent>.broadcast(
      onCancel: () {
        // Delivered while the engine is mid-way through draining its
        // subscriptions: resolving it prunes this download's entry.
        for (final entry in controllers.entries) {
          if (entry.key != downloadId && !entry.value.isClosed) {
            entry.value.add(
              DownloadEvent.stateChanged(
                downloadId: entry.key,
                status: DownloadStatus.paused,
              ),
            );
          }
        }
      },
    );
    controllers[downloadId] = controller;
    outputTemplates[downloadId] = outputTemplate;
    return controller.stream;
  }
}

/// A downloader that appends the URL it was asked to fetch to
/// [logPath], so a test can prove which URL a run actually used.
class _UrlLoggingDownloader extends YtDlpDownloader {
  _UrlLoggingDownloader({
    required super.ytDlpPath,
    required super.ffmpegDir,
    required this.logPath,
  });

  final String logPath;

  @override
  Stream<DownloadEvent> start({
    required String downloadId,
    required String url,
    required String outputTemplate,
    bool reportFinishedOnStop = false,
    bool directPlaylist = false,
    String? format,
    String? cookie,
    String? referrer,
  }) {
    File(logPath).writeAsStringSync('$url\n', mode: FileMode.append);
    return super.start(
      downloadId: downloadId,
      url: url,
      outputTemplate: outputTemplate,
      reportFinishedOnStop: reportFinishedOnStop,
      directPlaylist: directPlaylist,
      format: format,
      cookie: cookie,
      referrer: referrer,
    );
  }
}

/// A downloader that appends a line to [logPath] every time the engine
/// asks it to start a run, so a test can count the processes spawned
/// even when they are killed before any event is observed.
class _LoggingStartDownloader extends YtDlpDownloader {
  _LoggingStartDownloader({
    required super.ytDlpPath,
    required super.ffmpegDir,
    required this.logPath,
  });

  final String logPath;

  String? outputTemplateUsed;

  @override
  Stream<DownloadEvent> start({
    required String downloadId,
    required String url,
    required String outputTemplate,
    bool reportFinishedOnStop = false,
    bool directPlaylist = false,
    String? format,
    String? cookie,
    String? referrer,
  }) {
    outputTemplateUsed = outputTemplate;
    File(logPath).writeAsStringSync('run\n', mode: FileMode.append);
    return super.start(
      downloadId: downloadId,
      url: url,
      outputTemplate: outputTemplate,
      reportFinishedOnStop: reportFinishedOnStop,
      directPlaylist: directPlaylist,
      format: format,
      cookie: cookie,
      referrer: referrer,
    );
  }
}

// The real downloader sees exit only when the test releases this process.
class _SlowStopProcess implements Process {
  final exit = Completer<int>();

  @override
  Future<int> get exitCode => exit.future;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StoppableMediaProcess extends _SlowStopProcess {
  @override
  Stream<List<int>> get stdout => Stream.value(
    '[download] 10.0% of 100.00MiB at 1.00MiB/s ETA 01:30\n'.codeUnits,
  );

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!super.exit.isCompleted) super.exit.complete(1);
    return true;
  }
}

// Places a competing file between the name check and the atomic move,
// and leaves a real, nonempty witness directory that cannot be removed.
final class _PublicationRace extends IOOverrides {
  _PublicationRace(this.directory, this.competingFile);

  final String directory;
  final File competingFile;
  File? blocker;
  var armed = false;

  @override
  Directory createDirectory(String path) {
    final dir = super.createDirectory(path);
    if (!armed || path != directory || blocker != null) return dir;
    return _OnCreateTemp(dir, (created) {
      competingFile.writeAsStringSync('competing file');
      blocker = File(p.join(created.path, 'keep'))..writeAsStringSync('keep');
    });
  }
}

class _OnCreateTemp implements Directory {
  _OnCreateTemp(this.directory, this.onCreate);

  final Directory directory;
  final void Function(Directory) onCreate;

  @override
  Directory createTempSync([String? prefix]) {
    final created = directory.createTempSync(prefix);
    if (prefix == '.pdm-publish-') onCreate(created);
    return created;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('parseCliArgs flags', () {
    const url = 'http://example.test/f.bin';

    test('download captures --dir, --connections, --db and --limit', () {
      final result = parseCliArgs([
        'download',
        url,
        '--dir',
        '/tmp/x',
        '--connections',
        '2',
        '--db',
        '/tmp/p.db',
        '--limit',
        '1024',
      ]);
      expect(result.command, 'download');
      expect(result.url, url);
      expect(result.directory, '/tmp/x');
      expect(result.maxConnections, 2);
      expect(result.databasePath, '/tmp/p.db');
      expect(result.globalLimitBytesPerSecond, 1024);
    });

    test('download flags default to null', () {
      final result = parseCliArgs(['download', url]);
      expect(result.directory, isNull);
      expect(result.maxConnections, isNull);
      expect(result.databasePath, isNull);
      expect(result.globalLimitBytesPerSecond, isNull);
    });
  });

  group('PdmEngine', () {
    late Directory tempDir;
    late _TestServer server;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('pdm-engine-test-');
    });

    tearDown(() async {
      // The engine's dispose returns before cancelled tasks finish
      // unwinding, so a file can still appear in the temp dir after
      // dispose. Retry the delete briefly instead of failing the
      // test on this teardown race; a genuine failure still throws.
      for (var attempt = 0; attempt < 10; attempt++) {
        if (!await tempDir.exists()) return;
        try {
          await tempDir.delete(recursive: true);
          return;
        } on FileSystemException {
          if (attempt == 9) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    PdmEngine openEngine({
      int maxConcurrent = 3,
      int maxConnections = 8,
      ExternalTools? externalTools,
      Future<ExternalTools> Function()? resolveExternalTools,
      YtDlpDownloader? ytDlpDownloader,
    }) {
      return PdmEngine.open(
        config: EngineConfig(
          downloadDirectory: tempDir.path,
          maxConcurrentDownloads: maxConcurrent,
          maxConnectionsPerDownload: maxConnections,
        ),
        databasePath: p.join(tempDir.path, 'pdm.db'),
        externalTools: externalTools,
        resolveExternalTools: resolveExternalTools,
        ytDlpDownloader: ytDlpDownloader,
      );
    }

    Future<String> makeFakeYtDlp(String script) async {
      final file = File(p.join(tempDir.path, 'yt-dlp'));
      await file.writeAsString(script);
      await Process.run('chmod', ['+x', file.path]);
      return file.path;
    }

    Future<void> startServer({
      required List<int> data,
      Duration chunkDelay = const Duration(milliseconds: 10),
      int failFirst = 0,
      int chunkSize = 256,
      String? eTag,
    }) async {
      server = _TestServer(
        data: data,
        chunkDelay: chunkDelay,
        failFirst: failFirst,
        chunkSize: chunkSize,
        eTag: eTag,
      );
      await server.start();
      addTearDown(server.close);
    }

    const selected = 'bv[height=720]+ba/b[height=720]/bv[height=720]';
    test(
      'a paused HLS job recovers and publishes its full dotted title',
      () async {
        const url = 'https://media.example/watch?stream=1';
        const title = 'Bài 3.1';
        final occupied = File(p.join(tempDir.path, '$title.mp4'))
          ..writeAsStringSync('keep');
        final argsLog = p.join(tempDir.path, 'argv.txt');
        final fake = await makeFakeYtDlp('''#!/bin/sh
printf '%s\\n' "\$@" > '$argsLog'
while [ "\$1" != '-o' ]; do shift; done
output="\$(dirname "\$2")/media.mp4"
printf 'synthetic media' > "\$output"
printf '%s\\n' "\$output"
''');
        PdmEngine open() => openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        final first = open();
        late String id;
        try {
          final info = await first.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: p.join(tempDir.path, '$title.m3u8'),
              paused: true,
              conflictPolicy: FileConflictPolicy.rename,
              ytDlpFormat: selected,
              streamKind: StreamKind.hls,
            ),
          );
          id = info.id;
          expect(id, startsWith('yt-'));
          expect(info.status, DownloadStatus.paused);
        } finally {
          await first.dispose();
        }
        final recovered = open();
        addTearDown(recovered.dispose);
        expect(File(argsLog).existsSync(), isFalse);
        final finished = recovered.events
            .where((e) => e is DownloadCompleted)
            .cast<DownloadCompleted>()
            .first
            .timeout(const Duration(seconds: 5));
        await recovered.resumeDownload(id);
        final done = await finished;
        expect(done.downloadId, id);
        expect(done.filePath, p.join(tempDir.path, '$title (1).mp4'));
        expect(occupied.readAsStringSync(), 'keep');
        expect(File(done.filePath).readAsStringSync(), 'synthetic media');
        final argv = File(argsLog).readAsLinesSync();
        expect(
          argv.where((arg) => arg == '--force-generic-extractor'),
          hasLength(1),
        );
        expect(argv, contains(selected));
        expect(argv.last, url);
      },
      skip: Platform.isWindows,
    );

    for (final kind in StreamKind.values) {
      test(
        'an active ${kind.name} job can pause, resume, and cancel',
        () async {
          const url = 'https://media.example/manifest?stream=1';
          final destination = p.join(tempDir.path, 'stream');
          final runs = <List<String>>[];
          final downloader = YtDlpDownloader(
            ytDlpPath: 'unused',
            ffmpegDir: tempDir.path,
            processStarter: (_, args) async {
              runs.add(args);
              final template = args[args.indexOf('-o') + 1];
              File('$template.part').writeAsStringSync('incomplete media');
              return _StoppableMediaProcess();
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);

          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: destination,
              streamKind: kind,
              ytDlpFormat: selected,
            ),
          );
          expect(info.id, startsWith('yt-'));
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          expect(runs, hasLength(1));
          final template = runs.single[runs.single.indexOf('-o') + 1];
          final partial = File('$template.part');
          await engine.pauseDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.paused,
          );
          expect(partial.existsSync(), isTrue);

          await engine.resumeDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          expect(runs, hasLength(2));
          for (final args in runs) {
            expect(args, contains('--force-generic-extractor'));
            expect(args, contains(selected));
            expect(args.last, url);
          }
          expect(runs.last[runs.last.indexOf('-o') + 1], template);

          await engine.cancelDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.cancelled,
          );
          await waitFor(
            () => seen.whereType<DownloadStateChanged>().any(
              (e) =>
                  e.downloadId == info.id &&
                  e.status == DownloadStatus.cancelled,
            ),
          );
          expect(
            seen
                .whereType<DownloadStateChanged>()
                .where((e) => e.downloadId == info.id)
                .map((e) => e.status),
            containsAllInOrder([
              DownloadStatus.paused,
              DownloadStatus.queued,
              DownloadStatus.cancelled,
            ]),
          );
          expect(seen.whereType<DownloadCompleted>(), isEmpty);
          expect(partial.parent.existsSync(), isFalse);
          expect(
            Directory(
              tempDir.path,
            ).listSync().where((e) => p.basename(e.path).startsWith('stream')),
            isEmpty,
          );
        },
      );
    }

    for (final changeUrl in [false, true]) {
      test(
        'keeps direct playlist mode on ${changeUrl ? 'URL change' : 'retry'}',
        () async {
          const url = 'https://media.example/manifest?sig=old';
          const replacement = 'https://media.example/manifest?sig=new';
          final argsLog = p.join(tempDir.path, 'argv.txt');
          final fake = await makeFakeYtDlp('''#!/bin/sh
printf '%s\\n' "\$@" > '$argsLog'
exit 1
''');
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: p.join(tempDir.path, 'stream'),
              paused: true,
              ytDlpFormat: selected,
              streamKind: StreamKind.dash,
            ),
          );
          final failed = engine.events
              .where((e) => e is DownloadFailed)
              .first
              .timeout(const Duration(seconds: 5));
          if (changeUrl) {
            await engine.changeUrl(info.id, replacement);
            await engine.resumeDownload(info.id);
          } else {
            await engine.retryDownload(info.id);
          }
          await failed;
          final argv = File(argsLog).readAsLinesSync();
          expect(argv, contains('--force-generic-extractor'));
          expect(argv, contains(selected));
          expect(argv.last, changeUrl ? replacement : url);
        },
        skip: Platform.isWindows,
      );
    }

    test('downloads a file end to end', () async {
      final data = bytesOf(4096);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 2);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      expect(info.status, DownloadStatus.queued);
      expect(info.createdAt, isNotNull);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 4096);
      expect(done.totalBytes, 4096);
      final file = File(p.join(tempDir.path, 'f.bin'));
      expect(await file.exists(), isTrue);
      expect(await file.readAsBytes(), data);
      final downloads = await engine.listDownloads();
      expect(downloads.length, 1);
      expect(downloads.first.id, info.id);
      expect(downloads.first.createdAt, isNotNull);
      expect(
        DateTime.now().difference(downloads.first.createdAt!).inSeconds.abs(),
        lessThan(60),
      );
    });

    for (final (tag, sameResource, resumes, overwrite) in [
      ('"old"', true, true, false),
      ('"new"', true, false, false),
      ('W/"old"', true, false, false),
      ('"old", "other"', true, false, false),
      (null, true, false, false),
      ('"old"', false, false, false),
      ('"old"', true, true, true),
    ]) {
      test('recovery ${resumes ? 'resumes' : 'restarts'} with ETag $tag '
          '(same resource: $sameResource, overwrite: $overwrite)', () async {
        final fresh = bytesOf(4096, resumes ? 0 : 1);
        await startServer(data: fresh, eTag: tag);
        final url = 'http://127.0.0.1:${server.port}/f.bin';
        final record = DownloadRecord(
          id: 'dl-1',
          url: url,
          finalUrl: sameResource ? url : '$url.old',
          fileName: 'f.bin',
          directory: tempDir.path,
          status: DownloadStatus.downloading,
          totalBytes: 4096,
          downloadedBytes: 2048,
          eTag: tag == '"old", "other"' ? tag : '"old"',
          partialPath: p.join(tempDir.path, '.pdm-test.partial'),
          overwrite: overwrite,
          maxConnections: 1,
        );
        if (overwrite) {
          await File(record.destinationPath).writeAsBytes([9, 8, 7]);
        }
        await File(record.partialPath).writeAsBytes(bytesOf(2048));
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.saveCheckpoint(record, [
          SegmentRecord(
            downloadId: record.id,
            segmentId: 0,
            start: 0,
            end: 4095,
            downloaded: 2048,
          ),
        ]);
        store.close();

        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final settled = await waitForInfo(
          engine,
          record.id,
          (d) =>
              d.status == DownloadStatus.completed ||
              d.status == DownloadStatus.failed,
        );
        expect(
          settled.status,
          DownloadStatus.completed,
          reason: settled.errorMessage,
        );
        expect(await File(record.destinationPath).readAsBytes(), fresh);
        final strongTag = tag == '"old"' || tag == '"new"';
        expect(server.ranges, [
          if (strongTag) ...[
            'bytes=0-0',
            resumes ? 'bytes=2048-4095' : 'bytes=0-4095',
          ],
        ]);
      });
    }

    test(
      'resolving a handoff survives restart and fences a late create',
      () async {
        final request = CreateDownloadRequest(
          url: 'https://example.invalid/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
          conflictPolicy: FileConflictPolicy.rename,
        );
        final first = openEngine(maxConcurrent: 0);
        addTearDown(first.dispose);
        final id = await first.createDownloadOnce('handoff-1', request);
        await first.dispose();
        final second = openEngine(maxConcurrent: 0);
        addTearDown(second.dispose);
        expect(await second.createDownloadOnce('handoff-1', request), id);
        expect(second.resolveDownloadHandoff('handoff-1'), id);
        expect(second.resolveDownloadHandoff('handoff-2'), isNull);
        await expectLater(
          second.createDownloadOnce('handoff-2', request),
          throwsA(
            isA<DownloadError>().having(
              (e) => e.code,
              'code',
              'handoff-released',
            ),
          ),
        );
        expect(await second.listDownloads(), hasLength(1));
      },
    );

    test(
      'expired handoff receipts are pruned without accepting an old create again',
      () async {
        final dbPath = p.join(tempDir.path, 'pdm.db');
        final oldTime = DateTime.now()
            .subtract(const Duration(days: 45))
            .millisecondsSinceEpoch;
        final accepted = 'h1:$oldTime:accepted';
        final released = 'h1:$oldTime:released';
        final legacy = 'old-extension-id';
        final store = DownloadStore.open(dbPath);
        try {
          store.resolveHandoff(released);
          store.saveAcceptedHandoff(
            accepted,
            DownloadRecord(
              id: 'dl-1',
              url: 'https://example.invalid/f.bin',
              fileName: 'f.bin',
              directory: tempDir.path,
              status: DownloadStatus.paused,
            ),
          );
          store.resolveHandoff(legacy);
        } finally {
          store.close();
        }
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final request = CreateDownloadRequest(
          url: 'https://example.invalid/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
          conflictPolicy: FileConflictPolicy.rename,
        );
        final expired = isA<DownloadError>().having(
          (e) => e.code,
          'code',
          'handoff-expired',
        );
        for (final handoff in [accepted, released]) {
          expect(
            () => engine.resolveDownloadHandoff(handoff),
            throwsA(expired),
          );
          await expectLater(
            engine.createDownloadOnce(handoff, request),
            throwsA(expired),
          );
        }
        expect(engine.resolveDownloadHandoff(legacy), isNull);
        expect(await engine.listDownloads(), hasLength(1));

        final db = sqlite3.open(dbPath);
        try {
          expect(
            db
                .select('SELECT id FROM browser_handoffs')
                .map((row) => row['id']),
            [legacy],
          );
        } finally {
          db.close();
        }
      },
    );

    test(
      'startup cleans an orphan witness without claiming the final file',
      () async {
        final dbPath = p.join(tempDir.path, 'pdm.db');
        DownloadStore.open(dbPath).close();
        final proof = Directory(p.join(tempDir.path, '.pdm-publish-orphan'))
          ..createSync();
        final witness = File(p.join(proof.path, 'file'))
          ..writeAsStringSync('old proof');
        final target = File(p.join(tempDir.path, 'f.bin'))
          ..writeAsStringSync('keep');
        final db = sqlite3.open(dbPath);
        try {
          db.execute('PRAGMA foreign_keys = OFF');
          db.execute('INSERT INTO publications VALUES (?, ?, ?, ?, ?)', [
            'missing',
            p.join(tempDir.path, '.pdm-lost.partial'),
            witness.path,
            target.path,
            4,
          ]);
        } finally {
          db.close();
        }
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        expect(await engine.listDownloads(), isEmpty);
        expect(proof.existsSync(), isFalse);
        expect(target.readAsStringSync(), 'keep');
      },
    );

    test(
      'delete preserves cleanup of a blocked witness across restart',
      () async {
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final target = p.join(tempDir.path, 'f.bin');
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.invalid/f.bin',
            destination: target,
            paused: true,
          ),
        );
        final proof = Directory(p.join(tempDir.path, '.pdm-publish-blocked'))
          ..createSync();
        final witness = File(p.join(proof.path, 'file'))
          ..writeAsStringSync('old proof');
        final blocker = File(p.join(proof.path, 'keep'))
          ..writeAsStringSync('block cleanup');
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        try {
          store.savePublication(
            info.id,
            partialPath: store.getDownload(info.id)!.partialPath,
            witnessPath: witness.path,
            destinationPath: target,
            length: 9,
          );
        } finally {
          store.close();
        }
        await engine.deleteDownload(info.id);
        expect(await engine.listDownloads(), isEmpty);
        expect(blocker.readAsStringSync(), 'block cleanup');
        await engine.dispose();
        blocker.deleteSync();
        final reopened = openEngine(maxConcurrent: 0);
        addTearDown(reopened.dispose);
        expect(proof.existsSync(), isFalse);
      },
    );

    test(
      'startup recovers a published file after the partial was renamed',
      () async {
        final dbPath = p.join(tempDir.path, 'pdm.db');
        final work = Directory(p.join(tempDir.path, '.pdm-publish-test'))
          ..createSync();
        final witness = File(p.join(work.path, 'file'))
          ..writeAsBytesSync([1, 2, 3]);
        final target = p.join(tempDir.path, 'f.bin');
        // Symbolic links are not used for publication; move the file out
        // and hard-link it back to model the two names for one inode.
        witness.renameSync(target);
        final ln = Process.runSync('ln', [target, witness.path]);
        expect(ln.exitCode, 0, reason: ln.stderr.toString());
        final store = DownloadStore.open(dbPath);
        store.upsertDownload(
          DownloadRecord(
            id: 'dl-1',
            url: 'https://example.invalid/f.bin',
            fileName: 'f.bin',
            directory: tempDir.path,
            partialPath: p.join(tempDir.path, '.pdm-lost.partial'),
            status: DownloadStatus.downloading,
          ),
        );
        store.savePublication(
          'dl-1',
          partialPath: p.join(tempDir.path, '.pdm-lost.partial'),
          witnessPath: witness.path,
          destinationPath: target,
          length: 3,
        );
        store.close();
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final recovered = (await engine.listDownloads()).single;
        expect(recovered.status, DownloadStatus.completed);
        expect(recovered.downloadedBytes, 3);
        expect(File(target).readAsBytesSync(), [1, 2, 3]);
        expect(witness.existsSync(), isFalse);
      },
      skip: Platform.isWindows ? 'POSIX hard-link fixture' : false,
    );

    test(
      'startup recovers the actual published yt-dlp name from its witness',
      () async {
        final work = Directory(p.join(tempDir.path, '.pdm-media-test'))
          ..createSync();
        final proof = Directory(p.join(tempDir.path, '.pdm-publish-test'))
          ..createSync();
        final target = File(p.join(tempDir.path, 'live (1).mp4'))
          ..writeAsBytesSync([1, 2, 3]);
        final witness = p.join(proof.path, 'file');
        final ln = Process.runSync('ln', [target.path, witness]);
        expect(ln.exitCode, 0, reason: ln.stderr.toString());
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.upsertDownload(
          DownloadRecord(
            id: 'dl-1',
            url: 'https://example.invalid/live.m3u8',
            fileName: 'live.m3u8',
            directory: tempDir.path,
            partialPath: work.path,
            status: DownloadStatus.downloading,
            renameDestination: true,
          ),
        );
        store.savePublication(
          'dl-1',
          partialPath: p.join(work.path, 'media.mp4'),
          witnessPath: witness,
          destinationPath: target.path,
          length: 3,
        );
        store.close();
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final recovered = (await engine.listDownloads()).single;
        expect(recovered.status, DownloadStatus.completed);
        expect(recovered.fileName, 'live (1).mp4');
        expect(target.readAsBytesSync(), [1, 2, 3]);
        expect(work.existsSync(), isFalse);
      },
      skip: Platform.isWindows ? 'POSIX hard-link fixture' : false,
    );

    test(
      'quit preserves running HTTP downloads for startup recovery',
      () async {
        await startServer(
          data: bytesOf(512 * 1024),
          chunkDelay: const Duration(milliseconds: 200),
          chunkSize: 64 * 1024,
        );
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(engine, info.id, (d) => d.downloadedBytes > 0);
        await engine.dispose();

        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        addTearDown(store.close);
        expect(store.getDownload(info.id)!.status, DownloadStatus.queued);
        expect(store.getSegments(info.id).single.downloaded, greaterThan(0));
      },
    );

    test('quit does not wait for an unanswered HTTP probe', () async {
      final probe = Completer<HttpRequest>();
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = http.listen(probe.complete);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      addTearDown(() async {
        await http.close(force: true);
        await subscription.cancel();
      });
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${http.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      expect(
        (await probe.future.timeout(const Duration(seconds: 2))).method,
        'HEAD',
      );

      await engine.dispose().timeout(const Duration(seconds: 2));

      final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
      addTearDown(store.close);
      expect(store.getDownload(info.id)!.status, DownloadStatus.queued);
    });

    test('recovery leaves a legacy partial untouched and restarts', () async {
      final fresh = bytesOf(4096, 1);
      final old = bytesOf(2048);
      await startServer(data: fresh, eTag: '"v1"');
      final record = DownloadRecord(
        id: 'dl-1',
        url: 'http://127.0.0.1:${server.port}/f.bin',
        fileName: 'f.bin',
        directory: tempDir.path,
        status: DownloadStatus.downloading,
        totalBytes: 4096,
        downloadedBytes: 2048,
        eTag: '"v1"',
        maxConnections: 1,
      );
      final partial = await File(record.partialPath).writeAsBytes(old);
      final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
      store.saveCheckpoint(record, [
        SegmentRecord(
          downloadId: record.id,
          segmentId: 0,
          start: 0,
          end: 4095,
          downloaded: 2048,
        ),
      ]);
      store.close();

      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      await waitForInfo(
        engine,
        record.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(await partial.readAsBytes(), old);
      expect(await File(record.destinationPath).readAsBytes(), fresh);
      expect(server.ranges, ['bytes=0-0', 'bytes=0-4095']);
    });

    test('a new download does not consume an unrelated partial', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final partial = await File(
        p.join(tempDir.path, 'f.bin.partial'),
      ).writeAsBytes([9, 8, 7]);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          conflictPolicy: FileConflictPolicy.overwrite,
        ),
      );
      final settled = await waitForInfo(
        engine,
        info.id,
        (d) =>
            d.status == DownloadStatus.completed ||
            d.status == DownloadStatus.failed,
      );
      expect(settled.status, DownloadStatus.completed);
      expect(await partial.readAsBytes(), [9, 8, 7]);
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });

    test('probeUrl returns the file name and size', () async {
      final data = bytesOf(4096);
      await startServer(data: data);
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final probe = await engine.probeUrl(
        'http://127.0.0.1:${server.port}/f.bin',
      );
      expect(probe.fileName, 'f.bin');
      expect(probe.totalBytes, 4096);
    });

    test('create and probe reject HTTP URLs without a host', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final invalidUrl = throwsA(
        isA<DownloadError>().having((e) => e.code, 'code', 'invalid-url'),
      );
      await expectLater(engine.probeUrl('https:///file'), invalidUrl);
      await expectLater(
        engine.createDownload(
          CreateDownloadRequest(
            url: 'https:///file',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        ),
        invalidUrl,
      );
      expect(await engine.listDownloads(), isEmpty);
    });

    test('probeUrl rejects a non-http URL', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      expect(
        engine.probeUrl('ftp://example.com/f.bin'),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'invalid-url'),
        ),
      );
    });

    test(
      'probeUrl reports a playlist size as unknown without probing',
      () async {
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        // A dead port: the probe must not touch the network for playlists.
        final probe = await engine.probeUrl('http://127.0.0.1:9/stream.m3u8');
        expect(probe.fileName, 'stream.m3u8');
        expect(probe.totalBytes, -1);
      },
    );

    test('createDownload with paused stays paused until resumed', () async {
      final data = bytesOf(4096);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      expect(info.status, DownloadStatus.paused);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final listed = await engine.listDownloads();
      final row = listed.firstWhere((d) => d.id == info.id);
      expect(row.status, DownloadStatus.paused);
      expect(row.downloadedBytes, 0);
      expect(File(p.join(tempDir.path, 'f.bin')).existsSync(), isFalse);
      await engine.resumeDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 4096);
    });

    test('pauses and resumes a download', () async {
      final data = bytesOf(262144);
      await startServer(
        data: data,
        chunkDelay: const Duration(milliseconds: 20),
        chunkSize: 65536,
      );
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      // Wait for the first progress event: the store only learns about
      // progress from the checkpoint writer (1s interval), which is
      // slower than this download.
      final started = Completer<void>();
      final subscription = engine.events.listen((event) {
        event.when(
          progress: (eventId, downloaded, total, speed) {
            if (eventId == info.id && downloaded > 0 && !started.isCompleted) {
              started.complete();
            }
          },
          stateChanged: (eventId, status) {},
          completed: (eventId, filePath) {},
          failed: (eventId, code, message) {},
        );
      });
      addTearDown(subscription.cancel);
      await started.future.timeout(const Duration(seconds: 10));
      await engine.pauseDownload(info.id);
      final paused = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.paused && d.downloadedBytes > 0,
      );
      expect(paused.downloadedBytes, lessThan(262144));
      await engine.resumeDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });

    test('pauseDownload on a completed download is a no-op', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await engine.pauseDownload(info.id);
      // The status write is synchronous inside pauseDownload, so a
      // short settle is enough to catch any async side effect too.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(after.status, DownloadStatus.completed);
      expect(File(p.join(tempDir.path, 'f.bin')).existsSync(), isTrue);
    });

    test('resumeDownload on a completed download is a no-op', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await engine.resumeDownload(info.id);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(after.status, DownloadStatus.completed);
      expect(File(p.join(tempDir.path, 'f.bin')).existsSync(), isTrue);
    });

    test('pauseDownload on a failed download is a no-op', () async {
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 100);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      await engine.pauseDownload(info.id);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(after.status, DownloadStatus.failed);
    });

    test('resumeDownload on a failed download is a no-op', () async {
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 100);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      await engine.resumeDownload(info.id);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(after.status, DownloadStatus.failed);
    });

    test(
      'resumeDownload on a downloading download does not reset it to queued',
      () async {
        // 10 MiB at 64 KiB / 20 ms takes ~3.2 s, so the download is
        // still running after the checkpoint writer (1 s interval)
        // first records it as downloading.
        final data = bytesOf(10 * 1024 * 1024);
        await startServer(
          data: data,
          chunkDelay: const Duration(milliseconds: 20),
          chunkSize: 65536,
        );
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        // Wait until the checkpoint writer has recorded the download as
        // downloading: the stored record lags the live task, so a resume
        // issued earlier would see a queued record either way.
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.downloading,
        );
        await engine.resumeDownload(info.id);
        // Read back immediately: the status write inside resumeDownload
        // is synchronous, so any reset to queued is visible now, before
        // the writer's next tick can flip it back to downloading.
        final after = (await engine.listDownloads()).firstWhere(
          (d) => d.id == info.id,
        );
        expect(after.status, DownloadStatus.downloading);
      },
    );

    test('resumes a paused download after a restart', () async {
      // Slow enough that the download is still running when the
      // checkpoint writer (1 s interval) first reports progress:
      // pausing a download that already finished is a no-op, so a
      // fast file would never reach the paused state this test needs.
      final data = bytesOf(10 * 1024 * 1024);
      await startServer(
        data: data,
        chunkDelay: const Duration(milliseconds: 50),
        chunkSize: 65536,
      );
      final first = openEngine(maxConnections: 2);
      final info = await first.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(first, info.id, (d) => d.downloadedBytes > 0);
      await first.pauseDownload(info.id);
      await waitForInfo(
        first,
        info.id,
        (d) => d.status == DownloadStatus.paused,
      );
      await first.dispose();
      final second = openEngine(maxConnections: 2);
      addTearDown(second.dispose);
      // A paused download stays paused across a restart by design, so
      // resume it explicitly: the old test only passed because pausing
      // a finished download rewrote it to paused and recovery then
      // completed it from the file already on disk.
      await second.resumeDownload(info.id);
      await waitForInfo(
        second,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
      final downloads = await second.listDownloads();
      expect(downloads.length, 1);
      expect(downloads.first.id, info.id);
    });

    test('cancelling a failed native download announces cancelled', () async {
      // The row menu offers Cancel on a failed download to dismiss the
      // error. The scheduler already dropped that job, so its cancel()
      // is a silent no-op: without an engine event the store says
      // cancelled while the UI stays on Failed.
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 1);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      final seen = <DownloadEvent>[];
      final subscription = engine.events.listen(seen.add);
      addTearDown(subscription.cancel);
      await engine.cancelDownload(info.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(after.status, DownloadStatus.cancelled);
      expect(
        seen.whereType<DownloadStateChanged>().map((e) => e.status),
        contains(DownloadStatus.cancelled),
        reason: 'the store says cancelled but the UI was never told',
      );
    });

    test('a cancel during a failed start leaves the row cancelled', () async {
      // The scheduler holds the job as "starting" while the factory
      // builds the task. A cancel in that window (and the cancelled
      // event that announces it) can land before the factory fails —
      // here the destination directory cannot be created. The failure
      // of a start nobody waits for any more must not overwrite the
      // row the user just cancelled with Failed.
      final data = bytesOf(1024);
      await startServer(data: data);
      final engine = openEngine();
      addTearDown(engine.dispose);
      // A regular file where the destination directory should be: the
      // sink factory cannot create the directory and throws.
      final blocker = File(p.join(tempDir.path, 'blocker'))
        ..writeAsStringSync('not a directory');
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(blocker.path, 'f.bin'),
        ),
      );
      await engine.cancelDownload(info.id);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(
        after.status,
        DownloadStatus.cancelled,
        reason: 'the failed factory overwrote the cancelled row',
      );
    });

    test('a cancel during the start window does not revive the row', () async {
      // The factory builds the task (and registers it with the
      // checkpoint writer) before the scheduler decides whether to run
      // it. A cancel in that window throws the built task away without
      // running it — and the writer kept ticking the abandoned task's
      // snapshot, writing `queued` over the cancelled row every second.
      // The row came back as a download waiting to start, and the next
      // startup's recovery downloaded it again.
      //
      // The cancel must land while the factory is genuinely inside its
      // await, or the task is never tracked and the test proves
      // nothing. Cancel synchronously after createDownload: the engine's
      // id space is deterministic ('dl-1'), and the cancel runs while
      // _taskFactory is still in its first await, before _writer.track.
      final data = bytesOf(1024);
      await startServer(data: data);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final created = engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await engine.cancelDownload('dl-1');
      await created;
      // One checkpoint tick is 1s: wait past two so a revived row would
      // have been written.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == 'dl-1',
      );
      expect(
        after.status,
        DownloadStatus.cancelled,
        reason: 'the checkpoint writer revived the cancelled row',
      );
    });

    test('retries a download after a failure', () async {
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 1);
      final engine = openEngine();
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      await engine.retryDownload(info.id);
      // The retry reuses the same id: the same download restarts, no
      // second record is created and no other download is touched.
      final downloads = await engine.listDownloads();
      expect(downloads.length, 1);
      expect(downloads.first.id, info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });

    test('a retry that replaces a building start still runs', () async {
      // The aborted attempt opens its sink after the retry already
      // deleted the partial: the sink creation is queued behind real
      // file IO, so the delete-and-recreate order is not guaranteed.
      // The attempt is then discarded without running — but the sink it
      // opened is left behind, and the retry's sink factory refuses a
      // destination whose .partial already exists (`file-exists`), so
      // the retry fails before its first request.
      final data = bytesOf(2048);
      await startServer(data: data);
      // One slot, so the retry waits in the queue until the aborted
      // attempt leaves the start window: the order below is then fixed.
      final engine = openEngine(maxConcurrent: 1, maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      // The first attempt is still inside its factory: cancel it and
      // retry at once, so the retry's enqueue lands in that window.
      // Both bodies run to their end synchronously, so the cancel and
      // the retry's partial delete happen while the first factory is
      // suspended on its first await and has not created its partial
      // yet — the file it creates afterwards is orphaned.
      unawaited(engine.cancelDownload(info.id));
      await engine.retryDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) =>
            d.status == DownloadStatus.completed ||
            d.status == DownloadStatus.failed,
      );
      final after = (await engine.listDownloads()).firstWhere(
        (d) => d.id == info.id,
      );
      expect(
        after.status,
        DownloadStatus.completed,
        reason:
            'the orphaned partial made the retry fail: '
            '${after.errorCode}',
      );
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });

    test('deleteDownload removes the record and drops the partial', () async {
      final data = bytesOf(10 * 1024 * 1024);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(engine, info.id, (d) => d.downloadedBytes > 0);
      await engine.pauseDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.paused,
      );
      final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
      final partial = File(store.getDownload(info.id)!.partialPath);
      store.close();
      expect(await partial.exists(), isTrue);
      await engine.deleteDownload(info.id);
      expect(await engine.listDownloads(), isEmpty);
      // The partial is dropped; there is no finished file to keep.
      expect(await partial.exists(), isFalse);
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isFalse);
    });

    test('deleteDownload keeps the finished file on disk', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await engine.deleteDownload(info.id);
      expect(await engine.listDownloads(), isEmpty);
      // Deleting a row must not delete a file another row still
      // references, so the finished file stays on disk.
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isTrue);
    });

    test('deleteDownload with deleteFile removes the finished file', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await engine.deleteDownload(info.id, deleteFile: true);
      expect(await engine.listDownloads(), isEmpty);
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isFalse);
    });

    test('deleteFile removes the finished file and keeps the record', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await engine.deleteFile(info.id);
      // The row stays, still completed in the engine; the file is gone.
      final listed = await engine.listDownloads();
      expect(listed, hasLength(1));
      expect(listed.single.status, DownloadStatus.completed);
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isFalse);
    });

    for (final deleteRecord in [false, true]) {
      test('deleting ${deleteRecord ? 'a record and its files' : 'files'} '
          'preserves an unrelated destination', () async {
        await startServer(data: bytesOf(2048));
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final destination = File(p.join(tempDir.path, 'f.bin'));
        // A paused download reserves the name but does not own a file there.
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: destination.path,
            paused: true,
          ),
        );
        await destination.writeAsBytes([99]);

        if (deleteRecord) {
          await engine.deleteDownload(info.id, deleteFile: true);
        } else {
          await engine.deleteFile(info.id);
        }

        expect(await destination.readAsBytes(), [99]);
        expect(await engine.listDownloads(), hasLength(deleteRecord ? 0 : 1));
      });
    }

    test('deleteFile with no file on disk is not an error', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      // The file is already gone (deleted outside the app).
      await File(p.join(tempDir.path, 'f.bin')).delete();
      await engine.deleteFile(info.id);
      expect(await engine.listDownloads(), hasLength(1));
    });

    test(
      'renameFile renames the finished file and updates the record',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await engine.renameFile(info.id, 'g.bin');
        expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isFalse);
        expect(await File(p.join(tempDir.path, 'g.bin')).exists(), isTrue);
        final listed = await engine.listDownloads();
        expect(listed, hasLength(1));
        expect(listed.single.fileName, 'g.bin');
        expect(listed.single.filePath, p.join(tempDir.path, 'g.bin'));
      },
    );

    test('renameFile to an existing name throws file-exists', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      File(p.join(tempDir.path, 'g.bin')).writeAsStringSync('other');
      await expectLater(
        engine.renameFile(info.id, 'g.bin'),
        throwsA(predicate<DownloadError>((e) => e.code == 'file-exists')),
      );
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isTrue);
    });

    for (final rename in [true, false]) {
      test(
        '${rename ? 'renameFile' : 'moveFile'} preserves a dangling link',
        () async {
          final source = File(p.join(tempDir.path, 'f.bin'))
            ..writeAsStringSync('original');
          final other = Directory(p.join(tempDir.path, 'other'))..createSync();
          final target = rename
              ? p.join(tempDir.path, 'g.bin')
              : p.join(other.path, 'f.bin');
          final missing = p.join(tempDir.path, 'missing');
          final link = Link(target)..createSync(missing);
          final engine = openEngine(maxConcurrent: 0);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.invalid/f.bin',
              destination: source.path,
              conflictPolicy: FileConflictPolicy.overwrite,
              paused: true,
            ),
          );
          await expectLater(
            rename
                ? engine.renameFile(info.id, 'g.bin')
                : engine.moveFile(info.id, other.path),
            throwsA(
              isA<DownloadError>().having((e) => e.code, 'code', 'file-exists'),
            ),
          );
          expect(link.targetSync(), missing);
          expect(source.readAsStringSync(), 'original');
          expect((await engine.listDownloads()).single.filePath, source.path);
        },
        skip: Platform.isWindows
            ? 'Creating symlinks may require privileges'
            : false,
      );
    }

    test(
      'renameFile to a name claimed by another download throws file-exists',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        // g.bin is claimed by a paused download: no file on disk yet.
        await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/g.bin',
            destination: p.join(tempDir.path, 'g.bin'),
            paused: true,
          ),
        );
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await expectLater(
          engine.renameFile(info.id, 'g.bin'),
          throwsA(predicate<DownloadError>((e) => e.code == 'file-exists')),
        );
        expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isTrue);
      },
    );

    test('renameFile with an invalid name throws', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await expectLater(
        engine.renameFile(info.id, 'sub/g.bin'),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-name')),
      );
      await expectLater(
        engine.renameFile(info.id, ''),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-name')),
      );
    });

    test('moveFile moves the finished file and updates the record', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      final other = Directory(p.join(tempDir.path, 'other'))..createSync();
      await engine.moveFile(info.id, other.path);
      expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isFalse);
      expect(await File(p.join(other.path, 'f.bin')).exists(), isTrue);
      final listed = await engine.listDownloads();
      expect(listed, hasLength(1));
      expect(listed.single.filePath, p.join(other.path, 'f.bin'));
    });

    test(
      'moveFile to a directory where the file exists throws file-exists',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final other = Directory(p.join(tempDir.path, 'other'))..createSync();
        File(p.join(other.path, 'f.bin')).writeAsStringSync('other');
        await expectLater(
          engine.moveFile(info.id, other.path),
          throwsA(predicate<DownloadError>((e) => e.code == 'file-exists')),
        );
        expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isTrue);
      },
    );

    test(
      'moveFile to a directory where the name is claimed throws file-exists',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final other = Directory(p.join(tempDir.path, 'other'))..createSync();
        // f.bin is claimed in 'other' by a paused download: no file yet.
        await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(other.path, 'f.bin'),
            paused: true,
          ),
        );
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await expectLater(
          engine.moveFile(info.id, other.path),
          throwsA(predicate<DownloadError>((e) => e.code == 'file-exists')),
        );
        expect(await File(p.join(tempDir.path, 'f.bin')).exists(), isTrue);
      },
    );

    test('moveFile to a missing directory throws', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await expectLater(
        engine.moveFile(info.id, p.join(tempDir.path, 'missing')),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-directory')),
      );
    });

    test('changeUrl updates the URL used by the next Retry', () async {
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 1);
      final otherData = bytesOf(1024);
      final server2 = _TestServer(data: otherData);
      await server2.start();
      addTearDown(server2.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      final newUrl = 'http://127.0.0.1:${server2.port}/g.bin';
      await engine.changeUrl(info.id, newUrl);
      var listed = await engine.listDownloads();
      expect(listed.single.url, newUrl);
      await engine.retryDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      // The completed file came from the new URL (1024 bytes, not
      // the old server's 2048).
      final file = File(p.join(tempDir.path, 'f.bin'));
      expect(await file.length(), 1024);
      listed = await engine.listDownloads();
      expect(listed.single.url, newUrl);
    });

    test('changeUrl with an invalid URL throws', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await expectLater(
        engine.changeUrl(info.id, 'ftp://127.0.0.1/f.bin'),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-url')),
      );
    });

    test('changeUrl with an unknown id is a no-op', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      await engine.changeUrl('nope', 'http://127.0.0.1:9/g.bin');
    });

    test('checkForUpdate is inconclusive when only the size matches', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      server.data = bytesOf(2048, 1);
      final result = await engine.checkForUpdate(info.id);
      expect(result.hasUpdate, isFalse);
      expect(result.inconclusive, isTrue);
      expect(result.newTotalBytes, 2048);
    });

    test(
      'checkForUpdate compares strong validators even at the same size',
      () async {
        await startServer(data: bytesOf(2048), eTag: '"v1"');
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final unchanged = await engine.checkForUpdate(info.id);
        expect(unchanged.hasUpdate, isFalse);
        expect(unchanged.inconclusive, isFalse);
        server.data = bytesOf(2048, 1);
        server.eTag = '"v2"';
        final changed = await engine.checkForUpdate(info.id);
        expect(changed.hasUpdate, isTrue);
        expect(changed.inconclusive, isFalse);
        server.eTag = 'W/"v1"';
        expect((await engine.checkForUpdate(info.id)).inconclusive, isTrue);
      },
    );

    test('checkForUpdate reports an update when the size changed', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      // The server now hosts a bigger file at the same URL.
      server.data = bytesOf(4096);
      final result = await engine.checkForUpdate(info.id);
      expect(result.hasUpdate, isTrue);
      expect(result.inconclusive, isFalse);
      expect(result.newTotalBytes, 4096);
    });

    test(
      'checkForUpdate is inconclusive when the record has no size',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        final result = await engine.checkForUpdate(info.id);
        expect(result.hasUpdate, isFalse);
        expect(result.inconclusive, isTrue);
        expect(result.newTotalBytes, 2048);
      },
    );

    test('checkForUpdate with an unknown id throws', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      await expectLater(
        engine.checkForUpdate('nope'),
        throwsA(predicate<DownloadError>((e) => e.code == 'not-found')),
      );
    });

    test('checkForUpdate propagates a probe failure', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await expectLater(
        engine.checkForUpdate(info.id),
        throwsA(isA<DownloadError>()),
      );
    });

    test('verifyFile reports ok for a completed download', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      final result = await engine.verifyFile(info.id);
      expect(result, const IntegrityResult.ok(bytes: 2048));
    });

    test('verifyFile reports missing when the file is gone', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      File(p.join(tempDir.path, 'f.bin')).deleteSync();
      final result = await engine.verifyFile(info.id);
      expect(result, const IntegrityResult.missing());
    });

    test('verifyFile reports a size mismatch when the file changed', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      File(
        p.join(tempDir.path, 'f.bin'),
      ).writeAsBytesSync([0], mode: FileMode.append);
      final result = await engine.verifyFile(info.id);
      expect(
        result,
        const IntegrityResult.sizeMismatch(
          expectedBytes: 2048,
          actualBytes: 2049,
        ),
      );
    });

    test('verifyFile with an unknown id throws', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      await expectLater(
        engine.verifyFile('nope'),
        throwsA(predicate<DownloadError>((e) => e.code == 'not-found')),
      );
    });

    test(
      'verifyFile reports unknownSize when the record has no size',
      () async {
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:9/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        // The download never runs, so the record has no size; a file
        // placed at the destination by hand exists, but its size was
        // never known, so it is not checked.
        File(p.join(tempDir.path, 'f.bin')).writeAsBytesSync(bytesOf(512));
        final result = await engine.verifyFile(info.id);
        expect(result, const IntegrityResult.unknownSize(bytes: 512));
      },
    );

    test('addMirror stores the URL and ignores duplicates', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      const mirror = 'http://127.0.0.1:9/m.bin';
      await engine.addMirror(info.id, mirror);
      await engine.addMirror(info.id, mirror);
      final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
      addTearDown(store.close);
      expect(store.getDownload(info.id)!.mirrors, [mirror]);
    });

    test('addMirror with a bad URL throws', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await expectLater(
        engine.addMirror(info.id, 'not-a-url'),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-url')),
      );
    });

    test('addMirror with an unknown id is a no-op', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      await engine.addMirror('nope', 'http://127.0.0.1:9/m.bin');
    });

    test('addTag stores the tag', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await engine.addTag(info.id, 'iso');
      final listed = await engine.listDownloads();
      expect(listed.single.tags, ['iso']);
    });

    test('addTag trims the tag and ignores duplicates', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await engine.addTag(info.id, '  iso  ');
      await engine.addTag(info.id, 'iso');
      final listed = await engine.listDownloads();
      expect(listed.single.tags, ['iso']);
    });

    test('addTag with an empty tag throws', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await expectLater(
        engine.addTag(info.id, '   '),
        throwsA(predicate<DownloadError>((e) => e.code == 'invalid-tag')),
      );
    });

    test('addTag with an unknown id is a no-op', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      await engine.addTag('nope', 'iso');
    });

    test('removeTag removes the tag', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await engine.addTag(info.id, 'iso');
      await engine.addTag(info.id, 'music');
      await engine.removeTag(info.id, 'iso');
      final listed = await engine.listDownloads();
      expect(listed.single.tags, ['music']);
    });

    test('removeTag of an absent tag is a no-op', () async {
      final engine = openEngine(maxConcurrent: 0);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await engine.addTag(info.id, 'iso');
      await engine.removeTag(info.id, 'music');
      final listed = await engine.listDownloads();
      expect(listed.single.tags, ['iso']);
    });

    test('retry keeps the tags', () async {
      final data = bytesOf(2048);
      await startServer(data: data, failFirst: 1);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      await engine.addTag(info.id, 'iso');
      await engine.retryDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.tags, ['iso']);
    });

    test('a mirror failover never shows the row failed', () async {
      // The task reports a failure as stateChanged(failed) followed by
      // a failed event carrying the message. A failover swallows that
      // failed event; forwarding the state change leaves the UI on
      // Failed with no reason (it learns state before the mirror's
      // queued event arrives). The row must not become failed at all.
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      final seen = <DownloadEvent>[];
      final subscription = engine.events.listen(seen.add);
      addTearDown(subscription.cancel);
      await engine.resumeDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(
        seen.whereType<DownloadStateChanged>().where(
          (e) => e.status == DownloadStatus.failed,
        ),
        isEmpty,
        reason: 'the UI was told the row failed before the mirror ran',
      );
    });

    test('overlong retry-after is terminal even with a mirror', () async {
      final primary = _TestServer(data: bytesOf(2048), bodyRetryAfter: '86400');
      final mirror = _TestServer(data: bytesOf(2048));
      await primary.start();
      addTearDown(primary.close);
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      final seen = <DownloadFailed>[];
      final sub = engine.events.listen((event) {
        if (event is DownloadFailed && event.downloadId == info.id) {
          seen.add(event);
        }
      });
      addTearDown(sub.cancel);
      await engine.resumeDownload(info.id);
      final failed = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
        timeout: const Duration(seconds: 3),
      );
      expect(primary.bodyRequests, 1);
      expect(mirror.requests, 0);
      expect(seen.single.code, 'retry-after-too-long');
      expect(failed.errorMessage, seen.single.message);
      expect(failed.errorMessage, contains('86400'));
    });

    test('a failed download falls over to its mirror', () async {
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      // Created paused: the primary fails fast, so the mirror must
      // be stored before the first attempt runs.
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.resumeDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 2048);
      expect(File(p.join(tempDir.path, 'f.bin')).lengthSync(), 2048);
    });

    test('a download fails when all mirrors fail', () async {
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048), failFirst: 100);
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.resumeDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
    });

    test('a download created with cookie and referrer sends them', () async {
      final data = bytesOf(4096);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          cookie: 'session=abc',
          referrer: 'http://127.0.0.1:${server.port}/page',
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(server.cookiesSeen, isNotEmpty);
      expect(server.cookiesSeen.every((c) => c == 'session=abc'), isTrue);
      expect(
        server.referersSeen.every(
          (r) => r == 'http://127.0.0.1:${server.port}/page',
        ),
        isTrue,
      );
    });

    test('a manual retry in the same session re-sends the cookie', () async {
      await startServer(data: bytesOf(2048), failFirst: 100);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          cookie: 'session=abc',
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      final requestsBeforeRetry = server.requests;
      expect(server.cookiesSeen, contains('session=abc'));
      await engine.retryDownload(info.id);
      await waitFor(() => server.requests > requestsBeforeRetry);
      final retried = server.cookiesSeen.sublist(requestsBeforeRetry);
      expect(retried, isNotEmpty);
      expect(retried.every((c) => c == 'session=abc'), isTrue);
    });

    test('headers are gone after a reopen', () async {
      final data = bytesOf(4096);
      await startServer(data: data);
      final first = openEngine(maxConnections: 1);
      final info = await first.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          cookie: 'session=abc',
        ),
      );
      await waitForInfo(
        first,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await first.dispose();
      final requestsBeforeReopen = server.requests;
      final second = openEngine(maxConnections: 1);
      addTearDown(second.dispose);
      await second.retryDownload(info.id);
      await waitFor(() => server.requests > requestsBeforeReopen);
      final retried = server.cookiesSeen.sublist(requestsBeforeReopen);
      expect(retried, isNotEmpty);
      expect(retried.every((c) => c == null), isTrue);
    });

    test('failover to a mirror on another origin sends no cookie', () async {
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      // Created paused: the primary fails fast, so the mirror must
      // be stored before the first attempt runs.
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          cookie: 'session=abc',
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.resumeDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 2048);
      expect(primary.cookiesSeen, contains('session=abc'));
      expect(mirror.cookiesSeen, isNotEmpty);
      expect(mirror.cookiesSeen.every((c) => c == null), isTrue);
    });

    test(
      'a failed download keeps its failure reason after a restart',
      () async {
        final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
        await primary.start();
        addTearDown(primary.close);
        final mirror = _TestServer(data: bytesOf(2048), failFirst: 100);
        await mirror.start();
        addTearDown(mirror.close);
        final engine = openEngine(maxConnections: 1);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${primary.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
            paused: true,
          ),
        );
        await engine.addMirror(
          info.id,
          'http://127.0.0.1:${mirror.port}/f.bin',
        );
        await engine.resumeDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.failed,
        );
        await engine.dispose();
        // Re-open on the same database: the failure reason must survive.
        final second = openEngine(maxConnections: 1);
        addTearDown(second.dispose);
        final afterRestart = (await second.listDownloads()).firstWhere(
          (d) => d.id == info.id,
        );
        expect(afterRestart.status, DownloadStatus.failed);
        expect(afterRestart.errorCode, isNotNull);
        expect(afterRestart.errorMessage, isNotNull);
      },
    );

    test('retry keeps the mirrors so the retry can fail over', () async {
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.failed,
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.retryDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 2048);
    });

    test('changeUrl keeps the mirrors', () async {
      final first = _TestServer(data: bytesOf(2048), failFirst: 100);
      await first.start();
      addTearDown(first.close);
      final second = _TestServer(data: bytesOf(2048), failFirst: 100);
      await second.start();
      addTearDown(second.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      // Paused: the first attempt must not start before the URL
      // is changed, or its task races the retry on the same id and
      // the same partial file.
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${first.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.changeUrl(info.id, 'http://127.0.0.1:${second.port}/f.bin');
      await engine.retryDownload(info.id);
      final done = await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, 2048);
    });

    test('a manual retry restarts from the primary', () async {
      final primary = _TestServer(data: bytesOf(2048), failFirst: 100);
      await primary.start();
      addTearDown(primary.close);
      final mirror = _TestServer(data: bytesOf(2048));
      await mirror.start();
      addTearDown(mirror.close);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${primary.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
          paused: true,
        ),
      );
      await engine.addMirror(info.id, 'http://127.0.0.1:${mirror.port}/f.bin');
      await engine.resumeDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      final triedPrimary = primary.requests;
      expect(triedPrimary, greaterThan(0));
      await engine.retryDownload(info.id);
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      // The retry hit the primary again before falling over.
      expect(primary.requests, greaterThan(triedPrimary));
    });

    test(
      'deleteDownload with deleteFile and no file on disk still removes the record',
      () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        // The file is already gone (deleted outside the app).
        await File(p.join(tempDir.path, 'f.bin')).delete();
        await engine.deleteDownload(info.id, deleteFile: true);
        expect(await engine.listDownloads(), isEmpty);
      },
    );

    test('a paused download stays paused after a restart', () async {
      final data = bytesOf(256 * 1024);
      await startServer(data: data, chunkSize: 1024);
      final first = openEngine(maxConnections: 1);
      final created = await first.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      // Wait until it is downloading with some bytes, then pause it.
      await waitForInfo(
        first,
        created.id,
        (d) => d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
      );
      await first.pauseDownload(created.id);
      await waitForInfo(
        first,
        created.id,
        (d) => d.status == DownloadStatus.paused,
      );
      final pausedBytes = (await first.listDownloads())
          .firstWhere((d) => d.id == created.id)
          .downloadedBytes;
      expect(pausedBytes, greaterThan(0));
      await first.dispose();
      // Re-open: the paused download must stay paused, not resume.
      final second = openEngine(maxConnections: 1);
      addTearDown(second.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final afterRestart = (await second.listDownloads()).firstWhere(
        (d) => d.id == created.id,
      );
      expect(afterRestart.status, DownloadStatus.paused);
      expect(afterRestart.downloadedBytes, pausedBytes);
      // And resuming it after the restart still works.
      await second.resumeDownload(created.id);
      final done = await waitForInfo(
        second,
        created.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(done.downloadedBytes, data.length);
      expect(File(p.join(tempDir.path, 'f.bin')).readAsBytesSync(), data);
    });

    group('getSegments', () {
      test('reports live segments for a running download', () async {
        final data = bytesOf(256 * 1024);
        await startServer(data: data, chunkSize: 1024, eTag: '"v1"');
        final engine = openEngine(maxConnections: 2);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) =>
              d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
        );
        final segments = await engine.getSegments(info.id);
        expect(segments.length, 2);
        expect(segments.first.start, 0);
        expect(segments.last.end, data.length - 1);
        final downloaded = segments.fold<int>(
          0,
          (sum, s) => sum + s.downloaded,
        );
        expect(downloaded, greaterThan(0));
        expect(downloaded, lessThanOrEqualTo(data.length));
      });

      test('reports checkpointed segments for a paused download after '
          'a restart', () async {
        final data = bytesOf(256 * 1024);
        await startServer(data: data, chunkSize: 1024, eTag: '"v1"');
        final first = openEngine(maxConnections: 1);
        final created = await first.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          first,
          created.id,
          (d) =>
              d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
        );
        await first.pauseDownload(created.id);
        await waitForInfo(
          first,
          created.id,
          (d) => d.status == DownloadStatus.paused,
        );
        await first.dispose();
        final second = openEngine(maxConnections: 1);
        addTearDown(second.dispose);
        final segments = await second.getSegments(created.id);
        expect(segments, isNotEmpty);
        expect(segments.first.start, 0);
        expect(segments.last.end, data.length - 1);
        final downloaded = segments.fold<int>(
          0,
          (sum, s) => sum + s.downloaded,
        );
        expect(downloaded, greaterThan(0));
      });

      test('returns empty for an unknown download', () async {
        final engine = openEngine();
        addTearDown(engine.dispose);
        expect(await engine.getSegments('no-such-id'), isEmpty);
      });

      test('listDownloads carries the priority', () async {
        final data = bytesOf(1024);
        await startServer(data: data);
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final high = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/a.bin',
            destination: p.join(tempDir.path, 'a.bin'),
            priority: 2,
          ),
        );
        final normal = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/b.bin',
            destination: p.join(tempDir.path, 'b.bin'),
          ),
        );
        final downloads = await engine.listDownloads();
        expect(downloads.firstWhere((d) => d.id == high.id).priority, 2);
        expect(downloads.firstWhere((d) => d.id == normal.id).priority, 0);
      });
    });

    test(
      'a retry after a restart does not overwrite other downloads',
      () async {
        final data = bytesOf(1024);
        await startServer(data: data);
        final first = openEngine(maxConnections: 1);
        final a = await first.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/a.bin',
            destination: p.join(tempDir.path, 'a.bin'),
          ),
        );
        final b = await first.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/b.bin',
            destination: p.join(tempDir.path, 'b.bin'),
          ),
        );
        final c = await first.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/c.bin',
            destination: p.join(tempDir.path, 'c.bin'),
          ),
        );
        // Make all three terminal (cancelled) so a restart does not
        // re-enqueue them and seed the scheduler's id counter.
        await first.cancelDownload(a.id);
        await first.cancelDownload(b.id);
        await first.cancelDownload(c.id);
        await waitForInfo(
          first,
          a.id,
          (d) => d.status == DownloadStatus.cancelled,
        );
        await waitForInfo(
          first,
          b.id,
          (d) => d.status == DownloadStatus.cancelled,
        );
        await waitForInfo(
          first,
          c.id,
          (d) => d.status == DownloadStatus.cancelled,
        );
        await first.dispose();
        // Re-open: all three are terminal, so recovery re-enqueues
        // nothing and the counter would restart at 0 without the fix.
        final second = openEngine(maxConnections: 1);
        addTearDown(second.dispose);
        // Retry the last download twice, as the user did.
        await second.retryDownload(c.id);
        await second.retryDownload(c.id);
        final downloads = await second.listDownloads();
        expect(downloads.length, 3);
        expect(downloads.map((d) => d.fileName).toList(), [
          'a.bin',
          'b.bin',
          'c.bin',
        ]);
        expect(downloads.map((d) => d.id).toSet().length, 3);
      },
    );

    test(
      'a retry of a native download that is still running is a no-op',
      () async {
        // The row menu offers Retry on a run that has not settled yet
        // (a slow download, or one whose first attempt is still
        // probing). Re-enqueueing the same id would start a second
        // transfer for the same file, and both sink onto the same
        // partial path: the download visibly restarts from 0% while the
        // first run keeps writing — the "100% then download again"
        // report. Only a settled row may be retried.
        final data = bytesOf(65536);
        await startServer(
          data: data,
          chunkDelay: const Duration(milliseconds: 40),
        );
        final engine = openEngine(maxConnections: 1);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.downloading,
        );
        final beforeRetry = server.requests;
        await engine.retryDownload(info.id);
        final done = await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(done.downloadedBytes, data.length);
        expect(
          server.requests - beforeRetry,
          0,
          reason: 'the retry started a second transfer for the same file',
        );
      },
    );

    test(
      'a retry of a queued native download does not start it twice',
      () async {
        // Same rule for a job that has not started yet: it is waiting
        // for a slot, not settled. A retry enqueues a second copy of it,
        // and when the slot frees both run — two transfers for one file.
        await startServer(data: bytesOf(2048));
        final engine = openEngine(maxConcurrent: 1, maxConnections: 1);
        addTearDown(engine.dispose);
        final first = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/a.bin',
            destination: p.join(tempDir.path, 'a.bin'),
          ),
        );
        final second = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/b.bin',
            destination: p.join(tempDir.path, 'b.bin'),
          ),
        );
        await waitForInfo(
          engine,
          second.id,
          (d) => d.status == DownloadStatus.queued,
        );
        await engine.retryDownload(second.id);
        await waitForInfo(
          engine,
          first.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await waitForInfo(
          engine,
          second.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final fetches = <String, int>{};
        for (final path in server.requestPaths) {
          fetches[path] = (fetches[path] ?? 0) + 1;
        }
        expect(
          fetches['/b.bin'],
          fetches['/a.bin'],
          reason:
              'the retry queued a second copy of a download already '
              'waiting, so b.bin was transferred twice',
        );
      },
    );

    test('setPriority reorders queued downloads', () async {
      final data = bytesOf(8192);
      await startServer(
        data: data,
        chunkDelay: const Duration(milliseconds: 20),
      );
      final engine = openEngine(maxConcurrent: 1, maxConnections: 1);
      addTearDown(engine.dispose);
      final first = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'a.bin'),
        ),
      );
      final second = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'b.bin'),
        ),
      );
      final third = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'c.bin'),
        ),
      );
      await engine.setPriority(third.id, 10);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (true) {
        final downloads = await engine.listDownloads();
        final byId = {for (final d in downloads) d.id: d};
        final thirdInfo = byId[third.id]!;
        final secondInfo = byId[second.id]!;
        if ((thirdInfo.status == DownloadStatus.downloading ||
                thirdInfo.status == DownloadStatus.completed) &&
            secondInfo.status == DownloadStatus.queued) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          throw StateError(
            'third did not start before second: '
            'third=${thirdInfo.status}, second=${secondInfo.status}',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await waitForInfo(
        engine,
        first.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await waitForInfo(
        engine,
        third.id,
        (d) => d.status == DownloadStatus.completed,
      );
      await waitForInfo(
        engine,
        second.id,
        (d) => d.status == DownloadStatus.completed,
      );
    });

    test('setGlobalBandwidthLimit throttles downloads', () async {
      final data = bytesOf(2048);
      await startServer(data: data);
      final engine = openEngine(maxConnections: 1);
      addTearDown(engine.dispose);
      await engine.setGlobalBandwidthLimit(1024);
      final stopwatch = Stopwatch()..start();
      final info = await engine.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:${server.port}/f.bin',
          destination: p.join(tempDir.path, 'f.bin'),
        ),
      );
      await waitForInfo(
        engine,
        info.id,
        (d) => d.status == DownloadStatus.completed,
      );
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(700));
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });
    group('yt-dlp downloads', () {
      const successScript = r'''#!/bin/sh
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo "[download]  10.0% of  100.00MiB at  1.00MiB/s ETA 01:30"
echo "[download]  50.0% of  100.00MiB at  2.00MiB/s ETA 00:25"
echo "[download] 100% of  100.00MiB in 00:01"
mkdir -p "$(dirname "$final")"
touch "$final"
echo "$final"
exit 0
''';

      const slowScript = r'''#!/bin/sh
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo "[download]  10.0% of  100.00MiB at  1.00MiB/s ETA 01:30"
mkdir -p "$(dirname "$final")"
touch "$final.part"
sleep 3
echo "[download] 100% of  100.00MiB in 00:03"
touch "$final"
echo "$final"
exit 0
''';

      // Finishes quickly but not instantly: the first progress line
      // moves the row to downloading, then the run exits 0 with the
      // final file while the test holds pauseDownload in the engine.
      const finishDuringPauseScript = r'''#!/bin/sh
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo "[download]  10.0% of  100.00MiB at  1.00MiB/s ETA 01:30"
sleep 0.3
mkdir -p "$(dirname "$final")"
touch "$final"
echo "$final"
exit 0
''';

      const failingScript = r'''#!/bin/sh
echo "ERROR: unable to download video data" >&2
exit 1
''';

      test(
        'an m3u8 url downloads via yt-dlp and completes with the real file',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          expect(info.id.startsWith('yt-'), isTrue);
          final done = await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(done.fileName, 'live.mp4');
          expect(done.filePath, p.join(tempDir.path, 'live.mp4'));
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isTrue);
        },
      );

      test(
        'a download that completes during pauseDownload stays completed',
        () async {
          // The pause waits for the downloader to kill the process. In
          // that window the process can still exit on its own with the
          // final file (a short stream finishing between the status
          // check and the kill). The completed record must not be
          // rewritten to paused afterwards.
          final fake = await makeFakeYtDlp(finishDuringPauseScript);
          final pauseEntered = Completer<void>();
          final releasePause = Completer<void>();
          final downloader = _StallingPauseDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            onPause: (_) async {
              if (!pauseEntered.isCompleted) {
                pauseEntered.complete();
              }
              await releasePause.future;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          final pause = engine.pauseDownload(info.id);
          await pauseEntered.future;
          // The run finishes while pauseDownload is still awaiting the
          // downloader.
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          releasePause.complete();
          await pause;
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.completed);
        },
      );

      test(
        'resumeDownload on a completed playlist download does not restart it',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          final produced = File(p.join(tempDir.path, 'live.mp4'));
          final modifiedBefore = produced.lastModifiedSync();
          await engine.resumeDownload(info.id);
          // A restart would re-run the fake yt-dlp and touch the file
          // again; 500ms is far more than the fake script needs.
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.completed);
          expect(produced.lastModifiedSync(), modifiedBefore);
        },
      );

      test(
        'a completed playlist download drops its event subscription',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          expect(engine.ytDlpSubscriptionCount, 1);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          // The prune runs in the same event handler that marks the
          // record completed, so the count is already 0 here.
          expect(engine.ytDlpSubscriptionCount, 0);
        },
      );

      test('a failed playlist download drops its event subscription', () async {
        final fake = await makeFakeYtDlp(failingScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        expect(engine.ytDlpSubscriptionCount, 1);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.failed,
        );
        expect(engine.ytDlpSubscriptionCount, 0);
      });

      test('cancelling a failed yt-dlp download marks it cancelled', () async {
        // The row menu offers Cancel for a failed download, so it has to
        // work there: the user is dismissing the error and dropping the
        // row's claim on a file. Treating every terminal status as
        // untouchable made the menu item silently do nothing.
        final fake = await makeFakeYtDlp(failingScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.failed,
        );
        await engine.cancelDownload(info.id);
        final after = (await engine.listDownloads()).firstWhere(
          (d) => d.id == info.id,
        );
        expect(after.status, DownloadStatus.cancelled);
      });

      test(
        'a resume that a cancel overtakes does not start the download',
        () async {
          // resumeDownload resolves the downloader before it announces and
          // starts anything. A cancel issued in that window is the user's
          // later intent: the resume must not write queued over cancelled
          // and, above all, must not spawn a yt-dlp run whose output the
          // cancel already deleted.
          final fake = await makeFakeYtDlp(slowScript);
          // Records a run against the shared log so the assertions below can
          // tell a spawned process from one that silently finished elsewhere.
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);
          // No await between the two calls: resume suspends at its first
          // await, then cancel runs and wins.
          final resume = engine.resumeDownload(info.id);
          await engine.cancelDownload(info.id);
          await resume;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.cancelled);
          // Nothing may be running: a spawned run would finish and flip the
          // row back to completed.
          expect(engine.ytDlpSubscriptionCount, 0);
          // The subscription count alone cannot see a run that the resume
          // started and the second cancel then killed. That run still does
          // real work — it deletes the cancelled download's output and
          // writes a fresh partial — so no process may have been spawned at
          // all.
          expect(
            File(runsLog).existsSync()
                ? File(runsLog).readAsLinesSync()
                : const [],
            isEmpty,
            reason: 'the resume spawned a yt-dlp run after the cancel won',
          );
          // The row must not flash back to Queued either: the user cancelled
          // after resuming, so the last thing the UI was told is Cancelled.
          final states = seen
              .whereType<DownloadStateChanged>()
              .map((e) => e.status)
              .toList();
          final cancelIndex = states.indexOf(DownloadStatus.cancelled);
          expect(cancelIndex, isNonNegative);
          expect(
            states.skip(cancelIndex + 1),
            isNot(contains(DownloadStatus.queued)),
            reason: 'resume announced queued after the cancel already won',
          );
        },
      );

      test('two retries for the same download start only one run', () async {
        // Both calls pass the _ytDlpSubs check before either awaits, then
        // both delete the output and start a run. The second run deletes
        // the first one's file and the two processes race for the same
        // output: the row restarts from zero (the "100% then downloads
        // again" report).
        final fake = await makeFakeYtDlp(slowScript);
        final runsLog = p.join(tempDir.path, 'runs.log');
        final downloader = _LoggingStartDownloader(
          ytDlpPath: fake,
          ffmpegDir: tempDir.path,
          logPath: runsLog,
        );
        final engine = openEngine(ytDlpDownloader: downloader);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
            paused: true,
          ),
        );
        // Both calls are in flight at once: the second must not pass the
        // "already running" check while the first is still resolving, so
        // it never deletes the output the first run is already writing.
        final first = engine.retryDownload(info.id);
        final second = engine.retryDownload(info.id);
        await Future.wait([first, second]);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.downloading,
        );
        expect(engine.ytDlpSubscriptionCount, 1);
        expect(
          File(runsLog).readAsLinesSync().length,
          1,
          reason: 'the second retry started a second yt-dlp for one id',
        );
        expect(
          Directory(p.dirname(downloader.outputTemplateUsed!)).existsSync(),
          isTrue,
        );
        await engine.cancelDownload(info.id);
      });

      test(
        'a retry that a cancel overtakes does not start the download',
        () async {
          // retryDownload resolves the downloader before it clears the old
          // output and starts a run. A cancel issued in that window is the
          // user's later intent; the retry must not delete a file the user
          // just dismissed nor spawn a run for a cancelled row.
          final fake = await makeFakeYtDlp(slowScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          final retry = engine.retryDownload(info.id);
          await engine.cancelDownload(info.id);
          await retry;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.cancelled);
          expect(engine.ytDlpSubscriptionCount, 0);
          // No process may be spawned at all: the retry that lost must not
          // delete the output or write a fresh partial for a cancelled row.
          expect(
            File(runsLog).existsSync()
                ? File(runsLog).readAsLinesSync()
                : const [],
            isEmpty,
            reason: 'the retry spawned a yt-dlp run after the cancel won',
          );
        },
      );

      test(
        'a resume that a retry overtakes does not delete its output',
        () async {
          // A retry and a resume both await the downloader lookup before
          // touching anything. The later call is the user's current intent,
          // so the earlier one must abort before it deletes the output or
          // starts a process. A retry that wakes up after the resume started
          // a run used to wipe that run's partial and reset the row.
          final fake = await makeFakeYtDlp(slowScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          // The paused download's partial: the losing retry deletes it.
          final partial = File(p.join(tempDir.path, 'live.m3u8.partial'));
          partial.writeAsStringSync('half');
          final retry = engine.retryDownload(info.id);
          final resume = engine.resumeDownload(info.id);
          await Future.wait([retry, resume]);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          final work = Directory(p.dirname(downloader.outputTemplateUsed!));
          expect(work.existsSync(), isTrue);
          expect(partial.readAsStringSync(), 'half');
          expect(File(runsLog).readAsLinesSync().length, 1);
          await engine.cancelDownload(info.id);
        },
      );

      test(
        'a retry that overtakes a resume does not delete the live run',
        () async {
          // The mirror ordering of the test above: the resume is issued
          // first and starts a run while the retry is still resolving the
          // tools. The retry must not delete the output that run is
          // writing, nor reset the row to queued: _startYtDlp would then
          // refuse the duplicate id, leaving the store claiming a fresh
          // 0% download while the live process keeps transferring.
          final fake = await makeFakeYtDlp(slowScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          final resume = engine.resumeDownload(info.id);
          final retry = engine.retryDownload(info.id);
          await Future.wait([resume, retry]);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          expect(
            Directory(p.dirname(downloader.outputTemplateUsed!)).existsSync(),
            isTrue,
          );
          expect(engine.ytDlpSubscriptionCount, 1);
          expect(File(runsLog).readAsLinesSync().length, 1);
          final listed = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(
            listed.downloadedBytes,
            greaterThan(0),
            reason: 'the retry reset the row while its run kept going',
          );
          await engine.cancelDownload(info.id);
        },
      );

      test(
        'a cancel that overtakes a resume with no run still cancels',
        () async {
          // Both pause a paused row's start and its resume resolve the
          // downloader. With the tools not yet created, the resume's await
          // runs before the cancel is even issued: the cancel must bump the
          // intent before its own await and the resume must see it, or a
          // process starts for a row the user just stopped.
          final fake = await makeFakeYtDlp(slowScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          final resume = engine.resumeDownload(info.id);
          final cancel = engine.cancelDownload(info.id);
          await Future.wait([resume, cancel]);
          await Future<void>.delayed(const Duration(milliseconds: 200));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.cancelled);
          expect(engine.ytDlpSubscriptionCount, 0);
          expect(
            File(runsLog).existsSync()
                ? File(runsLog).readAsLinesSync()
                : const [],
            isEmpty,
          );
        },
      );

      test('retrying a cancelled yt-dlp download starts it again', () async {
        // The row menu does not offer Retry on a cancelled download, but
        // the API does, and it worked before the race fixes: a retry
        // restarts the download. Using the stored status to detect "a
        // cancel landed during the retry" made every retry of a
        // cancelled row a silent no-op.
        final fake = await makeFakeYtDlp(successScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
            paused: true,
          ),
        );
        await engine.cancelDownload(info.id);
        final cancelled = (await engine.listDownloads()).firstWhere(
          (d) => d.id == info.id,
        );
        expect(cancelled.status, DownloadStatus.cancelled);
        await engine.retryDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isTrue);
      });

      test(
        'a cancel that overtakes a retry of a finished download keeps the file',
        () async {
          // Retry on a completed download replaces its file, and that retry
          // also waits for the downloader. A cancel landing in that window
          // is the later intent: the retry must not delete the finished
          // file nor start a second download for a row the user just
          // stopped. There is nothing to stop yet, so the row keeps its
          // completed status.
          final fake = await makeFakeYtDlp(successScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          final finished = File(p.join(tempDir.path, 'live.mp4'));
          expect(finished.existsSync(), isTrue);
          final retry = engine.retryDownload(info.id);
          await engine.cancelDownload(info.id);
          await retry;
          await Future<void>.delayed(const Duration(milliseconds: 300));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.completed);
          expect(
            finished.existsSync(),
            isTrue,
            reason: 'the cancelled retry deleted the finished file',
          );
          expect(
            File(runsLog).readAsLinesSync().length,
            1,
            reason: 'the cancelled retry started a second yt-dlp run',
          );
        },
      );

      test(
        'cancelling a run that fails while the cancel waits announces it',
        () async {
          // With a live run the downloader emits its own terminal event, so
          // the engine does not announce anything. But the run can end as
          // failed inside the window the cancel waits in: the engine then
          // rewrites the record to cancelled, and without an event the UI
          // stays on Failed forever.
          const slowFailScript = r'''#!/bin/sh
sleep 0.4
echo "ERROR: unable to download video data" >&2
exit 1
''';
          final fake = await makeFakeYtDlp(slowFailScript);
          final cancelEntered = Completer<void>();
          final releaseCancel = Completer<void>();
          final downloader = _StallingCancelDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            onCancel: (_) async {
              if (!cancelEntered.isCompleted) {
                cancelEntered.complete();
              }
              await releaseCancel.future;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);
          final cancel = engine.cancelDownload(info.id);
          await cancelEntered.future;
          // The run ends on its own while the cancel is still stalled.
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.failed,
          );
          releaseCancel.complete();
          await cancel;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.cancelled);
          expect(
            seen.whereType<DownloadStateChanged>().map((e) => e.status),
            contains(DownloadStatus.cancelled),
            reason: 'the store says cancelled but the UI was never told',
          );
        },
      );

      test(
        'a retry that lands while a cancel waits is not cancelled',
        () async {
          // A cancel that has a live run waits for that run to be torn down.
          // The teardown announces cancelled, and then the user retries the
          // row: the retry is the later intent and starts a fresh run. The
          // older cancel resuming afterwards must not write cancelled over
          // the row, or the UI locks on Cancelled while the new run keeps
          // transferring.
          final fake = await makeFakeYtDlp(slowScript);
          final cancelEntered = Completer<void>();
          final releaseCancel = Completer<void>();
          final downloader = _DeferredCancelDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            onCancel: (_) async {
              if (!cancelEntered.isCompleted) {
                cancelEntered.complete();
              }
              await releaseCancel.future;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);
          final cancel = engine.cancelDownload(info.id);
          await cancelEntered.future;
          // The run was killed and announced cancelled while the engine is
          // still waiting; the user then retries the row.
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.cancelled,
          );
          await engine.retryDownload(info.id);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final queuedAt = seen.lastIndexWhere(
            (e) =>
                e is DownloadStateChanged && e.status == DownloadStatus.queued,
          );
          expect(queuedAt, isNonNegative, reason: 'the retry never announced');
          releaseCancel.complete();
          await cancel;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(
            seen
                .skip(queuedAt + 1)
                .whereType<DownloadStateChanged>()
                .where((e) => e.status == DownloadStatus.cancelled),
            isEmpty,
            reason: 'the older cancel cancelled the row the retry restarted',
          );
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, isNot(DownloadStatus.cancelled));
        },
      );

      test(
        'a pause that lands while a delete waits does not revive the row',
        () async {
          // Deleting a row removes it from the store, and the UI drops it
          // when its own delete call returns. A pause of that row can
          // still be resolving the downloader at that moment: when it
          // resumes it must not announce paused, or the row flickers back
          // as a paused download of something the user already deleted.
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          store.upsertDownload(
            DownloadRecord(
              id: 'yt-1',
              url: 'https://example.com/live.m3u8',
              fileName: 'live.m3u8',
              directory: tempDir.path,
              status: DownloadStatus.downloading,
            ),
          );
          store.close();
          final fake = await makeFakeYtDlp(slowScript);
          final pauseEntered = Completer<void>();
          final releasePause = Completer<void>();
          final downloader = _StallingPauseDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            onPause: (_) async {
              if (!pauseEntered.isCompleted) {
                pauseEntered.complete();
              }
              await releasePause.future;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final pause = engine.pauseDownload('yt-1');
          await pauseEntered.future;
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);
          await engine.deleteDownload('yt-1');
          releasePause.complete();
          await pause;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(
            seen.whereType<DownloadStateChanged>().where(
              (e) => e.status == DownloadStatus.paused,
            ),
            isEmpty,
            reason: 'the pause announced a row the user deleted',
          );
          expect(await engine.listDownloads(), isEmpty);
        },
      );

      test('two concurrent yt-dlp starts share one downloader', () async {
        // The downloader is created lazily, on the first playlist
        // download, and creating it first resolves the tools. Two
        // playlist downloads added before that resolution finishes each
        // used to build their own downloader: the second became the one
        // the engine holds, so the first run was invisible to pause,
        // cancel and dispose. Both rows must be owned by the same
        // downloader, which is what cancelling both proves.
        final fake = await makeFakeYtDlp(slowScript);
        final resolveEntered = Completer<void>();
        final releaseResolve = Completer<void>();
        final engine = openEngine(
          resolveExternalTools: () async {
            if (!resolveEntered.isCompleted) {
              resolveEntered.complete();
            }
            await releaseResolve.future;
            return ExternalTools(
              ffmpegPath: p.join(tempDir.path, 'ffmpeg'),
              ytDlpPath: fake,
            );
          },
        );
        addTearDown(engine.dispose);
        final firstFuture = engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/one.m3u8',
            destination: p.join(tempDir.path, 'one.m3u8'),
          ),
        );
        await resolveEntered.future;
        // The second download is issued while the first still resolves
        // the tools.
        final secondFuture = engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/two.m3u8',
            destination: p.join(tempDir.path, 'two.m3u8'),
          ),
        );
        releaseResolve.complete();
        final first = await firstFuture;
        final second = await secondFuture;
        expect(engine.ytDlpSubscriptionCount, 2);
        await engine.cancelDownload(first.id);
        await engine.cancelDownload(second.id);
        expect(
          engine.ytDlpSubscriptionCount,
          0,
          reason:
              'a run started by a downloader the engine no longer holds '
              'can never be cancelled',
        );
      });

      test(
        'a retry uses the file name a rename gave it while it resolved',
        () async {
          // The retry re-reads the row only to check it still exists; it
          // keeps using the record captured before it resolved the
          // downloader. A rename landing in that window updates the store,
          // so the retry would delete the old output and write the row back
          // with the old file name: the renamed file is orphaned and the
          // row points at a name that no longer exists.
          final fake = await makeFakeYtDlp(successScript);
          final runsLog = p.join(tempDir.path, 'runs.log');
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          // A retry that resolves the tools first, so the rename can land
          // in the middle of it.
          final retry = engine.retryDownload(info.id);
          await engine.renameFile(info.id, 'renamed.mp4');
          await retry;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          final renamed = File(p.join(tempDir.path, 'renamed.mp4'));
          expect(
            renamed.existsSync(),
            isTrue,
            reason: 'the retry deleted the file the rename produced',
          );
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(
            after.fileName,
            'renamed.mp4',
            reason: 'the retry wrote the old file name back',
          );
        },
      );

      test(
        'a resume uses the url a changeUrl gave it while it resolved',
        () async {
          // Resume keeps using the record captured before it resolved the
          // downloader. A URL change landing in that window updates the
          // store, so the resumed run would fetch the old URL while the row
          // says the new one.
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: _UrlLoggingDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
              logPath: p.join(tempDir.path, 'urls.log'),
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          final resume = engine.resumeDownload(info.id);
          await engine.changeUrl(info.id, 'https://example.com/other.m3u8');
          await resume;
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          final urls = File(p.join(tempDir.path, 'urls.log'));
          expect(urls.existsSync(), isTrue);
          expect(
            urls.readAsLinesSync().last,
            'https://example.com/other.m3u8',
            reason: 'the resumed run fetched the URL the user replaced',
          );
        },
      );

      test(
        'two playlist downloads for one destination get distinct names',
        () async {
          // The destination conflict is resolved before the tools are
          // awaited, and the record is written only after. Two playlist
          // downloads added back to back both see a free name, so they
          // share an output template and race on the same file.
          final fake = await makeFakeYtDlp(successScript);
          final resolveEntered = Completer<void>();
          final releaseResolve = Completer<void>();
          final engine = openEngine(
            resolveExternalTools: () async {
              if (!resolveEntered.isCompleted) {
                resolveEntered.complete();
              }
              await releaseResolve.future;
              return ExternalTools(
                ffmpegPath: p.join(tempDir.path, 'ffmpeg'),
                ytDlpPath: fake,
              );
            },
          );
          addTearDown(engine.dispose);
          final destination = p.join(tempDir.path, 'live.m3u8');
          final firstFuture = engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/one.m3u8',
              destination: destination,
              conflictPolicy: FileConflictPolicy.rename,
            ),
          );
          await resolveEntered.future;
          final secondFuture = engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/two.m3u8',
              destination: destination,
              conflictPolicy: FileConflictPolicy.rename,
            ),
          );
          releaseResolve.complete();
          final first = await firstFuture;
          final second = await secondFuture;
          expect(
            second.fileName,
            isNot(first.fileName),
            reason: 'two downloads share one output file',
          );
        },
      );

      test(
        'a pause still resolving when the engine is disposed does not throw',
        () async {
          // The app quits while a pause is waiting for the run to be torn
          // down. dispose() closes the store; the pause resuming afterwards
          // used to read it and throw an unhandled StateError out of a
          // fire-and-forget UI action.
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          store.upsertDownload(
            DownloadRecord(
              id: 'yt-1',
              url: 'https://example.com/live.m3u8',
              fileName: 'live.m3u8',
              directory: tempDir.path,
              status: DownloadStatus.downloading,
            ),
          );
          store.close();
          final fake = await makeFakeYtDlp(slowScript);
          final pauseEntered = Completer<void>();
          final releasePause = Completer<void>();
          final engine = openEngine(
            ytDlpDownloader: _StallingPauseDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
              onPause: (_) async {
                if (!pauseEntered.isCompleted) {
                  pauseEntered.complete();
                }
                await releasePause.future;
              },
            ),
          );
          // Recovery starts the run; wait for it so the pause has a live
          // downloader to wait on.
          await waitForInfo(
            engine,
            'yt-1',
            (d) => d.status == DownloadStatus.downloading,
          );
          final pause = engine.pauseDownload('yt-1');
          await pauseEntered.future;
          // Shut down completely first, so the store is closed before the
          // pause resumes.
          await engine.dispose();
          releasePause.complete();
          await pause;
        },
      );

      test(
        'a resume still resolving when the engine is disposed does not throw',
        () async {
          // Same window, but through a path that re-reads the store instead
          // of the intent sequence. The store is closed by the time the
          // resume continues, and reading it throws out of a
          // fire-and-forget UI action.
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          store.upsertDownload(
            DownloadRecord(
              id: 'yt-1',
              url: 'https://example.com/live.m3u8',
              fileName: 'live.m3u8',
              directory: tempDir.path,
              status: DownloadStatus.paused,
            ),
          );
          store.close();
          final fake = await makeFakeYtDlp(slowScript);
          final resolveEntered = Completer<void>();
          final releaseResolve = Completer<void>();
          final engine = openEngine(
            resolveExternalTools: () async {
              if (!resolveEntered.isCompleted) {
                resolveEntered.complete();
              }
              await releaseResolve.future;
              return ExternalTools(
                ffmpegPath: p.join(tempDir.path, 'ffmpeg'),
                ytDlpPath: fake,
              );
            },
          );
          final resume = engine.resumeDownload('yt-1');
          await resolveEntered.future;
          await engine.dispose();
          releaseResolve.complete();
          await resume;
        },
      );

      test(
        'deleting a stopped media record does not resolve external tools',
        () async {
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          store.upsertDownload(
            DownloadRecord(
              id: 'yt-1',
              url: 'https://example.com/live.m3u8',
              fileName: 'live.m3u8',
              directory: tempDir.path,
              status: DownloadStatus.paused,
            ),
          );
          store.close();
          var resolutions = 0;
          final engine = openEngine(
            resolveExternalTools: () async {
              resolutions++;
              throw StateError(
                'No tools should be needed to delete a stopped row',
              );
            },
          );
          addTearDown(engine.dispose);
          await engine.deleteDownload('yt-1');
          expect(resolutions, 0);
          expect(await engine.listDownloads(), isEmpty);
        },
      );

      test(
        'dispose survives a terminal event landing while it drains',
        () async {
          // dispose() drains the event subscriptions one by one, awaiting
          // each cancel. A run finishing in that window delivers its
          // terminal event, and handling it prunes the run's subscription
          // from the same map dispose() is iterating: the loop throws and
          // shutdown stops before the store is closed.
          final fake = await makeFakeYtDlp(slowScript);
          final downloader = _ScriptedDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          final first = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/one.m3u8',
              destination: p.join(tempDir.path, 'one.m3u8'),
            ),
          );
          final second = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/two.m3u8',
              destination: p.join(tempDir.path, 'two.m3u8'),
            ),
          );
          await waitFor(() => downloader.controllers.length == 2);
          await engine.dispose();
          expect(engine.ytDlpSubscriptionCount, 0);
          // The store was closed: reading it back is possible only after
          // reopening, which fails if dispose() threw before closing.
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          addTearDown(store.close);
          expect(
            store.getDownload(first.id),
            isNotNull,
            reason: 'dispose aborted before it closed the store',
          );
          expect(store.getDownload(second.id), isNotNull);
        },
      );

      test(
        'a run that finishes as the engine shuts down keeps its row',
        () async {
          // yt-dlp exited 0 and wrote the final file, and the downloader
          // reported it — but the app quits before the engine handles the
          // event. Dropping it leaves the row downloading for a download
          // that is finished, so the next startup treats it as
          // interrupted and downloads the file again from the beginning.
          final fake = await makeFakeYtDlp(slowScript);
          final downloader = _ScriptedDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          final created = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitFor(() => downloader.controllers.containsKey(created.id));
          final finished = File(
            downloader.outputTemplates[created.id]!.replaceFirst(
              '%(ext)s',
              'mp4',
            ),
          )..writeAsBytesSync([1, 2, 3]);
          downloader.controllers[created.id]!.add(
            DownloadEvent.completed(
              downloadId: created.id,
              filePath: finished.path,
            ),
          );
          await engine.dispose();
          final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
          addTearDown(store.close);
          final record = store.getDownload(created.id);
          expect(
            record?.status,
            DownloadStatus.completed,
            reason:
                'the finished download would be re-downloaded on the next '
                'startup',
          );
          expect(record?.fileName, 'live.mp4');
        },
      );

      test('recovery does not spawn after the engine is disposed', () async {
        // Recovery runs unawaited when the engine opens, so the app can
        // quit while it still resolves the tools. dispose() kills the
        // downloader's runs and drains the event subscriptions; recovery
        // resuming afterwards used to start a yt-dlp process that nothing
        // owns any more, after shutdown.
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.upsertDownload(
          DownloadRecord(
            id: 'yt-1',
            url: 'https://example.com/live.m3u8',
            fileName: 'live.m3u8',
            directory: tempDir.path,
            status: DownloadStatus.downloading,
          ),
        );
        store.close();
        final marker = p.join(tempDir.path, 'spawned.marker');
        final fake = await makeFakeYtDlp('#!/bin/sh\ntouch $marker\nexit 0\n');
        final resolveEntered = Completer<void>();
        final releaseResolve = Completer<void>();
        final engine = openEngine(
          resolveExternalTools: () async {
            if (!resolveEntered.isCompleted) {
              resolveEntered.complete();
            }
            await releaseResolve.future;
            return ExternalTools(
              ffmpegPath: p.join(tempDir.path, 'ffmpeg'),
              ytDlpPath: fake,
            );
          },
        );
        await resolveEntered.future;
        // Shut down while recovery is still suspended at the resolve.
        final disposing = engine.dispose();
        releaseResolve.complete();
        await disposing;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          File(marker).existsSync(),
          isFalse,
          reason: 'a yt-dlp process was spawned after the engine shut down',
        );
      });

      test('a pause during startup recovery wins', () async {
        // Recovery runs unawaited when the engine opens. A pause issued
        // while it resolves the tools is the user's later intent; the
        // recovery must not start a transfer the user just stopped.
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.upsertDownload(
          DownloadRecord(
            id: 'yt-1',
            url: 'https://example.com/live.m3u8',
            fileName: 'live.m3u8',
            directory: tempDir.path,
            status: DownloadStatus.downloading,
          ),
        );
        store.close();
        final fake = await makeFakeYtDlp(slowScript);
        final runsLog = p.join(tempDir.path, 'runs.log');
        final engine = openEngine(
          ytDlpDownloader: _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          ),
        );
        final seen = <DownloadEvent>[];
        final subscription = engine.events.listen(seen.add);
        addTearDown(subscription.cancel);
        addTearDown(engine.dispose);
        // Recovery suspends at its first await inside the factory, so this
        // pause runs before it continues.
        await engine.pauseDownload('yt-1');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final after = (await engine.listDownloads()).firstWhere(
          (d) => d.id == 'yt-1',
        );
        expect(after.status, DownloadStatus.paused);
        // There is no live run to announce the pause, and the UI learns
        // state only from events: without this one the row it is showing
        // as Downloading never changes.
        expect(
          seen.whereType<DownloadStateChanged>().map((e) => e.status),
          contains(DownloadStatus.paused),
        );
        expect(engine.ytDlpSubscriptionCount, 0);
        expect(
          File(runsLog).existsSync(),
          isFalse,
          reason: 'recovery started a run for a download the user paused',
        );
      });

      test('a delete that overtakes a retry keeps the finished file', () async {
        // deleteDownload removed the row only after awaiting the
        // downloader and the run teardown, so a retry suspended in that
        // window still saw the record, deleted the finished file and
        // started a run for a row the user had already deleted.
        final fake = await makeFakeYtDlp(successScript);
        final runsLog = p.join(tempDir.path, 'runs.log');
        final downloader = _LoggingStartDownloader(
          ytDlpPath: fake,
          ffmpegDir: tempDir.path,
          logPath: runsLog,
        );
        final engine = openEngine(ytDlpDownloader: downloader);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final finished = File(p.join(tempDir.path, 'live.mp4'));
        final retry = engine.retryDownload(info.id);
        await engine.deleteDownload(info.id);
        await retry;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(await engine.listDownloads(), isEmpty);
        expect(
          finished.existsSync(),
          isTrue,
          reason: 'the retry deleted the file of a deleted row',
        );
        expect(
          File(runsLog).readAsLinesSync().length,
          1,
          reason: 'the retry started a run for a deleted row',
        );
      });

      test('cancelling a paused yt-dlp download announces cancelled', () async {
        // A paused yt-dlp download has no live run, so the downloader's
        // cancel() has nothing to kill and emits nothing. The engine then
        // writes cancelled to the store, and the UI (which reads state
        // only from events) would keep showing Paused forever.
        final fake = await makeFakeYtDlp(slowScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.downloading,
        );
        await engine.pauseDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.paused,
        );
        final seen = <DownloadEvent>[];
        final subscription = engine.events.listen(seen.add);
        addTearDown(subscription.cancel);
        await engine.cancelDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.cancelled,
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          seen.whereType<DownloadStateChanged>().map((e) => e.status),
          contains(DownloadStatus.cancelled),
        );
      });

      test('cancelling a live yt-dlp run announces cancelled once', () async {
        // The downloader announces its own cancelled state, so the engine
        // must not add a second one: the UI would flash the same row
        // twice. Checking the count, not just membership, pins that.
        final fake = await makeFakeYtDlp(slowScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.downloading,
        );
        final seen = <DownloadEvent>[];
        final subscription = engine.events.listen(seen.add);
        addTearDown(subscription.cancel);
        await engine.cancelDownload(info.id);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          seen
              .whereType<DownloadStateChanged>()
              .where((e) => e.status == DownloadStatus.cancelled)
              .length,
          1,
        );
      });

      test(
        'a cancelled playlist download drops its event subscription',
        () async {
          final fake = await makeFakeYtDlp(slowScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          await engine.cancelDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.cancelled,
          );
          // cancelDownload marks the record cancelled itself, so the
          // cancelled event may still be in flight: poll the count.
          await waitFor(() => engine.ytDlpSubscriptionCount == 0);
          expect(engine.ytDlpSubscriptionCount, 0);
        },
      );

      test(
        'a paused playlist download drops its event subscription until resumed',
        () async {
          final fake = await makeFakeYtDlp(slowScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          await engine.pauseDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.paused,
          );
          await waitFor(() => engine.ytDlpSubscriptionCount == 0);
          await engine.resumeDownload(info.id);
          expect(engine.ytDlpSubscriptionCount, 1);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(engine.ytDlpSubscriptionCount, 0);
        },
      );

      test(
        'media publication preserves an existing file at the real output path',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final existing = await File(
            p.join(tempDir.path, 'live.mp4'),
          ).writeAsString('original video');
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          final settled = await waitForInfo(
            engine,
            info.id,
            (d) =>
                d.status == DownloadStatus.completed ||
                d.status == DownloadStatus.failed,
          );
          expect(settled.status, DownloadStatus.failed);
          expect(settled.errorCode, 'file-exists');
          await engine.deleteDownload(info.id, deleteFile: true);
          expect(await existing.readAsString(), 'original video');
        },
      );

      test(
        'media rename retries when cleanup of the prior witness is blocked',
        () async {
          final downloader = _ScriptedDownloader(
            ytDlpPath: 'unused',
            ffmpegDir: tempDir.path,
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final competingFile = File(p.join(tempDir.path, 'live.mp4'));
          final race = _PublicationRace(tempDir.path, competingFile);
          // Stream callbacks run in the subscription zone. Arm the override
          // only once the staging directory has been created.
          final info = await IOOverrides.runWithIOOverrides(
            () => engine.createDownload(
              CreateDownloadRequest(
                url: 'https://example.invalid/live.m3u8',
                destination: p.join(tempDir.path, 'live.m3u8'),
                conflictPolicy: FileConflictPolicy.rename,
              ),
            ),
            race,
          );
          final controller = downloader.controllers[info.id]!;
          addTearDown(controller.close);
          final source = File(
            downloader.outputTemplates[info.id]!.replaceFirst('%(ext)s', 'mp4'),
          )..writeAsStringSync('downloaded video');
          race.armed = true;
          controller.add(
            DownloadEvent.completed(downloadId: info.id, filePath: source.path),
          );
          final settled = await waitForInfo(
            engine,
            info.id,
            (d) =>
                d.status == DownloadStatus.completed ||
                d.status == DownloadStatus.failed,
            timeout: const Duration(seconds: 2),
          );
          expect(
            settled.status,
            DownloadStatus.completed,
            reason: settled.errorMessage,
          );
          expect(settled.fileName, 'live (1).mp4');
          expect(competingFile.readAsStringSync(), 'competing file');
          expect(
            File(p.join(tempDir.path, settled.fileName)).readAsStringSync(),
            'downloaded video',
          );
          final blocker = race.blocker!;
          expect(blocker.readAsStringSync(), 'keep');
          await engine.dispose();
          blocker.deleteSync();
          final reopened = openEngine(maxConcurrent: 0);
          addTearDown(reopened.dispose);
          expect(blocker.parent.existsSync(), isFalse);
        },
      );

      for (final deleteFile in [false, true]) {
        test(
          'media delete after a stop timeout settles only on exit (deleteFile: $deleteFile)',
          () async {
            final process = _SlowStopProcess();
            final output = Completer<File>();
            final downloader = YtDlpDownloader(
              ytDlpPath: 'unused',
              ffmpegDir: tempDir.path,
              processStarter: (_, args) async {
                final template = args[args.indexOf('-o') + 1];
                output.complete(File(template.replaceFirst('%(ext)s', 'mp4')));
                return process;
              },
            );
            final engine = openEngine(ytDlpDownloader: downloader);
            addTearDown(engine.dispose);
            addTearDown(() {
              if (!process.exit.isCompleted) process.exit.complete(1);
            });
            final info = await engine.createDownload(
              CreateDownloadRequest(
                url: 'https://example.invalid/live.m3u8',
                destination: p.join(tempDir.path, 'live.m3u8'),
              ),
            );
            final source = (await output.future)
              ..writeAsStringSync('finished just before exit');
            final work = source.parent;
            // The row was removed; report that success to the UI even if
            // cleaning up the still-live process has to be deferred.
            await engine.deleteDownload(info.id, deleteFile: deleteFile);
            expect(
              source.existsSync(),
              isTrue,
              reason: 'the process has not exited',
            );
            expect(await engine.listDownloads(), isEmpty);
            process.exit.complete(0);
            await waitFor(() => engine.ytDlpSubscriptionCount == 0);
            expect(work.existsSync(), isFalse);
            final target = File(p.join(tempDir.path, 'live.mp4'));
            expect(target.existsSync(), !deleteFile);
            if (!deleteFile) {
              expect(target.readAsStringSync(), 'finished just before exit');
            }
          },
        );
      }

      test(
        'shutdown leaves a pending media delete staged until its run closes',
        () async {
          final process = _SlowStopProcess();
          final output = Completer<File>();
          final downloader = YtDlpDownloader(
            ytDlpPath: 'unused',
            ffmpegDir: tempDir.path,
            processStarter: (_, args) async {
              output.complete(
                File(
                  args[args.indexOf('-o') + 1].replaceFirst('%(ext)s', 'mp4'),
                ),
              );
              return process;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          addTearDown(() {
            if (!process.exit.isCompleted) process.exit.complete(1);
          });
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.invalid/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          final source = (await output.future)
            ..writeAsStringSync('in progress');
          final deletion = engine.deleteDownload(info.id, deleteFile: true);
          await engine.dispose();
          await deletion;
          expect(source.existsSync(), isTrue);
          process.exit.complete(1);
          await waitFor(
            () => !source.parent.existsSync(),
            timeout: const Duration(seconds: 2),
          );
        },
      );

      test(
        'media cancel removes owned work but leaves shared partials',
        () async {
          final fake = await makeFakeYtDlp(slowScript);
          final downloader = _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: p.join(tempDir.path, 'runs.log'),
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final existing = await File(
            p.join(tempDir.path, 'live.mp4.part'),
          ).writeAsString('unowned partial');
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          final work = Directory(p.dirname(downloader.outputTemplateUsed!));
          final path = downloader.outputTemplateUsed!.replaceFirst(
            '%(ext)s',
            'mp4',
          );
          await waitFor(() => File('$path.part').existsSync());
          await engine.cancelDownload(info.id);
          expect(work.existsSync(), isFalse);
          expect(await existing.readAsString(), 'unowned partial');
        },
      );

      test(
        'media retry preserves same-stem files and legacy partials',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final sibling = await File(
            p.join(tempDir.path, 'live.mkv'),
          ).writeAsString('original video');
          final legacy = await File(
            p.join(tempDir.path, 'live.m3u8.partial'),
          ).writeAsString('unowned partial');
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          await engine.retryDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(await sibling.readAsString(), 'original video');
          expect(await legacy.readAsString(), 'unowned partial');
        },
      );

      test(
        'deleteDownload with deleteFile removes the produced file',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isTrue);
          final unrelated = await File(
            p.join(tempDir.path, 'live.mkv'),
          ).writeAsString('keep this video');
          await engine.deleteDownload(info.id, deleteFile: true);
          expect(await engine.listDownloads(), isEmpty);
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isFalse);
          expect(await unrelated.readAsString(), 'keep this video');
        },
      );

      test(
        'deleteFile removes the produced file and keeps the record',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isTrue);
          final unrelated = await File(
            p.join(tempDir.path, 'live.mkv'),
          ).writeAsString('keep this video');
          await engine.deleteFile(info.id);
          expect(await engine.listDownloads(), hasLength(1));
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isFalse);
          expect(await unrelated.readAsString(), 'keep this video');
        },
      );

      for (final retry in [false, true]) {
        test(
          'media rename policy survives ${retry ? 'retry' : 'restart'} and uses the actual extension',
          () async {
            final occupied = File(p.join(tempDir.path, 'live.mp4'))
              ..writeAsStringSync('existing video');
            final fake = await makeFakeYtDlp(successScript);
            PdmEngine openMediaEngine() => openEngine(
              ytDlpDownloader: YtDlpDownloader(
                ytDlpPath: fake,
                ffmpegDir: tempDir.path,
              ),
            );
            final first = openMediaEngine();
            addTearDown(first.dispose);
            final info = await first.createDownload(
              CreateDownloadRequest(
                url: 'https://example.com/live.m3u8',
                destination: p.join(tempDir.path, 'live.m3u8'),
                conflictPolicy: FileConflictPolicy.rename,
                paused: true,
              ),
            );
            await first.dispose();
            final engine = openMediaEngine();
            addTearDown(engine.dispose);
            if (retry) {
              await engine.retryDownload(info.id);
            } else {
              await engine.resumeDownload(info.id);
            }
            final settled = await waitForInfo(
              engine,
              info.id,
              (d) =>
                  d.status == DownloadStatus.completed ||
                  d.status == DownloadStatus.failed,
            );
            expect(settled.status, DownloadStatus.completed);
            expect(settled.filePath, p.join(tempDir.path, 'live (1).mp4'));
            expect(File(settled.filePath!).existsSync(), isTrue);
            expect(occupied.readAsStringSync(), 'existing video');
          },
        );
      }

      test('renameFile renames the produced file', () async {
        final fake = await makeFakeYtDlp(successScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await engine.renameFile(info.id, 'renamed.mp4');
        expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isFalse);
        expect(File(p.join(tempDir.path, 'renamed.mp4')).existsSync(), isTrue);
        final listed = await engine.listDownloads();
        expect(listed.single.fileName, 'renamed.mp4');
      });

      test('moveFile moves the produced file', () async {
        final fake = await makeFakeYtDlp(successScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final other = Directory(p.join(tempDir.path, 'other'))..createSync();
        await engine.moveFile(info.id, other.path);
        expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isFalse);
        expect(File(p.join(other.path, 'live.mp4')).existsSync(), isTrue);
        final listed = await engine.listDownloads();
        expect(listed.single.filePath, p.join(other.path, 'live.mp4'));
      });

      test('checkForUpdate is inconclusive for a playlist URL', () async {
        final fake = await makeFakeYtDlp(successScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final result = await engine.checkForUpdate(info.id);
        expect(result.hasUpdate, isFalse);
        expect(result.inconclusive, isTrue);
        expect(result.newTotalBytes, -1);
      });

      test(
        'createDownload with paused stores a paused playlist without starting it',
        () async {
          final fake = await makeFakeYtDlp(successScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
              paused: true,
            ),
          );
          expect(info.id.startsWith('yt-'), isTrue);
          expect(info.status, DownloadStatus.paused);
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final listed = await engine.listDownloads();
          expect(
            listed.firstWhere((d) => d.id == info.id).status,
            DownloadStatus.paused,
          );
          expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isFalse);
          await engine.resumeDownload(info.id);
          final done = await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(done.fileName, 'live.mp4');
        },
      );

      test('a yt-dlp download reports one synthetic segment', () async {
        final fake = await makeFakeYtDlp(slowScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) =>
              d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
        );
        final segments = await engine.getSegments(info.id);
        expect(segments.length, 1);
        expect(segments.first.start, 0);
        expect(segments.first.end, greaterThan(0));
        expect(segments.first.downloaded, greaterThan(0));
      });

      test('a normal url still uses the native scheduler', () async {
        final data = bytesOf(2048);
        await startServer(data: data);
        final fake = await makeFakeYtDlp(successScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
          ),
        );
        expect(info.id.startsWith('dl-'), isTrue);
        final done = await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(done.fileName, 'f.bin');
        expect(File(p.join(tempDir.path, 'f.bin')).readAsBytesSync(), data);
      });

      test('recovery does not revive a download cancelled while the tools '
          'resolve', () async {
        // Recovery runs unawaited at startup: it is still resolving the
        // tools when the user opens the window and cancels a row that
        // was left queued by the previous session. That cancel is the
        // later intent. Starting the run anyway both erased the cancel
        // (the resumed transfer moves the row to downloading) and
        // downloaded a file the user just dismissed.
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.upsertDownload(
          DownloadRecord(
            id: 'yt-1',
            url: 'https://example.com/live.m3u8',
            fileName: 'live.m3u8',
            directory: tempDir.path,
            status: DownloadStatus.downloading,
          ),
        );
        store.close();
        final fake = await makeFakeYtDlp(slowScript);
        final runsLog = p.join(tempDir.path, 'runs.log');
        final engine = openEngine(
          ytDlpDownloader: _LoggingStartDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            logPath: runsLog,
          ),
        );
        addTearDown(engine.dispose);
        // Recovery starts unawaited inside the engine factory and
        // suspends at the downloader lookup, so this cancel runs first
        // without any timing help.
        await engine.cancelDownload('yt-1');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final after = (await engine.listDownloads()).firstWhere(
          (d) => d.id == 'yt-1',
        );
        expect(after.status, DownloadStatus.cancelled);
        expect(engine.ytDlpSubscriptionCount, 0);
        expect(
          File(runsLog).existsSync(),
          isFalse,
          reason: 'recovery started a run for a cancelled row',
        );
      });

      test('recovery reports a download it cannot start as failed', () async {
        // On startup a queued yt-dlp record is resumed through the
        // downloader. Without the tools there is nothing to resume, so
        // the record is marked failed — and the UI has to hear it: it
        // learns state only from events, and the initial snapshot is a
        // queued row that will never move on its own.
        final store = DownloadStore.open(p.join(tempDir.path, 'pdm.db'));
        store.upsertDownload(
          DownloadRecord(
            id: 'yt-1',
            url: 'https://example.com/live.m3u8',
            fileName: 'live.m3u8',
            directory: tempDir.path,
            status: DownloadStatus.downloading,
          ),
        );
        store.close();
        final engine = openEngine(
          externalTools: const ExternalTools(ffmpegPath: null, ytDlpPath: null),
        );
        addTearDown(engine.dispose);
        final seen = <DownloadEvent>[];
        final subscription = engine.events.listen(seen.add);
        addTearDown(subscription.cancel);
        await waitForInfo(
          engine,
          'yt-1',
          (d) => d.status == DownloadStatus.failed,
        );
        // A bare state change moves the row to Failed but carries no
        // reason (the UI sets errorMessage only from a `failed`
        // event), so the user would see Failed with nothing else.
        final failure = seen.whereType<DownloadFailed>().single;
        expect(failure.code, 'external-tools-missing');
        expect(failure.message, isNotEmpty);
      });

      test(
        'an m3u8 url without the tools throws external-tools-missing',
        () async {
          final engine = openEngine(
            externalTools: const ExternalTools(
              ffmpegPath: null,
              ytDlpPath: null,
            ),
          );
          addTearDown(engine.dispose);
          await expectLater(
            engine.createDownload(
              CreateDownloadRequest(
                url: 'https://example.com/live.m3u8',
                destination: p.join(tempDir.path, 'live.m3u8'),
              ),
            ),
            throwsA(
              isA<DownloadError>().having(
                (e) => e.code,
                'code',
                'external-tools-missing',
              ),
            ),
          );
          expect(await engine.listDownloads(), isEmpty);
        },
      );

      test(
        'a download that completes during cancelDownload stays completed',
        () async {
          // Mirrors the pause case: cancel waits for the run to tear
          // down, and a short stream can exit with its final file in
          // that window. Its completed event already reached the UI, so
          // the store must not be rewritten to cancelled underneath.
          final fake = await makeFakeYtDlp(finishDuringPauseScript);
          final cancelEntered = Completer<void>();
          final releaseCancel = Completer<void>();
          final downloader = _StallingCancelDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
            onCancel: (_) async {
              if (!cancelEntered.isCompleted) {
                cancelEntered.complete();
              }
              await releaseCancel.future;
            },
          );
          final engine = openEngine(ytDlpDownloader: downloader);
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.downloading,
          );
          final cancel = engine.cancelDownload(info.id);
          await cancelEntered.future;
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          releaseCancel.complete();
          await cancel;
          final after = (await engine.listDownloads()).firstWhere(
            (d) => d.id == info.id,
          );
          expect(after.status, DownloadStatus.completed);
        },
      );

      test('a yt-dlp download pauses and resumes', () async {
        final fake = await makeFakeYtDlp(slowScript);
        final engine = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) =>
              d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
        );
        await engine.pauseDownload(info.id);
        final paused = await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.paused,
        );
        expect(paused.downloadedBytes, greaterThan(0));
        await engine.resumeDownload(info.id);
        final done = await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(done.fileName, 'live.mp4');
        expect(File(p.join(tempDir.path, 'live.mp4')).existsSync(), isTrue);
      });

      test(
        'resuming a paused yt-dlp download announces the new state',
        () async {
          // The UI only learns a download's state from engine events, and
          // it deliberately holds a paused row at Paused when progress
          // arrives, so one in-flight chunk after a pause cannot revive
          // it. Resuming therefore has to announce the new state before
          // the resumed run's first progress line; otherwise the row
          // stays "Paused 93%" while the bytes keep climbing, even though
          // the transfer is running again.
          final fake = await makeFakeYtDlp(slowScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) =>
                d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
          );
          await engine.pauseDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.paused,
          );

          // Subscribe only once the pause has fully settled, so every
          // event seen below belongs to the resume.
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);
          await engine.resumeDownload(info.id);
          final done = await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(done.fileName, 'live.mp4');
          expect(seen, isNotEmpty);
          expect(
            seen.first,
            isA<DownloadStateChanged>()
                .having((e) => e.downloadId, 'downloadId', info.id)
                .having((e) => e.status, 'status', DownloadStatus.queued),
          );
        },
      );

      test('a paused yt-dlp download stays paused after a restart', () async {
        final fake = await makeFakeYtDlp(slowScript);
        final first = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        final created = await first.createDownload(
          CreateDownloadRequest(
            url: 'https://example.com/live.m3u8',
            destination: p.join(tempDir.path, 'live.m3u8'),
          ),
        );
        await waitForInfo(
          first,
          created.id,
          (d) =>
              d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
        );
        await first.pauseDownload(created.id);
        await waitForInfo(
          first,
          created.id,
          (d) => d.status == DownloadStatus.paused,
        );
        await first.dispose();
        final second = openEngine(
          ytDlpDownloader: YtDlpDownloader(
            ytDlpPath: fake,
            ffmpegDir: tempDir.path,
          ),
        );
        addTearDown(second.dispose);
        final restored = await waitForInfo(
          second,
          created.id,
          (d) => d.status == DownloadStatus.paused,
        );
        expect(restored.downloadedBytes, greaterThan(0));
        await second.resumeDownload(created.id);
        final done = await waitForInfo(
          second,
          created.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(done.fileName, 'live.mp4');
      });

      const probeScript = r'''#!/bin/sh
echo "$@" >> "$(dirname "$0")/probe.log"
if [ "$1" = "-J" ]; then
prev=""
for arg in "$@"; do
if [ "$prev" = "--cookies" ]; then cat "$arg" >> "$(dirname "$0")/cookies.log"; fi
prev="$arg"
done
cat <<'EOF'
{"title":"Test Video","thumbnail":"https://example.com/thumb.jpg","duration":125,"formats":[{"format_id":"18","ext":"mp4","resolution":"640x360","width":640,"height":360,"filesize":1234567,"vcodec":"avc1","acodec":"mp4a"},{"format_id":"137","ext":"mp4","resolution":"1920x1080","width":1920,"height":1080,"filesize":9876543,"vcodec":"avc1","acodec":"none"},{"format_id":"140","ext":"m4a","resolution":"audio only","filesize":234567,"vcodec":"none","acodec":"mp4a"}]}
EOF
exit 0
fi
out=""
prev=""
for arg in "$@"; do
if [ "$prev" = "-o" ]; then out="$arg"; fi
prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo "[download]  10.0% of  100.00MiB at  1.00MiB/s ETA 01:30"
echo "[download] 100% of  100.00MiB in 00:01"
mkdir -p "$(dirname "$final")"
touch "$final"
echo "$final"
exit 0
''';

      YtDlpDownloader makeProbeDownloader(String fake) =>
          YtDlpDownloader(ytDlpPath: fake, ffmpegDir: tempDir.path);

      List<String> probeLogLines() =>
          File(p.join(tempDir.path, 'probe.log')).readAsLinesSync();

      test('playlist heights do not require a CODECS attribute', () async {
        final fake = await makeFakeYtDlp(
          probeScript.replaceAll('"vcodec":"avc1",', ''),
        );
        final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
        addTearDown(engine.dispose);
        expect(
          await engine.probeStreamHeights('https://media.example/master.m3u8'),
          [1080, 360],
        );
      });

      test(
        'direct stream probing isolates page cache and returns only available heights',
        () async {
          final fake = await makeFakeYtDlp(
            probeScript.replaceFirst(
              '"resolution":"audio only"',
              '"resolution":"audio only","height":144',
            ),
          );
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          const url = 'https://media.example/feed';
          await engine.probeYtDlp(url);
          expect(await engine.probeStreamHeights(url), [1080, 360]);
          final args = probeLogLines().last;
          expect(args, contains('--ignore-config'));
          expect(args, contains('--force-generic-extractor'));
          expect(args, isNot(contains('--cookies')));
          expect(args, isNot(contains('--referer')));
        },
      );

      test(
        'probeYtDlp returns formats and serves the second call from cache',
        () async {
          final fake = await makeFakeYtDlp(probeScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          const url = 'https://www.youtube.com/watch?v=test123';
          final first = await engine.probeYtDlp(url);
          expect(first.supported, isTrue);
          expect(first.title, 'Test Video');
          expect(first.thumbnail, 'https://example.com/thumb.jpg');
          expect(first.durationSeconds, 125);
          expect(first.formats.map((f) => f.formatId).toList(), [
            '18',
            '137',
            '140',
          ]);
          final second = await engine.probeYtDlp(url);
          expect(second, first);
          // The fake ran once: the second probe came from the cache.
          expect(probeLogLines(), hasLength(1));
        },
      );

      test('probeYtDlp passes cookies to yt-dlp', () async {
        final fake = await makeFakeYtDlp(probeScript);
        final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
        addTearDown(engine.dispose);
        const url = 'https://www.youtube.com/watch?v=test123';
        final result = await engine.probeYtDlp(url, cookie: 'session=abc');
        expect(result.supported, isTrue);
        final cookies = File(
          p.join(tempDir.path, 'cookies.log'),
        ).readAsStringSync();
        expect(cookies, contains('session'));
        expect(cookies, contains('abc'));
        // Same cookies: the second probe is served from the cache.
        await engine.probeYtDlp(url, cookie: 'session=abc');
        expect(probeLogLines(), hasLength(1));
        // Without cookies is a different cache entry: yt-dlp runs again.
        await engine.probeYtDlp(url);
        expect(probeLogLines(), hasLength(2));
      });
      test('probeYtDlp enables the resolved JavaScript runtimes', () async {
        // YouTube extraction needs a JS runtime; the engine must hand
        // the resolved quickjs (plus node and bun) to yt-dlp or the
        // probe fails with "Requested format is not available".
        final fake = await makeFakeYtDlp(probeScript);
        final engine = openEngine(
          externalTools: ExternalTools(
            ffmpegPath: p.join(tempDir.path, 'ffmpeg'),
            ytDlpPath: fake,
            qjsPath: p.join(tempDir.path, 'qjs'),
          ),
        );
        addTearDown(engine.dispose);
        final result = await engine.probeYtDlp(
          'https://www.youtube.com/watch?v=test123',
        );
        expect(result.supported, isTrue);
        final line = probeLogLines().single;
        expect(line, contains('--js-runtimes'));
        expect(line, contains('quickjs:${p.join(tempDir.path, 'qjs')}'));
        expect(line, contains('node'));
        expect(line, contains('bun'));
      });

      test('probeYtDlp does not cache a failed probe', () async {
        const failingProbeScript = r'''#!/bin/sh
echo "$@" >> "$(dirname "$0")/probe.log"
if [ "$1" = "-J" ]; then
  echo "ERROR: [youtube] test123: Requested format is not available. Use --list-formats for a list of available formats" >&2
  exit 1
fi
exit 0
''';
        final fake = await makeFakeYtDlp(failingProbeScript);
        final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
        addTearDown(engine.dispose);
        const url = 'https://www.youtube.com/watch?v=test123';
        final first = await engine.probeYtDlp(url);
        expect(first.supported, isFalse);
        expect(first.errorCode, 'yt-dlp-probe-failed');
        // A failed probe is not cached: the second call runs yt-dlp
        // again, so a transient failure can heal on its own.
        final second = await engine.probeYtDlp(url);
        expect(second.supported, isFalse);
        expect(probeLogLines(), hasLength(2));
      });

      test(
        'createDownload with a video-only ytDlpFormat passes -f with bestaudio',
        () async {
          final fake = await makeFakeYtDlp(probeScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          const url = 'https://www.youtube.com/watch?v=test123';
          await engine.probeYtDlp(url);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '137',
            ),
          );
          expect(info.id.startsWith('yt-'), isTrue);
          final done = await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(done.fileName, 'video.mp4');
          final downloadLine = probeLogLines().firstWhere(
            (l) => !l.startsWith('-J'),
          );
          expect(downloadLine, contains('-f 137+bestaudio'));
        },
      );

      test(
        'createDownload with a combined ytDlpFormat passes -f verbatim',
        () async {
          final fake = await makeFakeYtDlp(probeScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          const url = 'https://www.youtube.com/watch?v=test123';
          await engine.probeYtDlp(url);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '18',
            ),
          );
          expect(info.id.startsWith('yt-'), isTrue);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          final downloadLine = probeLogLines().firstWhere(
            (l) => !l.startsWith('-J'),
          );
          expect(downloadLine, contains('-f 18 '));
          expect(downloadLine, isNot(contains('+bestaudio')));
        },
      );

      test(
        'a yt-dlp download emits queued before the first progress',
        () async {
          // The browser extension creates downloads over IPC, outside the
          // UI's datasource, so the UI learns about a new row only from an
          // engine event (it refreshes an unknown id on any event). The
          // scheduler branch emits stateChanged(queued) as soon as it
          // enqueues; the yt-dlp branch used to emit nothing until yt-dlp
          // printed its first progress line, so the row appeared seconds
          // later, when the download had already started.
          const script = r'''#!/bin/sh
echo 'PDMPLAN|["137"]|[5000000]|[]|137|NA|5000000'
echo 'PDMPROGRESS|downloading|137|500000|5000000|NA|1000000'
echo 'PDMPROGRESS|finished|137|5000000|5000000|NA|NA'
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
mkdir -p "$(dirname "$final")"
touch "$final"
echo "$final"
exit 0
''';
          final fake = await makeFakeYtDlp(script);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          final seen = <DownloadEvent>[];
          final subscription = engine.events.listen(seen.add);
          addTearDown(subscription.cancel);

          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://www.youtube.com/watch?v=test123',
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '137',
            ),
          );
          // The queued event must be observable straight away, before any
          // progress: that is what makes the row appear as soon as the
          // browser hands the download over.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(seen, isNotEmpty);
          expect(
            seen.first,
            isA<DownloadStateChanged>()
                .having((e) => e.downloadId, 'downloadId', info.id)
                .having((e) => e.status, 'status', DownloadStatus.queued),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
        },
      );

      test('retrying a yt-dlp download announces the new state', () async {
        // Same reason as resume: the UI holds a failed row at Failed
        // when progress arrives (a late chunk from the failed run must
        // not revive it), so a retry has to announce queued before the
        // restarted run's first progress line or the row stays
        // "Failed" while the transfer is visibly running again.
        final fake = await makeFakeYtDlp(probeScript);
        final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
        addTearDown(engine.dispose);
        const url = 'https://www.youtube.com/watch?v=test123';
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: url,
            destination: p.join(tempDir.path, 'video.mp4'),
            ytDlpFormat: '137',
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final seen = <DownloadEvent>[];
        final subscription = engine.events.listen(seen.add);
        addTearDown(subscription.cancel);
        await engine.retryDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(
          seen.first,
          isA<DownloadStateChanged>()
              .having((e) => e.downloadId, 'downloadId', info.id)
              .having((e) => e.status, 'status', DownloadStatus.queued),
        );
      });

      test(
        'cancelling a finished yt-dlp download keeps its chosen format',
        () async {
          // Cancel is offered for every selected row, including finished
          // ones, and it is a no-op there. It must stay a true no-op: the
          // headers and format kept for a retry are the only memory of
          // what the user picked, so dropping them means the next retry
          // silently downloads a different stream (or without cookies).
          final fake = await makeFakeYtDlp(probeScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          const url = 'https://www.youtube.com/watch?v=test123';
          await engine.probeYtDlp(url);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: url,
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '137',
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          await engine.cancelDownload(info.id);
          await engine.retryDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          final downloadLines = probeLogLines()
              .where((l) => !l.startsWith('-J'))
              .toList();
          expect(downloadLines, hasLength(2));
          expect(
            downloadLines.every((l) => l.contains('-f 137+bestaudio')),
            isTrue,
          );
        },
      );

      test('retryDownload reuses the chosen format', () async {
        final fake = await makeFakeYtDlp(probeScript);
        final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
        addTearDown(engine.dispose);
        const url = 'https://www.youtube.com/watch?v=test123';
        await engine.probeYtDlp(url);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: url,
            destination: p.join(tempDir.path, 'video.mp4'),
            ytDlpFormat: '137',
          ),
        );
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        await engine.retryDownload(info.id);
        await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        final downloadLines = probeLogLines()
            .where((l) => !l.startsWith('-J'))
            .toList();
        expect(downloadLines, hasLength(2));
        expect(
          downloadLines.every((l) => l.contains('-f 137+bestaudio')),
          isTrue,
        );
      });

      test(
        'a two-stream yt-dlp download reports one monotonic progress',
        () async {
          // Mirrors a `<video>+bestaudio` pick: each stream prints its
          // own 0→100%; the row must not restart at 100%, and the run
          // only completes when yt-dlp exits with the final file.
          const twoStreamScript = r'''#!/bin/sh
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo 'PDMPLAN|["137", "140"]|[5000000, 1000000]|[]|137+140|NA|6000000'
echo 'PDMPROGRESS|downloading|137|500000|5000000|NA|1000000'
echo 'PDMPROGRESS|downloading|137|2500000|5000000|NA|1000000'
echo 'PDMPROGRESS|downloading|137|5000000|5000000|NA|1000000'
echo 'PDMPROGRESS|finished|137|5000000|5000000|NA|NA'
echo 'PDMPROGRESS|downloading|140|100000|1000000|NA|500000'
echo 'PDMPROGRESS|downloading|140|1000000|1000000|NA|500000'
echo 'PDMPROGRESS|finished|140|1000000|1000000|NA|NA'
mkdir -p "$(dirname "$final")"
touch "$final"
echo "$final"
exit 0
''';
          final fake = await makeFakeYtDlp(twoStreamScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          final progresses = <({int downloaded, int total})>[];
          final subscription = engine.events.listen((event) {
            if (event is DownloadProgress) {
              progresses.add((
                downloaded: event.downloadedBytes,
                total: event.totalBytes,
              ));
            }
          });
          addTearDown(subscription.cancel);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://www.youtube.com/watch?v=test123',
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '137',
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(progresses, isNotEmpty);
          var lastPercent = 0.0;
          var reachedEnd = false;
          for (final p in progresses) {
            final percent = p.total <= 0 ? 0.0 : p.downloaded * 100 / p.total;
            // Never backwards: a second stream restarting at 0% is the
            // "downloads again once it hits 100%" symptom.
            expect(percent, greaterThanOrEqualTo(lastPercent - 0.01));
            // Once the run is at the end it must stay there: a drop back
            // after the merge starts would read as a new download.
            if (reachedEnd) {
              expect(percent, closeTo(100, 0.01));
            }
            reachedEnd = percent >= 100 - 0.01;
            lastPercent = percent;
          }
          // The video stream finishing (5 of 6 MB) is not the whole run.
          final videoDone = progresses.firstWhere(
            (p) => p.downloaded == 5000000 && p.total == 6000000,
          );
          expect(
            videoDone.downloaded * 100 / videoDone.total,
            closeTo(83.3, 0.1),
          );
          expect(progresses.last.total, 6000000);
          expect(progresses.last.downloaded, 6000000);
        },
      );

      test(
        'a yt-dlp download is not started twice while it is running',
        () async {
          // A second start for the same id (recovery racing a start, or a
          // duplicate retry) must not spawn a second yt-dlp: two
          // processes writing one output restart the download mid-flight.
          const loggingSlowScript = r'''#!/bin/sh
echo "run" >> "$(dirname "$0")/runs.log"
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then out="$arg"; fi
  prev="$arg"
done
final=$(printf '%s' "$out" | sed 's/%(ext)s/mp4/')
echo "[download]  10.0% of  100.00MiB at  1.00MiB/s ETA 01:30"
mkdir -p "$(dirname "$final")"
touch "$final.part"
sleep 3
echo "[download] 100% of  100.00MiB in 00:03"
touch "$final"
echo "$final"
exit 0
''';
          final fake = await makeFakeYtDlp(loggingSlowScript);
          final engine = openEngine(
            ytDlpDownloader: YtDlpDownloader(
              ytDlpPath: fake,
              ffmpegDir: tempDir.path,
            ),
          );
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://example.com/live.m3u8',
              destination: p.join(tempDir.path, 'live.m3u8'),
            ),
          );
          await waitForInfo(
            engine,
            info.id,
            (d) =>
                d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
          );
          // Retrying a download that is still running must not spawn a
          // second yt-dlp for the same output: two processes writing one
          // file restart the transfer mid-flight, which is exactly the
          // "reaches 100% and downloads again" report.
          await engine.retryDownload(info.id);
          await engine.retryDownload(info.id);
          expect(engine.ytDlpSubscriptionCount, 1);
          expect(
            File(p.join(tempDir.path, 'runs.log')).readAsLinesSync().length,
            1,
          );
          await engine.cancelDownload(info.id);
        },
      );

      test(
        'probeYtDlp without the tools throws external-tools-missing',
        () async {
          final engine = openEngine(
            externalTools: const ExternalTools(
              ffmpegPath: null,
              ytDlpPath: null,
            ),
          );
          addTearDown(engine.dispose);
          await expectLater(
            engine.probeYtDlp('https://www.youtube.com/watch?v=test123'),
            throwsA(
              isA<DownloadError>().having(
                (e) => e.code,
                'code',
                'external-tools-missing',
              ),
            ),
          );
        },
      );

      test(
        'createDownload with ytDlpFormat without the tools throws external-tools-missing',
        () async {
          final engine = openEngine(
            externalTools: const ExternalTools(
              ffmpegPath: null,
              ytDlpPath: null,
            ),
          );
          addTearDown(engine.dispose);
          await expectLater(
            engine.createDownload(
              CreateDownloadRequest(
                url: 'https://www.youtube.com/watch?v=test123',
                destination: p.join(tempDir.path, 'video.mp4'),
                ytDlpFormat: '137',
              ),
            ),
            throwsA(
              isA<DownloadError>().having(
                (e) => e.code,
                'code',
                'external-tools-missing',
              ),
            ),
          );
          expect(await engine.listDownloads(), isEmpty);
        },
      );

      test(
        'a chosen-format download pauses and resumes through yt-dlp',
        () async {
          final fake = await makeFakeYtDlp(slowScript);
          final engine = openEngine(ytDlpDownloader: makeProbeDownloader(fake));
          addTearDown(engine.dispose);
          final info = await engine.createDownload(
            CreateDownloadRequest(
              url: 'https://www.youtube.com/watch?v=test123',
              destination: p.join(tempDir.path, 'video.mp4'),
              ytDlpFormat: '137',
            ),
          );
          expect(info.id.startsWith('yt-'), isTrue);
          await waitForInfo(
            engine,
            info.id,
            (d) =>
                d.status == DownloadStatus.downloading && d.downloadedBytes > 0,
          );
          await engine.pauseDownload(info.id);
          await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.paused,
          );
          await engine.resumeDownload(info.id);
          final done = await waitForInfo(
            engine,
            info.id,
            (d) => d.status == DownloadStatus.completed,
          );
          expect(done.fileName, 'video.mp4');
        },
      );
    });

    group('file conflict policy', () {
      test('throws file-exists when the destination exists', () async {
        await File(p.join(tempDir.path, 'f.bin')).writeAsBytes(bytesOf(16));
        final engine = openEngine();
        addTearDown(engine.dispose);
        await expectLater(
          engine.createDownload(
            CreateDownloadRequest(
              url: 'http://127.0.0.1:9/f.bin',
              destination: p.join(tempDir.path, 'f.bin'),
            ),
          ),
          throwsA(
            isA<DownloadError>().having((e) => e.code, 'code', 'file-exists'),
          ),
        );
      });

      test('overwrite proceeds when the destination exists', () async {
        final data = bytesOf(4096);
        await startServer(data: data);
        await File(p.join(tempDir.path, 'f.bin')).writeAsBytes(bytesOf(16));
        final engine = openEngine(maxConnections: 2);
        addTearDown(engine.dispose);
        final info = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:${server.port}/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
            conflictPolicy: FileConflictPolicy.overwrite,
          ),
        );
        expect(info.fileName, 'f.bin');
        final done = await waitForInfo(
          engine,
          info.id,
          (d) => d.status == DownloadStatus.completed,
        );
        expect(done.fileName, 'f.bin');
        expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
      });

      test('rename picks the next free name', () async {
        await File(p.join(tempDir.path, 'f.bin')).writeAsBytes(bytesOf(16));
        // No concurrent slots: the jobs never start, so the test only
        // checks the names createDownload picks and nothing writes to
        // the temp dir while tearDown deletes it.
        final engine = openEngine(maxConcurrent: 0);
        addTearDown(engine.dispose);
        final first = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:9/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
            conflictPolicy: FileConflictPolicy.rename,
          ),
        );
        expect(first.fileName, 'f (1).bin');
        final second = await engine.createDownload(
          CreateDownloadRequest(
            url: 'http://127.0.0.1:9/f.bin',
            destination: p.join(tempDir.path, 'f.bin'),
            conflictPolicy: FileConflictPolicy.rename,
          ),
        );
        expect(second.fileName, 'f (2).bin');
      });
    });
  });

  group('runDownload command', () {
    test('downloads a file and returns exit code 0', () async {
      final data = bytesOf(2048);
      final server = _TestServer(data: data);
      await server.start();
      addTearDown(server.close);
      final tempDir = await Directory.systemTemp.createTemp(
        'pdm-engine-cli-test-',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final out = StringBuffer();
      final code = await runDownload(
        CliResult(
          command: 'download',
          url: 'http://127.0.0.1:${server.port}/f.bin',
          directory: tempDir.path,
          databasePath: p.join(tempDir.path, 'pdm.db'),
          maxConnections: 2,
        ),
        out: out,
      );
      expect(code, 0);
      expect(out.toString(), contains('Done'));
      expect(await File(p.join(tempDir.path, 'f.bin')).readAsBytes(), data);
    });
  });
}
