import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_core/download_core.dart';
import 'package:download_limiter/download_limiter.dart';
import 'package:download_transport/download_transport.dart' show HttpTransport;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'memory_sink.dart';

class _RepresentationTransport implements DownloadTransport {
  _RepresentationTransport({
    this.supportsRange = false,
    required this.bodyFor,
  });

  final bool supportsRange;
  final Stream<List<int>> Function(int? start, int? end, int request) bodyFor;
  final ranges = <(int?, int?)>[];

  @override
  Future<ResourceInfo> probe(Uri url, {Map<String, String>? headers}) async =>
      ResourceInfo(
        finalUrl: url,
        statusCode: 200,
        contentLength: 4,
        supportsRange: supportsRange,
        eTag: null,
        lastModified: null,
        contentDisposition: null,
        contentType: null,
        fileName: 'file.bin',
      );

  @override
  Future<RangeValidation> validateRange(
    Uri url, {
    required int start,
    required int end,
    Map<String, String>? headers,
  }) async => const RangeValidation.valid(totalBytes: 4);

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
  }) {
    ranges.add((start, end));
    return bodyFor(start, end, ranges.length);
  }

  @override
  void close() {}
}

class _ThrowingCloseSink extends MemorySink {
  @override
  Future<void> close() async {
    throw StateError('close failed');
  }
}

