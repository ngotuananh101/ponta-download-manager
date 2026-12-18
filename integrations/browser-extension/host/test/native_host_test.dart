import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';
import 'package:pdm_native_host/src/native_host.dart';
import 'package:pdm_native_host/src/native_message_codec.dart';

class MockIpcClient extends Mock implements IpcClient {}

/// A native port whose write side is already gone: [add] throws the same
/// kind of IO error a closed stdout/stderr sink raises.
class ThrowingSink implements StreamSink<List<int>> {
  final _closed = Completer<void>();
  final error = FileSystemException('native port closed');
  var addCount = 0;

  @override
  void add(List<int> data) {
    addCount++;
    throw error;
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final data in stream) {
      add(data);
    }
  }

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    throw error;
  }

  @override
  Future<void> get done => _closed.future;
}

DownloadInfo info({String id = 'dl-1'}) {
  return DownloadInfo(
    id: id,
    url: 'http://127.0.0.1:9/f.bin',
    fileName: 'f.bin',
    status: DownloadStatus.queued,
    totalBytes: 1000,
  );
}

YtDlpProbeResult probeResult() {
  return const YtDlpProbeResult(
    supported: true,
    title: 'Test video',
    thumbnail: 'https://example.com/thumb.jpg',
    durationSeconds: 120,
    formats: [
      YtDlpFormat(
        formatId: '18',
        ext: 'mp4',
        resolution: '640x360',
        width: 640,
        height: 360,
        vcodec: 'avc1',
        acodec: 'mp4a',
      ),
    ],
  );
}

