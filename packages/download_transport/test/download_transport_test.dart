import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_api/download_api.dart' as api;
import 'package:download_transport/download_transport.dart';
import 'package:download_transport/download_transport.dart' as adapter;
import 'package:test/test.dart';

void main() {
  test('adapter barrel re-exports the API port and response types', () {
    expect(adapter.DownloadTransport, api.DownloadTransport);
    expect(adapter.ResourceInfo, api.ResourceInfo);
    expect(adapter.RangeValidation, api.RangeValidation);
    final transport = HttpTransport();
    addTearDown(transport.close);
    expect(transport, isA<api.DownloadTransport>());
  });

  late HttpServer server;
  late HttpTransport transport;
  late Uri base;

  final body = List<int>.generate(1024, (i) => i % 256);

  String? lastAcceptEncoding;
  String? lastCookie;
  String? lastReferer;
  var signedCounter = 0;

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      lastCookie = request.headers.value('cookie');
      lastReferer = request.headers.value('referer');
      final path = request.uri.path;
      final response = request.response;
      try {
        if (path == '/not-found') {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        if (path == '/redirect') {
          response.statusCode = HttpStatus.found;
          response.headers.set('location', '/file');
          await response.close();
          return;
        }
        if (path == '/signed') {
          // A CDN signed URL gets fresh credentials on every redirect.
          final signature = ++signedCounter;
          response.statusCode = HttpStatus.found;
          response.headers.set('location', '/file?sig=$signature');
          await response.close();
          return;
        }
        if (path == '/redirect-chain') {
          // A chain of relative redirects: each hop resolves
          // against the previous URL, not the original one.
          response.statusCode = HttpStatus.found;
          response.headers.set('location', 'sub/redirect2');
          await response.close();
          return;
        }
        if (path == '/sub/redirect2') {
          response.statusCode = HttpStatus.found;
          response.headers.set('location', 'file');
          await response.close();
          return;
        }
        if (path == '/big') {
          // Large body: the client must receive data incrementally and
          // cancelling after the first chunk must stop the rest.
          const total = 5 * 1024 * 1024;
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = total;
          final chunk = List<int>.filled(80 * 1024, 7);
          for (var i = 0; i < 64; i++) {
            response.add(chunk);
            await response.flush();
          }
          await response.close();
          return;
        }
        if (path == '/no-head' && request.method == 'HEAD') {
          response.statusCode = HttpStatus.methodNotAllowed;
          await response.close();
          return;
        }
        final total = path == '/no-head' ? 512 : 1024;
        final data = body.sublist(0, total);
        if (request.method == 'HEAD') {
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = total;
          if (path == '/repeated-accept-ranges') {
            response.headers.noFolding('accept-ranges');
            response.headers.add('accept-ranges', 'custom');
            response.headers.add('accept-ranges', 'bytes');
          } else if (path == '/combined-accept-ranges') {
            response.headers.set('accept-ranges', 'custom, Bytes');
          } else if (path != '/no-range') {
            response.headers.set('accept-ranges', 'bytes');
          }
          response.headers.set('etag', '"v1"');
          response.headers.set(
            'last-modified',
            'Wed, 21 Oct 2015 07:28:00 GMT',
          );
          response.headers.contentType = ContentType(
            'application',
            'octet-stream',
          );
          // A bare '%' is not valid percent-encoding: decoding it
          // must not throw (review item 22).
          response.headers.set(
            'content-disposition',
            path == '/bad-disposition'
                ? 'attachment; filename="100%.bin"'
                : 'attachment; filename="archive.zip"',
          );
          await response.close();
          return;
        }
        if (path == '/gzip' || path == '/gzip-range') {
          // A server that gzips only when the client asks for it, like
          // a real CDN: with autoUncompress the client decompresses a
          // body whose Content-Length is the compressed size.
          lastAcceptEncoding = request.headers.value('accept-encoding');
          final acceptsGzip = (lastAcceptEncoding ?? '').contains('gzip');
          final slice = path == '/gzip-range' ? body.sublist(100, 200) : body;
          final hasRange = request.headers.value('range') != null;
          response.statusCode = hasRange
              ? HttpStatus.partialContent
              : HttpStatus.ok;
          if (hasRange) {
            response.headers.set('accept-ranges', 'bytes');
            response.headers.set('content-range', 'bytes 100-199/1024');
          }
          if (acceptsGzip) {
            final gzipped = gzip.encode(slice);
            response.headers.set('content-encoding', 'gzip');
            response.headers.contentLength = gzipped.length;
            response.add(gzipped);
          } else {
            response.headers.contentLength = slice.length;
            response.add(slice);
          }
          await response.close();
          return;
        }
        if (path == '/wrong-range' && request.headers.value('range') != null) {
          // Answers 206 for a range the client never asked for.
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('accept-ranges', 'bytes');
          response.headers.set('content-range', 'bytes 500-599/1024');
          response.headers.contentLength = 100;
          response.add(body.sublist(500, 600));
          await response.close();
          return;
        }
        if (path == '/no-content-range' &&
            request.headers.value('range') != null) {
          // Answers 206 with no Content-Range at all.
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('accept-ranges', 'bytes');
          response.headers.contentLength = 100;
          response.add(body.sublist(0, 100));
          await response.close();
          return;
        }
        final range = request.headers.value('range');
        if (range != null && path != '/no-range') {
          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          if (match != null) {
            final start = int.parse(match.group(1)!);
            final endText = match.group(2)!;
            final end = endText.isEmpty ? total - 1 : int.parse(endText);
            response.statusCode = HttpStatus.partialContent;
            response.headers.set('accept-ranges', 'bytes');
            response.headers.set('content-range', 'bytes $start-$end/$total');
            if (path == '/repeated-etag') {
              response.headers.noFolding('etag');
              response.headers.add('etag', '"v1"');
              response.headers.add('etag', '"v2"');
            }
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
    transport = HttpTransport();
  });

  tearDownAll(() async {
    transport.close();
    await server.close(force: true);
  });

  group('probe', () {
    test('returns size, range support, validators and file name', () async {
      final info = await transport.probe(base.resolve('/file'));
      expect(info.statusCode, HttpStatus.ok);
      expect(info.contentLength, 1024);
      expect(info.supportsRange, isTrue);
      expect(info.eTag, '"v1"');
      expect(info.lastModified, 'Wed, 21 Oct 2015 07:28:00 GMT');
      expect(info.contentType, 'application/octet-stream');
      expect(info.fileName, 'archive.zip');
    });

    test(
      'a bare percent in Content-Disposition falls back to the path segment',
      () async {
        final info = await transport.probe(base.resolve('/bad-disposition'));
        expect(info.fileName, 'bad-disposition');
      },
    );

    test(
      'detects byte range support in repeated Accept-Ranges fields',
      () async {
        final info = await transport.probe(
          base.resolve('/repeated-accept-ranges'),
        );
        expect(info.supportsRange, isTrue);
      },
    );

    test(
      'detects byte range support in a combined Accept-Ranges field',
      () async {
        final info = await transport.probe(
          base.resolve('/combined-accept-ranges'),
        );
        expect(info.supportsRange, isTrue);
      },
    );

    test('follows redirects and reports the final URL', () async {
      final info = await transport.probe(base.resolve('/redirect'));
      expect(info.finalUrl, base.resolve('/file'));
      expect(info.contentLength, 1024);
    });

    test('a chain of relative redirects resolves each hop in turn', () async {
      final info = await transport.probe(base.resolve('/redirect-chain'));
      expect(info.finalUrl, base.resolve('/sub/file'));
      expect(info.contentLength, 1024);
    });

    test('falls back to a range GET when HEAD is not allowed', () async {
      final info = await transport.probe(base.resolve('/no-head'));
      expect(info.contentLength, 512);
      expect(info.supportsRange, isTrue);
    });

    test('throws DownloadError on 404', () async {
      await expectLater(
        transport.probe(base.resolve('/not-found')),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'http-404')),
      );
    });

    test('sends Cookie and Referer headers when given', () async {
      final info = await transport.probe(
        base.resolve('/file'),
        headers: const {
          'cookie': 'session=abc; theme=dark',
          'referer': 'https://example.com/page',
        },
      );
      expect(info.contentLength, 1024);
      expect(lastCookie, 'session=abc; theme=dark');
      expect(lastReferer, 'https://example.com/page');
    });

    test('sends no Cookie or Referer headers when none are given', () async {
      await transport.probe(base.resolve('/file'));
      expect(lastCookie, isNull);
      expect(lastReferer, isNull);
    });
  });

  group('validateRange', () {
    test('accepts a matching 206 response', () async {
      final result = await transport.validateRange(
        base.resolve('/file'),
        start: 0,
        end: 99,
      );
      expect(result.valid, isTrue);
      expect(result.totalBytes, 1024);
    });

    test('rejects a server that ignores Range with 200', () async {
      final result = await transport.validateRange(
        base.resolve('/no-range'),
        start: 0,
        end: 99,
      );
      expect(result.valid, isFalse);
      expect(result.reason, isNotEmpty);
    });

    test('sends Cookie and Referer headers when given', () async {
      final result = await transport.validateRange(
        base.resolve('/file'),
        start: 0,
        end: 99,
        headers: const {
          'cookie': 'session=abc',
          'referer': 'https://example.com/page',
        },
      );
      expect(result.valid, isTrue);
      expect(lastCookie, 'session=abc');
      expect(lastReferer, 'https://example.com/page');
    });
  });

  group('openStream', () {
    test('aborts the connection when response headers do not arrive', () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final socket = Completer<Socket>();
      final disconnected = Completer<void>();
      listener.listen((connection) {
        socket.complete(connection);
        connection.listen((_) {}, onDone: disconnected.complete);
      });
      addTearDown(() async {
        if (socket.isCompleted) (await socket.future).destroy();
      });
      final bounded = HttpTransport(
        requestTimeout: const Duration(milliseconds: 250),
      );
      addTearDown(bounded.close);
      final url = Uri.parse('http://127.0.0.1:${listener.port}/file');
      await expectLater(
        bounded
            .openStream(url)
            .drain<void>()
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'timeout')),
      );
      expect(socket.isCompleted, isTrue);
      await disconnected.future.timeout(const Duration(seconds: 2));
    });

    test('rejects a 206 with ambiguous ETag fields during resume', () async {
      await expectLater(
        transport
            .openStream(
              base.resolve('/repeated-etag'),
              start: 0,
              end: 99,
              ifRange: '"v1"',
            )
            .drain<void>(),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'range-ignored'),
        ),
      );
    });

    test('downloads the exact bytes', () async {
      final bytes = await transport
          .openStream(base.resolve('/file'))
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body);
    });

    test('never asks for gzip: the server sees identity', () async {
      final bytes = await transport
          .openStream(base.resolve('/gzip'))
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body);
      expect(lastAcceptEncoding, 'identity');
    });

    test('a range over a gzip body streams the raw slice', () async {
      final bytes = await transport
          .openStream(base.resolve('/gzip-range'), start: 100, end: 199)
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body.sublist(100, 200));
    });

    test('downloads an exact byte range', () async {
      final bytes = await transport
          .openStream(base.resolve('/file'), start: 100, end: 199)
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body.sublist(100, 200));
    });

    test('accepts a 206 from a rotated signed query on the same path', () async {
      final bytes = await transport
          .openStream(
            base.resolve('/signed'),
            start: 100,
            end: 199,
            expectedFinalUrl: base.resolve('/file?sig=old'),
            expectedTotalBytes: 1024,
          )
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body.sublist(100, 200));
    });

    test('rejects a 206 from a different resource path', () async {
      await expectLater(
        transport
            .openStream(
              base.resolve('/redirect'),
              start: 100,
              end: 199,
              expectedFinalUrl: base.resolve('/other'),
              expectedTotalBytes: 1024,
            )
            .drain<void>(),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'range-ignored'),
        ),
      );
    });

    test('sends Cookie and Referer headers on a segment stream', () async {
      final bytes = await transport
          .openStream(
            base.resolve('/file'),
            start: 100,
            end: 199,
            headers: const {
              'cookie': 'session=abc',
              'referer': 'https://example.com/page',
            },
          )
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
      expect(bytes, body.sublist(100, 200));
      expect(lastCookie, 'session=abc');
      expect(lastReferer, 'https://example.com/page');
    });

    test('throws DownloadError on 404', () async {
      await expectLater(
        transport
            .openStream(base.resolve('/not-found'))
            .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk)),
        throwsA(isA<DownloadError>().having((e) => e.code, 'code', 'http-404')),
      );
    });

    test('a 200 answer to a Range request throws range-ignored', () async {
      // /no-range ignores Range and answers 200 with the full body.
      // Yielding that body into a segment offset would write the
      // wrong bytes; the task must fail fast instead, before any
      // chunk is consumed.
      await expectLater(
        transport
            .openStream(base.resolve('/no-range'), start: 0, end: 99)
            .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk)),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'range-ignored'),
        ),
      );
    });

    test('a 206 for the wrong range throws range-ignored', () async {
      // The server answers bytes 500-599 to a request for 0-99:
      // streaming those bytes into the 0-99 segment would write
      // them at the wrong offsets yet still complete.
      await expectLater(
        transport
            .openStream(base.resolve('/wrong-range'), start: 0, end: 99)
            .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk)),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'range-ignored'),
        ),
      );
    });

    test('a 206 without Content-Range throws range-ignored', () async {
      await expectLater(
        transport
            .openStream(base.resolve('/no-content-range'), start: 0, end: 99)
            .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk)),
        throwsA(
          isA<DownloadError>().having((e) => e.code, 'code', 'range-ignored'),
        ),
      );
    });

    test('cancelling the stream stops the download', () async {
      final received = <int>[];
      final firstChunk = Completer<void>();
      final subscription = transport.openStream(base.resolve('/big')).listen((
        chunk,
      ) {
        received.addAll(chunk);
        if (!firstChunk.isCompleted) {
          firstChunk.complete();
        }
      });
      await firstChunk.future.timeout(const Duration(seconds: 5));
      await subscription.cancel().timeout(const Duration(seconds: 2));
      expect(received.isNotEmpty, isTrue);
      expect(received.length, lessThan(5 * 1024 * 1024));
    });
  });
}