void main() {
  test('a stalled body fails instead of waiting indefinitely', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final release = Completer<void>();
    addTearDown(() async {
      release.complete();
      await server.close(force: true);
    });
    server.listen((request) async {
      final response = request.response;
      response.headers.contentLength = 2;
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      response.bufferOutput = false;
      response.add([1]);
      await response.flush();
      await release.future;
      response.add([2]);
      try {
        await response.close();
      } on HttpException {
        // The timeout may already have disconnected the client.
      }
    });
    final transport = HttpTransport();
    addTearDown(transport.close);
    final task = DownloadTask(
      transport: transport,
      sink: MemorySink(),
      url: Uri.parse('http://127.0.0.1:${server.port}/file'),
      id: 'stalled',
      readTimeout: const Duration(milliseconds: 100),
      maxRetries: 0,
    );
    await expectLater(
      task.run().timeout(const Duration(milliseconds: 600)),
      throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'timeout')),
    );
  });
  late HttpServer server;
  late Uri base;

  final body = List<int>.generate(1024, (i) => i % 256);
  final bigBody = List<int>.generate(5 * 1024 * 1024, (i) => i % 256);
  final lyingBody = List<int>.generate(2048, (i) => i % 256);

  final requestedRanges = <String>[];
  final ifRangeHeaders = <String?>[];
  final cookieHeaders = <String?>[];
  final refererHeaders = <String?>[];
  var flakyRemaining = 1;
  var getCount = 0;
  var dropRemaining = 1;

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      cookieHeaders.add(request.headers.value('cookie'));
      refererHeaders.add(request.headers.value('referer'));
      final path = request.uri.path;
      final response = request.response;
      try {
        if (path == '/not-found') {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        if (path == '/empty') {
          if (request.method == 'HEAD') {
            response.statusCode = HttpStatus.ok;
            response.headers.contentLength = 0;
            await response.close();
            return;
          }
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = 0;
          await response.close();
          return;
        }
        if (path == '/lying-head') {
          // HEAD lies about the size (1024) while the representation
          // is 2048 bytes; the range responses carry the true total.
          if (request.method == 'HEAD') {
            response.statusCode = HttpStatus.ok;
            response.headers.contentLength = 1024;
            response.headers.set('accept-ranges', 'bytes');
            response.headers.set('etag', '"v1"');
            await response.close();
            return;
          }
          final range = request.headers.value('range');
          if (range != null) {
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
            if (match != null) {
              final start = int.parse(match.group(1)!);
              final endText = match.group(2)!;
              final end = endText.isEmpty
                  ? lyingBody.length - 1
                  : int.parse(endText);
              response.statusCode = HttpStatus.partialContent;
              response.headers.set(
                'content-range',
                'bytes $start-$end/${lyingBody.length}',
              );
              response.headers.contentLength = end - start + 1;
              response.add(lyingBody.sublist(start, end + 1));
              await response.close();
              return;
            }
          }
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = lyingBody.length;
          response.add(lyingBody);
          await response.close();
          return;
        }
        if (path == '/zero-head') {
          // HEAD claims zero bytes while GET returns a 100-byte body.
          if (request.method == 'HEAD') {
            response.statusCode = HttpStatus.ok;
            response.headers.contentLength = 0;
            await response.close();
            return;
          }
          final data100 = List<int>.generate(100, (i) => i % 256);
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = data100.length;
          response.add(data100);
          await response.close();
          return;
        }
        if (path == '/flaky') {
          getCount++;
          final range = request.headers.value('range');
          if (request.method == 'GET' &&
              range == 'bytes=512-1023' &&
              flakyRemaining > 0) {
            flakyRemaining--;
            response.statusCode = HttpStatus.internalServerError;
            await response.close();
            return;
          }
          // Falls through to the /file behavior below.
        }
        if (path == '/slow-big') {
          if (request.method == 'HEAD') {
            response.statusCode = HttpStatus.ok;
            response.headers.contentLength = bigBody.length;
            response.headers.set('accept-ranges', 'bytes');
            response.headers.set('etag', '"v1"');
            await response.close();
            return;
          }
          final range = request.headers.value('range');
          ifRangeHeaders.add(request.headers.value('if-range'));
          requestedRanges.add(range ?? 'full');
          if (range != null) {
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
            if (match != null) {
              final start = int.parse(match.group(1)!);
              final endText = match.group(2)!;
              final end = endText.isEmpty
                  ? bigBody.length - 1
                  : int.parse(endText);
              response.statusCode = HttpStatus.partialContent;
              response.headers.set(
                'content-range',
                'bytes $start-$end/${bigBody.length}',
              );
              response.headers.contentLength = end - start + 1;
              const chunkSize = 128 * 1024;
              for (var offset = start; offset <= end; offset += chunkSize) {
                final chunkEnd = offset + chunkSize - 1 > end
                    ? end
                    : offset + chunkSize - 1;
                response.add(bigBody.sublist(offset, chunkEnd + 1));
                await response.flush();
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              await response.close();
              return;
            }
          }
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = bigBody.length;
          response.add(bigBody);
          await response.close();
          return;
        }
        const total = 1024;
        final data = body;
        if (request.method == 'HEAD') {
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = total;
          if (path != '/no-range') {
            response.headers.set('accept-ranges', 'bytes');
          }
          if (path == '/weak-tag') {
            response.headers.set('etag', 'W/"opaque-validator"');
          } else if (path == '/invalid-tag') {
            response.headers.set('etag', 'invalid-opaque-validator');
          } else if (!path.startsWith('/untagged')) {
            response.headers.set('etag', '"v1"');
          }
          response.headers.contentType = ContentType(
            'application',
            'octet-stream',
          );
          response.headers.set(
            'content-disposition',
            'attachment; filename="archive.zip"',
          );
          await response.close();
          return;
        }
        if (path == '/drop-body' &&
            request.method == 'GET' &&
            dropRemaining > 0 &&
            request.headers.value('range') != 'bytes=0-0') {
          // Declare the full range, send half of it, then close: the
          // client sees the connection end mid-body.
          dropRemaining--;
          final dropRange = request.headers.value('range');
          final dropMatch = dropRange == null
              ? null
              : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(dropRange);
          final dropStart = dropMatch == null
              ? 0
              : int.parse(dropMatch.group(1)!);
          final dropEndText = dropMatch?.group(2) ?? '';
          final dropEnd = dropEndText.isEmpty
              ? total - 1
              : int.parse(dropEndText);
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            'content-range',
            'bytes $dropStart-$dropEnd/$total',
          );
          response.headers.contentLength = dropEnd - dropStart + 1;
          final half = (dropEnd - dropStart + 1) ~/ 2;
          response.add(data.sublist(dropStart, dropStart + half));
          await response.flush();
          await response.close();
          return;
        }
        final range = request.headers.value('range');
        requestedRanges.add(range ?? 'full');
        ifRangeHeaders.add(request.headers.value('if-range'));
        if (path == '/untagged-bad-total' && range == 'bytes=0-0') {
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('content-range', 'bytes 0-0/0');
          response.add([0]);
          await response.close();
          return;
        }
        if (path == '/untagged-redirect' && range == 'bytes=0-0') {
          await response.redirect(Uri.parse('/file'));
          return;
        }
        if (path == '/untagged-get-tag' && range != null) {
          response.headers.set('etag', '"from-get"');
        }
        if ((path == '/untagged-416' ||
                (path == '/untagged-late-416' && range != 'bytes=0-0')) &&
            range != null) {
          response.statusCode = 416;
          await response.close();
          return;
        }
        if (range != null && path != '/no-range' && path != '/untagged-200') {
          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          if (match != null) {
            final start = int.parse(match.group(1)!);
            final endText = match.group(2)!;
            final end = endText.isEmpty ? total - 1 : int.parse(endText);
            if (path == '/range-then-200' && range != 'bytes=0-0') {
              // Passes the 1-byte validation, then answers a real
              // segment range with the full body.
              response.statusCode = HttpStatus.ok;
              response.headers.contentLength = total;
              response.add(data);
              await response.close();
              return;
            }
            response.statusCode = HttpStatus.partialContent;
            response.headers.set('content-range', 'bytes $start-$end/$total');
            response.headers.contentLength = end - start + 1;
            response.add(data.sublist(start, end + 1));
            await response.close();
            return;
          }
        }
        response.statusCode = HttpStatus.ok;
        response.headers.contentLength = total;
        response.add(data);
        await response.close();
      } catch (_) {
        // Client went away (cancel test) — ignore.
      }
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  setUp(() {
    requestedRanges.clear();
    ifRangeHeaders.clear();
    cookieHeaders.clear();
    refererHeaders.clear();
    flakyRemaining = 1;
    dropRemaining = 1;
    getCount = 0;
  });

  DownloadTask taskFor(
    String path, {
    required MemorySink sink,
    int maxConnections = 4,
    int maxRetries = 3,
    Duration retryDelay = const Duration(milliseconds: 10),
    String? cookie,
    String? referrer,
  }) {
    return DownloadTask(
      transport: HttpTransport(),
      sink: sink,
      url: base.resolve(path),
      id: 'test-1',
      maxConnections: maxConnections,
      maxRetries: maxRetries,
      retryDelay: retryDelay,
      cookie: cookie,
      referrer: referrer,
    );
  }

  group('SegmentPlanner', () {
    test('splits evenly with no gaps or overlaps', () {
      final segments = planSegments(totalBytes: 1000, maxConnections: 4);
      expect(segments.length, 4);
      expect(segments.map((s) => s.id), [0, 1, 2, 3]);
      expect(segments.first.start, 0);
      expect(segments.last.end, 999);
      for (var i = 0; i < segments.length; i++) {
        expect(segments[i].length, 250);
        if (i > 0) {
          expect(segments[i].start, segments[i - 1].end! + 1);
        }
      }
    });

    test('hands the remainder to the first segments', () {
      final segments = planSegments(totalBytes: 1001, maxConnections: 4);
      expect(segments.map((s) => s.length), [251, 250, 250, 250]);
    });

    test('caps segments at the byte count', () {
      final segments = planSegments(totalBytes: 3, maxConnections: 4);
      expect(segments.length, 3);
      expect(segments.map((s) => s.length), [1, 1, 1]);
    });

    test('unknown length plans one open segment', () {
      final segments = planSegments(totalBytes: null, maxConnections: 4);
      expect(segments.length, 1);
      expect(segments.single.start, 0);
      expect(segments.single.end, isNull);
    });

    test('zero length plans nothing', () {
      expect(planSegments(totalBytes: 0, maxConnections: 4), isEmpty);
    });
  });

  group('representation consistency', () {
    final url = Uri.parse('https://example.test/file');

    for (final (path, validator) in [
      ('/untagged', 'missing'),
      ('/weak-tag', 'weak'),
      ('/invalid-tag', 'invalid'),
    ]) {
      test('splits fresh ranges without reusing $validator ETag bytes', () async {
        final previous = Logger.root.level;
        Logger.root.level = Level.FINE;
        final messages = <String>[];
        final listener = Logger.root.onRecord.listen((record) {
          messages.add(record.message);
        });
        addTearDown(() async {
          await listener.cancel();
          Logger.root.level = previous;
        });
        final sink = MemorySink();
        final transport = HttpTransport();
        addTearDown(transport.close);
        final task = DownloadTask(
          transport: transport,
          sink: sink,
          url: base.resolve(path),
          id: 'unvalidated',
          maxConnections: 2,
          resumeFrom: const [
            SegmentProgress(segmentId: 0, start: 0, end: 511, downloaded: 256),
          ],
        );
        final result = await task.run();
        expect(result.status, DownloadStatus.completed);
        expect(sink.bytes, body);
        expect(requestedRanges.first, 'bytes=0-0');
        expect(requestedRanges.skip(1), unorderedEquals([
          'bytes=0-511', 'bytes=512-1023',
        ]));
        expect(ifRangeHeaders, everyElement(isNull));
        expect(task.eTag, isNull);
        final log = messages.join('\n');
        expect(log, contains('segmented=true'));
        expect(log, contains('validator=$validator'));
        expect(log, contains('segmentBlockers=none'));
        expect(log, isNot(contains('opaque-validator')));
      });
    }

    test('uses a strong ETag found only on the range probe', () async {
      final sink = MemorySink();
      final task = taskFor('/untagged-get-tag', sink: sink, maxConnections: 2);
      await task.run();
      expect(task.eTag, '"from-get"');
      expect(ifRangeHeaders, [null, '"from-get"', '"from-get"']);
      expect(sink.bytes, body);
    });

    for (final issue in ['bad-total', 'redirect']) {
      test('rejects inconsistent range probe: $issue', () async {
        final sink = MemorySink();
        await taskFor('/untagged-$issue', sink: sink).run();
        expect(requestedRanges.first, 'bytes=0-0');
        expect(requestedRanges.last, 'full');
        expect(requestedRanges, everyElement(isIn(['bytes=0-0', 'full'])));
        expect(sink.bytes, body);
      });
    }

    for (final status in [200, 416]) {
      test('restarts with a full GET on $status during range probe', () async {
        final sink = MemorySink();
        await taskFor('/untagged-$status', sink: sink).run();
        expect(requestedRanges, ['bytes=0-0', 'full']);
        expect(sink.bytes, body);
      });
    }

    test('falls back to a full GET if a segment returns 416', () async {
      final sink = MemorySink();
      await taskFor('/untagged-late-416', sink: sink, maxConnections: 2).run();
      expect(requestedRanges.first, 'bytes=0-0');
      expect(requestedRanges, contains('bytes=0-511'));
      expect(requestedRanges.last, 'full');
      expect(sink.bytes, body);
    });

    test('retry without ETag restarts only the interrupted segment', () async {
      final sink = MemorySink();
      var interrupted = false;
      final transport = _RepresentationTransport(
        supportsRange: true,
        bodyFor: (start, end, _) async* {
          if (start == null) {
            yield [1, 2, 3, 4];
          } else if (start == 0) {
            yield [1, 2];
          } else if (!interrupted) {
            interrupted = true;
            yield [9];
            throw const DownloadError('network', 'Body interrupted');
          } else {
            yield [3, 4];
          }
        },
      );
      final result = await DownloadTask(
        transport: transport,
        sink: sink,
        url: url,
        id: 'retry',
        maxConnections: 2,
        retryDelay: Duration.zero,
      ).run();
      expect(transport.ranges, unorderedEquals([(0, 1), (2, 3), (2, 3)]));
      expect(result.downloadedBytes, 4);
      expect(sink.bytes, [1, 2, 3, 4]);
    });

    test('reuses a checkpoint when only the signed query rotated', () async {
      final sink = MemorySink();
      // The partial file already holds the first 256 saved bytes.
      await sink.write(0, body.sublist(0, 256));
      final task = DownloadTask(
        transport: HttpTransport(),
        sink: sink,
        url: base.resolve('/file?fresh=1'),
        id: 'signed-resume',
        maxConnections: 2,
        resumeFrom: const [
          SegmentProgress(segmentId: 0, start: 0, end: 511, downloaded: 256),
          SegmentProgress(segmentId: 1, start: 512, end: 1023, downloaded: 0),
        ],
        resumeETag: '"v1"',
        resumeFinalUrl: base.resolve('/file?sig=old'),
      );
      final result = await task.run();
      expect(result.status, DownloadStatus.completed);
      expect(sink.bytes, body);
      expect(requestedRanges.first, 'bytes=0-0');
      expect(
        requestedRanges.skip(1),
        unorderedEquals(['bytes=256-511', 'bytes=512-1023']),
      );
    });

    test('follows rotating signed URL queries within one transfer', () async {
      final fixture = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fixture.close(force: true));
      final source = Uri.parse('http://127.0.0.1:${fixture.port}/download');
      final data = List<int>.generate(8, (i) => i);
      final ranges = <String>[];
      var signatures = 0;
      fixture.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/download') {
          // A CDN signed URL gets fresh credentials on every redirect.
          await response.redirect(Uri.parse('/file?sig=${++signatures}'));
          return;
        }
        final range = request.headers.value('range');
        response.headers.set('etag', '"v1"');
        if (request.method == 'HEAD') {
          response.headers.set('accept-ranges', 'bytes');
          response.headers.contentLength = data.length;
        } else {
          ranges.add(range ?? 'full');
          if (range == null) {
            response.headers.contentLength = data.length;
            response.add(data);
          } else {
            final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
            final start = int.parse(match.group(1)!);
            final end = int.parse(match.group(2)!);
            response.statusCode = HttpStatus.partialContent;
            response.headers.set(
              'content-range',
              'bytes $start-$end/${data.length}',
            );
            response.headers.contentLength = end - start + 1;
            response.add(data.sublist(start, end + 1));
          }
        }
        await response.close();
      });
      final transport = HttpTransport();
      addTearDown(transport.close);
      final sink = MemorySink();
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: source,
        id: 'rotating-signed-url',
        maxConnections: 2,
      );
      final result = await task.run();
      expect(result.status, DownloadStatus.completed);
      expect(sink.bytes, data);
      expect(ranges, ['bytes=0-0', ...ranges.skip(1)]);
      expect(ranges.skip(1).toSet(), {'bytes=0-3', 'bytes=4-7'});
      expect(signatures, greaterThanOrEqualTo(4));
    });

    for (final (changedTarget, hasTag) in [
      (true, true), (false, true), (true, false), (false, false),
    ]) {
      test(
        'rejects a ranged response with a changed ${changedTarget ? 'target' : 'total'} (ETag: $hasTag)',
        () async {
          final fixture = await HttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          addTearDown(() => fixture.close(force: true));
          final source = Uri.parse('http://127.0.0.1:${fixture.port}/file');
          var requestedSecondSegment = false;
          fixture.listen((request) async {
            final response = request.response;
            final range = request.headers.value('range');
            if (range == 'bytes=2-3') requestedSecondSegment = true;
            if (changedTarget && request.uri.path == '/file') {
              await response.redirect(
                Uri.parse(range == 'bytes=2-3' ? '/b' : '/a'),
              );
              return;
            }
            if (hasTag) response.headers.set('etag', '"v1"');
            if (request.method == 'HEAD') {
              response.headers.set('accept-ranges', 'bytes');
              response.headers.contentLength = 4;
            } else if (range == null) {
              final body = changedTarget ? [3, 3, 3, 3] : [3, 3, 3, 3, 3];
              response.headers.contentLength = body.length;
              response.add(body);
            } else {
              final (start, end, total, bytes) = switch (range) {
                'bytes=0-0' => (0, 0, 4, [1]),
                'bytes=0-1' => (0, 1, 4, [1, 1]),
                'bytes=2-3' => (2, 3, changedTarget ? 4 : 5, [2, 2]),
                _ => throw StateError('Unexpected range $range'),
              };
              response.statusCode = HttpStatus.partialContent;
              response.headers.set('content-range', 'bytes $start-$end/$total');
              response.add(bytes);
            }
            await response.close();
          });
          final transport = HttpTransport();
          addTearDown(transport.close);
          final sink = MemorySink();
          final task = DownloadTask(
            transport: transport,
            sink: sink,
            url: source,
            id: 'changed-resource',
            maxConnections: 2,
          );
          final result = await task.run();
          expect(result.status, DownloadStatus.completed);
          expect(requestedSecondSegment, isTrue);
          expect(result.totalBytes, changedTarget ? 4 : 5);
          expect(sink.bytes, changedTarget ? [3, 3, 3, 3] : [3, 3, 3, 3, 3]);
        },
      );
    }

    test(
      'restarts an interrupted full GET rather than splicing bytes',
      () async {
        final sink = MemorySink();
        final transport = _RepresentationTransport(
          bodyFor: (start, _, request) async* {
            if (request == 1) {
              yield [1, 1];
              throw const DownloadError('network', 'Body interrupted');
            }
            yield [2, 2, 2, 2].sublist(start ?? 0);
          },
        );
        final result = await DownloadTask(
          transport: transport,
          sink: sink,
          url: url,
          id: 'interrupted',
          retryDelay: Duration.zero,
        ).run();
        expect(result.status, DownloadStatus.completed);
        expect(sink.bytes, [2, 2, 2, 2]);
        expect(transport.ranges, [(null, null), (null, null)]);
      },
    );

    test('repeated full GET interruptions exhaust the retry budget', () async {
      final transport = _RepresentationTransport(
        bodyFor: (_, _, request) async* {
          if (request > 2) {
            throw const DownloadError(
              'fixture-exhausted',
              'Unexpected request',
            );
          }
          yield [1];
          throw const DownloadError('network', 'Body interrupted');
        },
      );
      final task = DownloadTask(
        transport: transport,
        sink: MemorySink(),
        url: url,
        id: 'budget',
        maxRetries: 1,
        retryDelay: Duration.zero,
      );
      await expectLater(
        task.run(),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'network')),
      );
      expect(task.status, DownloadStatus.failed);
      expect(transport.ranges, [(null, null), (null, null)]);
    });

    test('pausing a full GET restarts it without spending a retry', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final sink = MemorySink();
      final transport = _RepresentationTransport(
        bodyFor: (start, _, request) async* {
          if (request == 1) {
            yield [1, 1];
            await release.future;
            yield [1, 1];
          } else {
            yield [2, 2, 2, 2].sublist(start ?? 0);
          }
        },
      );
      final task = DownloadTask(
        transport: transport,
        sink: sink,
        url: url,
        id: 'paused',
        maxRetries: 0,
      );
      final progress = task.events.firstWhere((e) => e is DownloadProgress);
      final run = task.run();
      await progress;
      task.pause();
      release.complete();
      task.resume();
      expect((await run).status, DownloadStatus.completed);
      expect(sink.bytes, [2, 2, 2, 2]);
      expect(transport.ranges, [(null, null), (null, null)]);
    });
  });

  group('DownloadTask', () {
    test('single-stream downloads the exact bytes', () async {
      final sink = MemorySink();
      final task = taskFor('/no-range', sink: sink);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(info.downloadedBytes, 1024);
      expect(info.totalBytes, 1024);
      expect(sink.bytes, body);
    });

    test('segmented download uses several ranges and exact bytes', () async {
      final sink = MemorySink();
      final task = taskFor('/file', sink: sink, maxConnections: 4);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(info.fileName, 'archive.zip');
      expect(sink.bytes, body);
      final ranges = requestedRanges.where((r) => r != 'full').toSet();
      expect(ranges.length, greaterThanOrEqualTo(2));
    });

    test('emits progress and a completed event', () async {
      final sink = MemorySink();
      final task = taskFor('/file', sink: sink);
      final events = <DownloadEvent>[];
      task.events.listen(events.add);
      await task.run();
      expect(
        events.whereType<DownloadProgress>().map((e) => e.downloadedBytes),
        contains(1024),
      );
      expect(events.whereType<DownloadCompleted>(), isNotEmpty);
      expect(
        events
            .whereType<DownloadStateChanged>()
            .map((e) => e.status)
            .contains(DownloadStatus.completed),
        isTrue,
      );
    });

    test('progress events report a non-zero download speed', () async {
      final sink = MemorySink();
      final task = taskFor('/slow-big', sink: sink, maxConnections: 1);
      final events = <DownloadEvent>[];
      task.events.listen(events.add);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      // The download takes ~2s (5 MiB in 128 KiB chunks with a 50 ms
      // delay), so the speed window elapses and the rate is measured.
      final speeds = events
          .whereType<DownloadProgress>()
          .map((e) => e.bytesPerSecond)
          .toList();
      expect(speeds.any((s) => s > 0), isTrue);
    });

    test('zero-length file completes immediately', () async {
      final sink = MemorySink();
      final task = taskFor('/empty', sink: sink);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(info.downloadedBytes, 0);
      expect(sink.bytes, isEmpty);
    });

    test(
      'a HEAD total contradicted by Content-Range uses the range total',
      () async {
        final sink = MemorySink();
        final task = taskFor('/lying-head', sink: sink, maxConnections: 4);
        final info = await task.run();
        expect(info.status, DownloadStatus.completed);
        expect(info.totalBytes, 2048);
        expect(info.downloadedBytes, 2048);
        expect(sink.bytes, lyingBody);
      },
    );

    test(
      'a full GET uses its own length when HEAD claims an empty file',
      () async {
        final sink = MemorySink();
        final task = taskFor('/zero-head', sink: sink);
        final result = await task.run();
        expect(result.status, DownloadStatus.completed);
        expect(result.totalBytes, 100);
        expect(sink.bytes, List<int>.generate(100, (i) => i));
      },
    );

    test('pause stops progress and resume finishes', () async {
      final sink = MemorySink();
      final task = taskFor('/slow-big', sink: sink, maxConnections: 2);
      final events = <DownloadEvent>[];
      task.events.listen(events.add);
      final run = task.run();
      await task.events
          .where((e) => e is DownloadProgress)
          .cast<DownloadProgress>()
          .firstWhere((e) => e.downloadedBytes > 0)
          .timeout(const Duration(seconds: 5));
      task.pause();
      expect(task.status, DownloadStatus.paused);
      final atPause = task.downloadedBytes;
      expect(atPause, greaterThan(0));
      ifRangeHeaders.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(task.downloadedBytes, atPause);
      task.resume();
      final info = await run;
      expect(info.status, DownloadStatus.completed);
      expect(sink.bytes, bigBody);
      expect(ifRangeHeaders, contains('"v1"'));
    });

    test(
      'sends Cookie and Referer on the probe and on segment streams',
      () async {
        final sink = MemorySink();
        final task = taskFor(
          '/file',
          sink: sink,
          cookie: 'session=abc',
          referrer: 'https://example.com/page',
        );
        final info = await task.run();
        expect(info.status, DownloadStatus.completed);
        expect(sink.bytes, body);
        expect(cookieHeaders, isNotEmpty);
        expect(cookieHeaders.every((h) => h == 'session=abc'), isTrue);
        expect(refererHeaders, isNotEmpty);
        expect(
          refererHeaders.every((h) => h == 'https://example.com/page'),
          isTrue,
        );
      },
    );

    test('sends no Cookie or Referer headers without them', () async {
      final sink = MemorySink();
      final task = taskFor('/file', sink: sink);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(cookieHeaders.every((h) => h == null), isTrue);
      expect(refererHeaders.every((h) => h == null), isTrue);
    });

    test('cancel stops the download', () async {
      final sink = MemorySink();
      final task = taskFor('/slow-big', sink: sink, maxConnections: 2);
      final run = task.run();
      await task.events
          .where((e) => e is DownloadProgress)
          .cast<DownloadProgress>()
          .firstWhere((e) => e.downloadedBytes > 0)
          .timeout(const Duration(seconds: 5));
      task.cancel();
      final info = await run;
      expect(info.status, DownloadStatus.cancelled);
      expect(info.downloadedBytes, lessThan(bigBody.length));
    });

    test('cancel interrupts a pending token-bucket wait', () async {
      final sink = MemorySink();
      final limiter = BandwidthLimiter(globalBytesPerSecond: 1);
      addTearDown(limiter.dispose);
      final task = DownloadTask(
        transport: HttpTransport(),
        sink: sink,
        url: base.resolve('/file'),
        id: 'test-1',
        maxConnections: 1,
        retryDelay: const Duration(milliseconds: 10),
        limiter: limiter,
      );
      final run = task.run();
      // Let the probe and range validation finish so the task is
      // waiting on the bucket, not still probing.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (task.status != DownloadStatus.downloading) {
        if (DateTime.now().isAfter(deadline)) {
          fail('task never started downloading');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      task.cancel();
      final info = await run.timeout(const Duration(seconds: 5));
      expect(info.status, DownloadStatus.cancelled);
    });

    test('retries a transient 500 and still completes', () async {
      final sink = MemorySink();
      final task = taskFor('/flaky', sink: sink, maxConnections: 2);
      final info = await task.run();
      expect(info.status, DownloadStatus.completed);
      expect(sink.bytes, body);
      expect(getCount, greaterThanOrEqualTo(2));
    });

    test(
      'a dropped connection mid-body is retried and still completes',
      () async {
        final sink = MemorySink();
        final task = taskFor('/drop-body', sink: sink, maxConnections: 2);
        final info = await task.run();
        expect(info.status, DownloadStatus.completed);
        expect(sink.bytes, body);
      },
    );

    test('404 fails the task', () async {
      final sink = MemorySink();
      final task = taskFor('/not-found', sink: sink);
      await expectLater(
        task.run(),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'http-404')),
      );
      expect(task.status, DownloadStatus.failed);
    });

    test(
      'falls back to single-stream when a range is ignored mid-run',
      () async {
        final sink = MemorySink();
        final task = taskFor('/range-then-200', sink: sink, maxConnections: 4);
        final info = await task.run();
        expect(info.status, DownloadStatus.completed);
        expect(sink.bytes, body);
      },
    );

    test(
      'a throwing sink.close() fails the task instead of completing it',
      () async {
        final sink = _ThrowingCloseSink();
        final task = taskFor('/no-range', sink: sink);
        final events = <DownloadEvent>[];
        task.events.listen(events.add);
        await expectLater(
          task.run(),
          throwsA(
            isA<DownloadError>().having((e) => e.code, 'code', 'close-failed'),
          ),
        );
        expect(task.status, DownloadStatus.failed);
        expect(
          events.whereType<DownloadFailed>().map((e) => e.code),
          contains('close-failed'),
        );
      },
    );
  });
}