void main() {
  setUpAll(() {
    registerFallbackValue('');
    registerFallbackValue(Duration.zero);
    registerFallbackValue(
      CreateDownloadRequest(
        url: 'http://127.0.0.1:9/f.bin',
        destination: '/tmp/dl/f.bin',
      ),
    );
  });

  group('NativeHost', () {
    late MockIpcClient client;

    setUp(() {
      client = MockIpcClient();
      when(() => client.close()).thenAnswer((_) async {});
    });

    Future<List<Map<String, Object?>>> runWith(
      NativeHost host,
      List<Map<String, Object?>> messages,
    ) async {
      final input = StreamController<List<int>>();
      final output = StreamController<List<int>>();
      final replies = <Map<String, Object?>>[];
      final replySub = NativeMessageCodec.decode(
        output.stream,
      ).listen(replies.add);
      final run = host.run(input.stream, output.sink);
      for (final message in messages) {
        input.add(NativeMessageCodec.encode(message));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await input.close();
      await run;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await replySub.cancel();
      await output.close();
      return replies;
    }

    NativeHost host({Future<IpcClient> Function()? factory}) {
      return NativeHost(
        clientFactory: factory ?? () async => client,
        downloadDirectory: '/tmp/dl',
      );
    }

    const magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567';
    const torrentId = 't1:1797552000000:0123456789abcdef0123456789abcdef';
    const torrentMessage = {'type': 'torrent.offer', 'id': torrentId, 'magnet': magnet};
    const torrentParams = {'id': torrentId, 'magnet': magnet};

    test('torrent offers reject extra fields and oversized UTF-8 without launching', () async {
      final replies = await runWith(host(factory: () async => fail('must not connect')), [
        {...torrentMessage, 'Referer': 'https://example.invalid/'},
        {...torrentMessage, 'magnet': '$magnet&dn=${'é' * 8200}'},
        {...torrentMessage, 'id': 'invalid'},
      ]);
      expect(replies.map((reply) => reply['code']), everyElement('invalid-params'));
    });

    test('malformed native torrent input never enters logs', () async {
      final records = <LogRecord>[];
      final sub = Logger.root.onRecord.listen(records.add);
      addTearDown(sub.cancel);
      final frame = NativeMessageCodec.encode(torrentMessage);
      frame[frame.length - 1] = 0x21;
      final output = StreamController<List<int>>();
      final received = output.stream.toList();
      await host(factory: () async => fail('must not connect')).run(Stream.value(frame), output.sink);
      await output.close();
      expect(await received, isEmpty);
      expect(records.map((record) => record.message), ['Dropping malformed native message']);
    });

    test('torrent offer retries explicit not-ready responses using the same ID', () async {
      var requests = 0;
      when(() => client.request('torrent.offer', torrentParams, any())).thenAnswer((_) async {
        if (++requests == 1) throw const DownloadError('torrent-not-ready', magnet);
        return {'accepted': true};
      });
      final replies = await runWith(host(), [torrentMessage]);
      expect(replies.single, {'id': torrentId, 'ok': true});
      expect(requests, 2);
    });

    test('torrent errors do not retry busy, quit, or old desktop', () async {
      for (final (code, expected) in <(String, String)>[
        ('torrent-busy', 'torrent-busy'),
        ('torrent-unavailable', 'torrent-unavailable'),
        (IpcErrorCode.unknownMethod, 'torrent-upgrade-required'),
      ]) {
        var requests = 0;
        when(() => client.request('torrent.offer', torrentParams, any())).thenAnswer((_) async {
          requests++;
          throw DownloadError(code, magnet);
        });
        final replies = await runWith(host(), [torrentMessage]);
        expect(replies.single['code'], expected);
        expect(replies.single['message'], isNot(contains(magnet)));
        expect(requests, 1);
      }
    });

    test('lost torrent ACK can reconcile through the pinned IPC client', () async {
      var requests = 0;
      when(() => client.reconnect(helloTimeout: any(named: 'helloTimeout'))).thenAnswer((_) async {});
      when(() => client.request('torrent.offer', torrentParams, any())).thenAnswer((_) async {
        if (++requests == 1) throw const DownloadError(IpcErrorCode.timeout, magnet);
        return {'accepted': true};
      });
      final replies = await runWith(host(), [torrentMessage]);
      expect(replies.single, {'id': torrentId, 'ok': true});
      expect(requests, 2);
      verify(() => client.reconnect(helloTimeout: any(named: 'helloTimeout'))).called(1);
    });

    test('rejected pinned reconnect never opens a fresh desktop session', () async {
      var connects = 0;
      var requests = 0;
      when(() => client.reconnect(helloTimeout: any(named: 'helloTimeout'))).thenThrow(
        const DownloadError(IpcErrorCode.unauthorized, magnet),
      );
      when(() => client.request('torrent.offer', torrentParams, any())).thenAnswer((_) async {
        requests++;
        throw const DownloadError(IpcErrorCode.connectionClosed, magnet);
      });
      final replies = await runWith(host(factory: () async { connects++; return client; }), [torrentMessage]);
      expect(replies.single['code'], 'torrent-outcome-unknown');
      expect(replies.single['message'], isNot(contains(magnet)));
      expect(connects, 1);
      expect(requests, 1);
    });

    test('a repeated uncertain offer on the native port never switches desktop sessions', () async {
      var connects = 0;
      when(() => client.reconnect(helloTimeout: any(named: 'helloTimeout'))).thenThrow(
        const DownloadError(IpcErrorCode.unauthorized, magnet),
      );
      when(() => client.request('torrent.offer', torrentParams, any())).thenThrow(
        const DownloadError(IpcErrorCode.connectionClosed, magnet),
      );
      final replies = await runWith(host(factory: () async { connects++; return client; }),
        [torrentMessage, torrentMessage]);
      expect(replies.map((reply) => reply['code']), everyElement('torrent-outcome-unknown'));
      expect(connects, 1);
      verify(() => client.request('torrent.offer', torrentParams, any())).called(1);
    });

    test('torrent launch deadline never sends an offer through a late client', () async {
      final lateClient = Completer<IpcClient>();
      final output = StreamController<List<int>>();
      final firstReply = NativeMessageCodec.decode(output.stream).first;
      final native = NativeHost(clientFactory: () => lateClient.future, downloadDirectory: '/tmp/dl',
        torrentOfferTimeout: const Duration(milliseconds: 20));
      final run = native.run(Stream.value(NativeMessageCodec.encode(torrentMessage)), output.sink);
      try {
        expect((await firstReply.timeout(const Duration(seconds: 1)))['code'], 'torrent-unavailable');
      } finally {
        lateClient.complete(client);
        await run;
        await output.close();
      }
      verifyNever(() => client.request('torrent.offer', torrentParams, any()));
      verify(() => client.close()).called(1);
    });

    test('torrent readiness deadline reports a known rejection, not an unknown outcome', () async {
      when(() => client.request('torrent.offer', torrentParams, any())).thenThrow(
        const DownloadError('torrent-not-ready', magnet),
      );
      final native = NativeHost(clientFactory: () async => client, downloadDirectory: '/tmp/dl',
        torrentOfferTimeout: const Duration(milliseconds: 50));
      final replies = await runWith(native, [torrentMessage]);
      expect(replies.single['code'], 'torrent-not-ready');
      verify(() => client.request('torrent.offer', torrentParams, any())).called(1);
    });

    test('torrent success needs an explicit acceptance flag', () async {
      when(() => client.request('torrent.offer', torrentParams, any())).thenAnswer((_) async => {});
      final replies = await runWith(host(), [torrentMessage]);
      expect(replies.single['code'], 'torrent-outcome-unknown');
    });

    const streamMessage = {
      'type': 'stream.download',
      'id': 'r1',
      'url': 'https://media.example/feed?sig=secret-sentinel',
      'streamKind': 'dash',
    };

    test(
      'sync uses the running desktop only, forwards edits and returns just the list',
      () async {
        final native = NativeHost(
          clientFactory: () async => fail('must not launch PDM'),
          runningClientFactory: () async => client,
          downloadDirectory: '/tmp/dl',
        );
        const edits = {'files.example': true};
        when(
          () => client.request('settings.exclusions.sync', {'edits': edits}),
        ).thenAnswer(
          (_) async => {
            'excludedSites': ['files.example'],
            'other': 'ignored',
          },
        );
        final replies = await runWith(native, [
          {'id': '1', 'type': 'settings.exclusions.sync', 'edits': edits},
          {
            'id': '2',
            'type': 'settings.exclusions.sync',
            'edits': {'https://foo/': true},
          },
        ]);
        expect(replies.first, {
          'id': '1',
          'ok': true,
          'excludedSites': ['files.example'],
        });
        expect(replies.last['ok'], false);
      },
    );

    test(
      'settings without a running-only connector never use the launch factory',
      () async {
        var launches = 0;
        final native = host(
          factory: () async {
            launches++;
            return client;
          },
        );
        final replies = await runWith(native, [
          {
            'id': 'x',
            'type': 'settings.exclusions.sync',
            'edits': <String, bool>{},
          },
        ]);
        expect(launches, 0);
        expect(replies.single['code'], 'settings-unavailable');
      },
    );

    test(
      'incompatible replies never report a successful sync or probe',
      () async {
        final native = NativeHost(
          clientFactory: () async => client,
          runningClientFactory: () async => client,
          downloadDirectory: '/tmp/dl',
        );
        when(
          () => client.request('settings.exclusions.sync', any()),
        ).thenAnswer(
          (_) async => {
            'excludedSites': ['https://example.org/path'],
          },
        );
        when(
          () => client.request('stream.probe', any(), IpcClient.probeTimeout),
        ).thenAnswer(
          (_) async => {
            'heights': ['invalid'],
          },
        );
        final replies = await runWith(native, [
          {
            'id': 'x',
            'type': 'settings.exclusions.sync',
            'edits': <String, bool>{},
          },
          {...streamMessage, 'type': 'stream.probe'},
        ]);
        expect(replies.first['code'], 'settings-unavailable');
        expect(replies.last['code'], 'stream-probe-failed');
      },
    );

    test(
      'stream probe returns only heights and typed selection reaches IPC',
      () async {
        when(
          () => client.request('stream.probe', {
            'url': streamMessage['url'],
          }, IpcClient.probeTimeout),
        ).thenAnswer(
          (_) async => {
            'heights': [1080, 720],
          },
        );
        when(
          () => client.createDownload(any(), streamHeight: 720),
        ).thenAnswer((_) async => info());
        final replies = await runWith(host(), [
          {...streamMessage, 'type': 'stream.probe'},
          {...streamMessage, 'height': 720},
          {...streamMessage, 'height': 'best'},
          {...streamMessage, 'type': 'stream.probe', 'cookie': 'bad'},
        ]);
        expect(replies.first, {
          'id': 'r1',
          'ok': true,
          'heights': [1080, 720],
        });
        expect(replies[1]['ok'], true);
        expect(replies[2]['ok'], false);
        expect(replies[3]['ok'], false);
      },
    );

    test('typed native stream creates a credential-free rename job', () async {
      when(
        () => client.createDownload(any()),
      ).thenAnswer((_) async => info(id: 'yt-1'));
      final replies = await runWith(host(), [streamMessage]);
      expect(replies.single, {'id': 'r1', 'ok': true, 'downloadId': 'yt-1'});
      final request =
          verify(() => client.createDownload(captureAny())).captured.single
              as CreateDownloadRequest;
      expect(request.streamKind, StreamKind.dash);
      expect(request.url, streamMessage['url']);
      expect(request.destination, '/tmp/dl/stream');
      expect(request.cookie, isNull);
      expect(request.referrer, isNull);
      expect(request.conflictPolicy, FileConflictPolicy.rename);
    });

    test('typed native stream uses a safe title as its destination stem', () async {
      when(() => client.createDownload(any())).thenAnswer((_) async => info());
      final replies = await runWith(host(), [
        {...streamMessage, 'title': ' ../Bài 3.1: Cài đặt\\part\n<> '},
        {...streamMessage, 'title': ' CON.lesson. '},
        {...streamMessage, 'title': ' ... / <> '},
        {...streamMessage, 'title': '界' * 100},
      ]);
      expect(replies.map((r) => r['ok']), everyElement(isTrue));
      final requests = verify(() => client.createDownload(captureAny())).captured
          .cast<CreateDownloadRequest>();
      expect(requests.map((r) => r.destination), [
        '/tmp/dl/Bài 3.1 Cài đặt part.mpd',
        '/tmp/dl/_CON.lesson.mpd',
        '/tmp/dl/stream',
        '/tmp/dl/${'界' * 73}.mpd',
      ]);
    });

    test('stream title is accepted only as text on stream.download', () async {
      final replies = await runWith(host(), [
        {...streamMessage, 'title': 1},
        {...streamMessage, 'title': null},
        {...streamMessage, 'type': 'stream.probe', 'title': 'Lesson'},
      ]);
      expect(replies.map((r) => r['code']), everyElement(IpcErrorCode.invalidParams));
      verifyNever(() => client.createDownload(any()));
    });

    test(
      'typed native command rejects bad kinds, URL userinfo, and credential fields',
      () async {
        final replies = await runWith(host(), [
          {...streamMessage, 'streamKind': null},
          {...streamMessage, 'streamKind': 'other'},
          {...streamMessage, 'streamKind': 1},
          {...streamMessage, 'cookie': 'unexpected'},
          {...streamMessage, 'url': 'https://user@media.example/feed'},
        ]);
        expect(replies, hasLength(5));
        expect(
          replies.map((r) => r['code']),
          everyElement(IpcErrorCode.invalidParams),
        );
        verifyNever(() => client.createDownload(any()));
      },
    );

    test(
      'old IPC engine is reported without falling back to plain create',
      () async {
        when(() => client.createDownload(any())).thenThrow(
          const DownloadError(IpcErrorCode.unknownMethod, 'Unknown method'),
        );
        final replies = await runWith(host(), [streamMessage]);
        expect(replies.single['code'], 'stream-upgrade-required');
        expect(
          replies.single['message'],
          'Update PDM and its browser host to download detected streams.',
        );
        verify(() => client.createDownload(any())).called(1);
      },
    );

    for (final code in [IpcErrorCode.timeout, IpcErrorCode.connectionClosed]) {
      test(
        'typed create $code reports an unknown outcome without retry',
        () async {
          when(
            () => client.createDownload(any()),
          ).thenThrow(DownloadError(code, 'secret-sentinel'));
          final replies = await runWith(host(), [streamMessage]);
          expect(replies.single, {
            'id': 'r1',
            'ok': false,
            'code': 'stream-outcome-unknown',
            'message': 'PDM did not confirm whether the stream was added.',
          });
          verify(() => client.createDownload(any())).called(1);
        },
      );
    }

    test(
      'a valid download.create calls createDownload and replies ok',
      () async {
        when(
          () => client.createDownload(any()),
        ).thenAnswer((_) async => info());
        final replies = await runWith(host(), [
          {
            'type': 'download.create',
            'id': 'r1',
            'url': 'http://127.0.0.1:9/f.bin',
          },
        ]);
        expect(replies, hasLength(1));
        expect(replies.single['id'], 'r1');
        expect(replies.single['ok'], isTrue);
        expect(replies.single['downloadId'], 'dl-1');
        final captured =
            verify(() => client.createDownload(captureAny())).captured.single
                as CreateDownloadRequest;
        expect(captured.url, 'http://127.0.0.1:9/f.bin');
        expect(captured.destination, '/tmp/dl/f.bin');
        expect(captured.conflictPolicy, FileConflictPolicy.rename);
      },
    );

    test('download.create with cookie and referrer forwards them', () async {
      when(() => client.createDownload(any())).thenAnswer((_) async => info());
      final replies = await runWith(host(), [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'http://127.0.0.1:9/f.bin',
          'cookie': 'session=abc',
          'referrer': 'http://127.0.0.1:9/page',
        },
      ]);
      expect(replies.single['ok'], isTrue);
      final captured =
          verify(() => client.createDownload(captureAny())).captured.single
              as CreateDownloadRequest;
      expect(captured.cookie, 'session=abc');
      expect(captured.referrer, 'http://127.0.0.1:9/page');
    });

    test(
      'a non-string cookie is rejected and never calls the client',
      () async {
        final replies = await runWith(host(), [
          {
            'type': 'download.create',
            'id': 'r1',
            'url': 'http://127.0.0.1:9/f.bin',
            'cookie': 42,
          },
        ]);
        expect(replies.single['ok'], isFalse);
        expect(replies.single['code'], 'invalid-params');
        verifyNever(() => client.createDownload(any()));
      },
    );

    test(
      'a non-string referrer is rejected and never calls the client',
      () async {
        final replies = await runWith(host(), [
          {
            'type': 'download.create',
            'id': 'r1',
            'url': 'http://127.0.0.1:9/f.bin',
            'referrer': 42,
          },
        ]);
        expect(replies.single['ok'], isFalse);
        expect(replies.single['code'], 'invalid-params');
        verifyNever(() => client.createDownload(any()));
      },
    );

    test('an unknown type is rejected and never calls the client', () async {
      final replies = await runWith(host(), [
        {'type': 'download.list', 'id': 'r1'},
      ]);
      expect(replies, hasLength(1));
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-message');
      verifyNever(() => client.createDownload(any()));
    });

    test('a non-http url is rejected', () async {
      final replies = await runWith(host(), [
        {'type': 'download.create', 'id': 'r1', 'url': 'ftp://example.com/f'},
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(() => client.createDownload(any()));
    });

    test('a file name with a separator is rejected', () async {
      final replies = await runWith(host(), [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'http://127.0.0.1:9/f.bin',
          'fileName': '../escape.bin',
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(() => client.createDownload(any()));
    });

    test(
      'retries a durable handoff once with the same id after a lost reply',
      () async {
        var calls = 0;
        when(() => client.createDownloadOnce('r1', any())).thenAnswer((
          _,
        ) async {
          calls++;
          if (calls == 1) {
            throw const DownloadError('connection-closed', 'down');
          }
          return 'dl-1';
        });
        final replies = await runWith(host(), [
          {
            'type': 'handoff.create',
            'id': 'r1',
            'url': 'http://127.0.0.1:9/f.bin',
          },
        ]);
        expect(replies.single, {'id': 'r1', 'ok': true, 'downloadId': 'dl-1'});
        verify(() => client.createDownloadOnce('r1', any())).called(2);
      },
    );

    test(
      'a failed reconnect does not turn a lost reply into rejection',
      () async {
        when(
          () => client.createDownloadOnce('r1', any()),
        ).thenThrow(const DownloadError('timeout', 'no reply'));
        var connections = 0;
        final reconnecting = NativeHost(
          clientFactory: () async {
            if (++connections == 1) return client;
            throw const DownloadError('unauthorized', 'session changed');
          },
          downloadDirectory: '/tmp/dl',
        );
        final replies = await runWith(reconnecting, [
          {
            'type': 'handoff.create',
            'id': 'r1',
            'url': 'https://example.com/f.bin',
          },
        ]);
        expect(replies.single['code'], 'handoff-unknown');
      },
    );

    test('an unkeyed create is never replayed after a lost reply', () async {
      when(
        () => client.createDownload(any()),
      ).thenThrow(const DownloadError('connection-closed', 'no engine'));
      final replies = await runWith(host(), [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'http://127.0.0.1:9/f.bin',
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'connection-closed');
      verify(() => client.createDownload(any())).called(1);
    });

    test('stdin EOF ends the loop and closes the client', () async {
      when(() => client.createDownload(any())).thenAnswer((_) async => info());
      final replies = await runWith(host(), [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'http://127.0.0.1:9/f.bin',
        },
      ]);
      expect(replies.single['ok'], isTrue);
      verify(() => client.close()).called(1);
    });

    test('a factory failure that is not a DownloadError still replies '
        'with an error', () async {
      final failing = NativeHost(
        clientFactory: () async {
          throw const FileSystemException('token file missing');
        },
        downloadDirectory: '/tmp/dl',
      );
      final replies = await runWith(failing, [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'http://127.0.0.1:9/f.bin',
        },
      ]);
      expect(replies, hasLength(1));
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'internal');
    });

    test('ytdlp.probe forwards url, cookie and referrer and replies '
        'with the probe JSON', () async {
      when(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      ).thenAnswer((_) async => probeResult());
      final replies = await runWith(host(), [
        {
          'type': 'ytdlp.probe',
          'id': 'r1',
          'url': 'https://example.com/watch?v=1',
          'cookie': 'session=abc',
          'referrer': 'https://example.com/page',
        },
      ]);
      expect(replies, hasLength(1));
      expect(replies.single['id'], 'r1');
      expect(replies.single['ok'], isTrue);
      final probe = replies.single['probe'] as Map<String, Object?>;
      expect(probe['supported'], isTrue);
      expect(probe['title'], 'Test video');
      final formats = probe['formats'] as List;
      expect(formats, hasLength(1));
      expect((formats.single as Map)['formatId'], '18');
      verify(
        () => client.probeYtDlp(
          url: 'https://example.com/watch?v=1',
          cookie: 'session=abc',
          referrer: 'https://example.com/page',
        ),
      ).called(1);
    });

    test('a ytdlp.probe error replies with the engine code', () async {
      when(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      ).thenThrow(const DownloadError('yt-dlp-unsupported', 'no extractor'));
      final replies = await runWith(host(), [
        {
          'type': 'ytdlp.probe',
          'id': 'r1',
          'url': 'https://example.com/watch?v=1',
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'yt-dlp-unsupported');
      verify(
        () => client.probeYtDlp(
          url: 'https://example.com/watch?v=1',
          cookie: null,
          referrer: null,
        ),
      ).called(1);
    });

    test('a non-string cookie on ytdlp.probe is rejected and never calls '
        'the client', () async {
      final replies = await runWith(host(), [
        {
          'type': 'ytdlp.probe',
          'id': 'r1',
          'url': 'https://example.com/watch?v=1',
          'cookie': 42,
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      );
    });

    test('a non-string referrer on ytdlp.probe is rejected and never '
        'calls the client', () async {
      final replies = await runWith(host(), [
        {
          'type': 'ytdlp.probe',
          'id': 'r1',
          'url': 'https://example.com/watch?v=1',
          'referrer': 42,
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      );
    });

    test('a missing url on ytdlp.probe is rejected', () async {
      final replies = await runWith(host(), [
        {'type': 'ytdlp.probe', 'id': 'r1'},
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      );
    });

    test('a non-http url on ytdlp.probe is rejected', () async {
      final replies = await runWith(host(), [
        {
          'type': 'ytdlp.probe',
          'id': 'r1',
          'url': 'ftp://example.com/watch?v=1',
        },
      ]);
      expect(replies.single['ok'], isFalse);
      expect(replies.single['code'], 'invalid-params');
      verifyNever(
        () => client.probeYtDlp(
          url: any(named: 'url'),
          cookie: any(named: 'cookie'),
          referrer: any(named: 'referrer'),
        ),
      );
    });

    test('download.create with ytDlpFormat forwards it', () async {
      when(() => client.createDownload(any())).thenAnswer((_) async => info());
      final replies = await runWith(host(), [
        {
          'type': 'download.create',
          'id': 'r1',
          'url': 'https://example.com/watch?v=1',
          'fileName': 'video.mp4',
          'ytDlpFormat': '137+bestaudio',
        },
      ]);
      expect(replies.single['ok'], isTrue);
      final captured =
          verify(() => client.createDownload(captureAny())).captured.single
              as CreateDownloadRequest;
      expect(captured.ytDlpFormat, '137+bestaudio');
    });

    test(
      'a non-string ytDlpFormat is rejected and never calls the client',
      () async {
        final replies = await runWith(host(), [
          {
            'type': 'download.create',
            'id': 'r1',
            'url': 'https://example.com/watch?v=1',
            'ytDlpFormat': 42,
          },
        ]);
        expect(replies.single['ok'], isFalse);
        expect(replies.single['code'], 'invalid-params');
        verifyNever(() => client.createDownload(any()));
      },
    );

    test(
      'a failing output write stops the host instead of hanging the queue',
      () async {
        when(
          () => client.createDownload(any()),
        ).thenAnswer((_) async => info());
        final input = StreamController<List<int>>();
        final output = ThrowingSink();
        final records = <LogRecord>[];
        final logSub = Logger.root.onRecord.listen(records.add);
        addTearDown(logSub.cancel);
        addTearDown(input.close);

        final run = host().run(input.stream, output);
        input.add(
          NativeMessageCodec.encode({
            'type': 'download.create',
            'id': 'r1',
            'url': 'http://127.0.0.1:9/f.bin',
          }),
        );
        input.add(
          NativeMessageCodec.encode({
            'type': 'download.create',
            'id': 'r2',
            'url': 'http://127.0.0.1:9/g.bin',
          }),
        );

        // The input is deliberately left open: with a poisoned queue the
        // host would wait for an EOF that never comes.
        await run.timeout(const Duration(seconds: 2));

        expect(output.addCount, 1, reason: 'the second reply is not attempted');
        verify(() => client.createDownload(any())).called(1);
        verify(() => client.close()).called(1);
        expect(
          records.where(
            (record) =>
                record.level >= Level.WARNING &&
                record.message.contains('write'),
          ),
          isNotEmpty,
          reason: 'the failed write is reported',
        );
      },
    );
  });
}
