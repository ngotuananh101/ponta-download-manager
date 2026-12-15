import 'dart:async';

import 'package:download_api/download_api.dart';
import 'package:download_core/download_core.dart';
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'memory_sink.dart';

final _body = List<int>.generate(32, (i) => i + 1);

class _Transport implements DownloadTransport {
  _Transport(this.serve, {this.onProbe, this.onValidate});

  final Stream<List<int>> Function(int start, int? end) serve;
  final Future<ResourceInfo> Function(Uri)? onProbe;
  final Future<RangeValidation> Function(Uri)? onValidate;
  var probes = 0;
  var validations = 0;
  final requests = <({int start, int? end, String? ifRange})>[];

  @override
  Future<ResourceInfo> probe(Uri url, {Map<String, String>? headers}) async {
    probes++;
    return onProbe != null ? onProbe!(url) : _resource(url);
  }

  static ResourceInfo _resource(Uri url) => ResourceInfo(
    finalUrl: url,
    statusCode: 200,
    contentLength: _body.length,
    supportsRange: true,
    eTag: '"v1"',
    lastModified: null,
    contentDisposition: null,
    contentType: 'application/octet-stream',
    fileName: 'file',
  );

  @override
  Future<RangeValidation> validateRange(
    Uri url, {
    required int start,
    required int end,
    Map<String, String>? headers,
  }) async {
    validations++;
    return onValidate != null
        ? onValidate!(url)
        : RangeValidation.valid(totalBytes: _body.length);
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
  }) {
    requests.add((start: start ?? 0, end: end, ifRange: ifRange));
    return serve(start ?? 0, end);
  }

  @override
  void close() {}
}

DownloadTask _task(
  _Transport transport,
  MemorySink sink, {
  int maxConnections = 8,
  int maxRetries = 3,
  Duration retryDelay = const Duration(milliseconds: 10),
}) => DownloadTask(
  transport: transport,
  sink: sink,
  url: Uri.parse('https://example.test/file'),
  id: 'adaptive',
  maxConnections: maxConnections,
  maxRetries: maxRetries,
  retryDelay: retryDelay,
);

Matcher _error(String code) =>
    isA<DownloadError>().having((error) => error.code, 'code', code);

// Dart's already-completed stream cancellation futures can schedule a
// continuation outside FakeAsync. Keep microtasks on the real event loop,
// but drive every task timer and its elapsed clock with virtual time.
Future<void> _withVirtualTime(Future<void> Function(FakeAsync) body) {
  final outer = Zone.current;
  return fakeAsync(
    (time) => runZoned(
      () => body(time),
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, callback) =>
            outer.scheduleMicrotask(() => zone.runGuarded(callback)),
      ),
    ),
  );
}

Future<void> _settle() =>
    Zone.root.run(() => Future<void>.delayed(Duration.zero));

List<String> _taskLogs({void Function(String)? onMessage}) {
  final previous = Logger.root.level;
  Logger.root.level = Level.FINE;
  final messages = <String>[];
  final sub = Logger.root.onRecord.listen((record) {
    if (record.loggerName != 'DownloadTask') return;
    messages.add(record.message);
    onMessage?.call(record.message);
  });
  addTearDown(() async {
    await sub.cancel();
    Logger.root.level = previous;
  });
  return messages;
}

void main() {
  test(
    'downloads using only the API transport port and an in-memory sink',
    () async {
      final sink = MemorySink();
      final transport = _Transport(
        (start, end) =>
            Stream.value(_body.sublist(start, end == null ? null : end + 1)),
      );
      final result = await _task(transport, sink, maxConnections: 1).run();
      expect(result.status, DownloadStatus.completed);
      expect(sink.bytes, _body);
    },
  );

  group('bounded retry delay', () {
    for (final (status, budget, hint) in [
      (429, 3, const Duration(days: 1)),
      (503, 0, const Duration(days: 1)),
      (503, 3, const Duration(seconds: 60, milliseconds: 1)),
    ]) {
      test(
        'stops instead of waiting for HTTP $status hint $hint',
        () => _withVirtualTime((time) async {
          final transport = _Transport((_, _) async* {
            throw DownloadError('http-$status', 'Wait', retryAfter: hint);
          });
          final task = _task(
            transport,
            MemorySink(),
            maxConnections: 1,
            maxRetries: budget,
          );
          Object? failure;
          task.run().then<void>(
            (_) {},
            onError: (Object error) => failure = error,
          );
          await _settle();
          final seconds = hint.inSeconds == 60 ? 61 : 86400;
          expect(
            failure,
            isA<DownloadError>()
                .having((e) => e.code, 'code', 'retry-after-too-long')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains('$status'),
                    contains('$seconds'),
                    contains('Automatic retry stopped'),
                  ),
                ),
          );
          expect(transport.requests, hasLength(1));
          expect(time.pendingTimers, isEmpty);
        }),
      );
    }

    test(
      'accepts exactly 60 seconds',
      () => _withVirtualTime((time) async {
        var attempts = 0;
        final transport = _Transport((start, end) async* {
          if (++attempts == 1) {
            throw const DownloadError(
              'http-503',
              'Wait',
              retryAfter: Duration(seconds: 60),
            );
          }
          yield _body.sublist(start, end! + 1);
        });
        final sink = MemorySink();
        final run = _task(transport, sink, maxConnections: 1).run();
        await _settle();
        time.elapse(const Duration(seconds: 59, milliseconds: 999));
        await _settle();
        expect(attempts, 1);
        time.elapse(const Duration(milliseconds: 1));
        await _settle();
        expect(attempts, 2);
        expect((await run).status, DownloadStatus.completed);
        expect(sink.bytes, _body);
        expect(time.pendingTimers, isEmpty);
      }),
    );

    test(
      'caps exponential backoff even at large retry indices',
      () => _withVirtualTime((time) async {
        final starts = <Duration>[];
        final transport = _Transport((_, _) async* {
          starts.add(time.elapsed);
          throw DownloadError(
            'http-503',
            'Wait',
            retryAfter: starts.length == 1 ? const Duration(seconds: 10) : null,
          );
        });
        Object? failure;
        _task(
          transport,
          MemorySink(),
          maxConnections: 1,
          maxRetries: 70,
          retryDelay: const Duration(seconds: 40),
        ).run().then<void>((_) {}, onError: (Object error) => failure = error);
        await _settle();
        expect(starts, [Duration.zero]);
        time.elapse(const Duration(seconds: 40));
        await _settle();
        expect(starts, [Duration.zero, const Duration(seconds: 40)]);
        for (var i = 2; i < 71; i++) {
          time.elapse(const Duration(seconds: 60));
          await _settle();
          expect(starts, hasLength(i + 1));
          expect(starts[i] - starts[i - 1], const Duration(seconds: 60));
        }
        expect(failure, _error('http-503'));
        expect(time.pendingTimers, isEmpty);
      }),
    );

    test(
      'shorter sibling hint does not shorten cooldown before fallback',
      () => _withVirtualTime((time) async {
        final streams = List.generate(3, (_) => StreamController<List<int>>());
        var opened = 0;
        final sink = MemorySink();
        final transport = _Transport(
          (_, end) =>
              end == null ? Stream.value(_body) : streams[opened++].stream,
        );
        final run = _task(transport, sink, maxConnections: 3).run();
        await _settle();
        expect(opened, 3);
        streams[0].addError(
          const DownloadError(
            'http-429',
            'Wait',
            retryAfter: Duration(seconds: 30),
          ),
        );
        await _settle();
        streams[1].addError(
          const DownloadError(
            'http-503',
            'Wait',
            retryAfter: Duration(seconds: 5),
          ),
        );
        await _settle();
        streams[2].addError(
          const DownloadError('range-ignored', 'Ignored Range'),
        );
        await _settle();
        time.elapse(const Duration(seconds: 29, milliseconds: 999));
        await _settle();
        expect(transport.requests.where((r) => r.end == null), isEmpty);
        time.elapse(const Duration(milliseconds: 1));
        await _settle();
        expect(transport.requests.where((r) => r.end == null), hasLength(1));
        expect((await run).status, DownloadStatus.completed);
        expect(sink.bytes, _body);
        for (final stream in streams) {
          await stream.close();
        }
        expect(time.pendingTimers, isEmpty);
      }),
    );
  });

  group('startup retry', () {
    test(
      'retries only the failed startup stage',
      () => _withVirtualTime((time) async {
        final calls = <(String, int)>[];
        var probes = 0;
        var validations = 0;
        final sink = MemorySink();
        final transport = _Transport(
          (start, end) {
            calls.add(('body', time.elapsed.inSeconds));
            return Stream.value(_body.sublist(start, end! + 1));
          },
          onProbe: (url) async {
            calls.add(('probe', time.elapsed.inSeconds));
            if (++probes == 1) throw const DownloadError('http-429', 'Wait');
            return _Transport._resource(url);
          },
          onValidate: (_) async {
            calls.add(('validate', time.elapsed.inSeconds));
            if (++validations == 1) {
              throw const DownloadError(
                'http-503',
                'Wait',
                retryAfter: Duration(seconds: 2),
              );
            }
            return RangeValidation.valid(totalBytes: _body.length);
          },
        );
        final run = _task(
          transport,
          sink,
          maxConnections: 1,
          maxRetries: 1,
          retryDelay: const Duration(seconds: 1),
        ).run();
        Object? failure;
        unawaited(
          run.then<void>((_) {}, onError: (Object error) => failure = error),
        );
        await _settle();
        expect(failure, isNull);
        expect(calls, [('probe', 0)]);
        time.elapse(const Duration(seconds: 1));
        await _settle();
        expect(calls, [('probe', 0), ('probe', 1), ('validate', 1)]);
        time.elapse(const Duration(seconds: 1));
        await _settle();
        expect(calls, hasLength(3));
        time.elapse(const Duration(seconds: 1));
        await _settle();
        expect(calls, [
          ('probe', 0),
          ('probe', 1),
          ('validate', 1),
          ('validate', 3),
          ('body', 3),
        ]);
        expect((await run).status, DownloadStatus.completed);
        expect(transport.requests.single.ifRange, '"v1"');
        expect(sink.bytes, _body);
      }),
    );

    for (final (code, budget) in [
      ('http-401', 3),
      ('http-403', 3),
      ('http-503', 0),
    ]) {
      test('does not retry $code with budget $budget', () async {
        final transport = _Transport(
          (_, _) => Stream.value(_body),
          onProbe: (_) async => throw DownloadError(code, 'Rejected'),
        );
        await expectLater(
          _task(transport, MemorySink(), maxRetries: budget).run(),
          throwsA(_error(code)),
        );
        expect(transport.probes, 1);
        expect(transport.validations, 0);
        expect(transport.requests, isEmpty);
      });
    }

    for (final validate in [false, true]) {
      test(
        'rejects a day-long hint during ${validate ? 'validation' : 'probe'}',
        () async {
          const hint = DownloadError(
            'http-503',
            'Wait',
            retryAfter: Duration(days: 1),
          );
          final transport = _Transport(
            (_, _) => Stream.value(_body),
            onProbe: validate ? null : (_) async => throw hint,
            onValidate: validate ? (_) async => throw hint : null,
          );
          await expectLater(
            _task(transport, MemorySink()).run(),
            throwsA(_error('retry-after-too-long')),
          );
          expect(transport.probes, 1);
          expect(transport.validations, validate ? 1 : 0);
          expect(transport.requests, isEmpty);
        },
      );
    }

    for (final action in ['resume early', 'resume late', 'cancel']) {
      test(
        'startup cooldown: $action',
        () => _withVirtualTime((time) async {
          var probes = 0;
          final transport = _Transport(
            (start, end) => Stream.value(_body.sublist(start, end! + 1)),
            onProbe: (url) async {
              if (++probes == 1) {
                throw const DownloadError(
                  'http-429',
                  'Wait',
                  retryAfter: Duration(seconds: 30),
                );
              }
              return _Transport._resource(url);
            },
          );
          final task = _task(transport, MemorySink(), maxConnections: 1);
          final run = task.run();
          Object? failure;
          unawaited(
            run.then<void>((_) {}, onError: (Object error) => failure = error),
          );
          await _settle();
          expect(failure, isNull);
          expect(time.pendingTimers, hasLength(1));
          if (action == 'cancel') {
            task.cancel();
            expect((await run).status, DownloadStatus.cancelled);
            expect(probes, 1);
            expect(transport.requests, isEmpty);
          } else {
            task.pause();
            await _settle();
            time.elapse(Duration(seconds: action == 'resume early' ? 10 : 31));
            await _settle();
            expect(probes, 1);
            task.resume();
            await _settle();
            if (action == 'resume early') {
              time.elapse(const Duration(seconds: 19));
              await _settle();
              expect(probes, 1);
              time.elapse(const Duration(seconds: 1));
            }
            expect((await run).status, DownloadStatus.completed);
            expect(probes, 2);
          }
          expect(time.pendingTimers, isEmpty);
        }),
      );
    }

    for (final fails in [true, false]) {
      test(
        'cancel wins over a late probe ${fails ? 'failure' : 'success'}',
        () async {
          final started = Completer<Uri>();
          final response = Completer<ResourceInfo>();
          final transport = _Transport(
            (_, _) => Stream.value(_body),
            onProbe: (url) {
              started.complete(url);
              return response.future;
            },
          );
          final task = _task(transport, MemorySink());
          final events = <DownloadEvent>[];
          task.events.listen(events.add);
          final run = task.run();
          final url = await started.future;
          task.cancel();
          if (fails) {
            response.completeError(const DownloadError('http-503', 'Wait'));
          } else {
            response.complete(_Transport._resource(url));
          }
          expect((await run).status, DownloadStatus.cancelled);
          expect(events.whereType<DownloadFailed>(), isEmpty);
          expect(transport.validations, 0);
          expect(transport.requests, isEmpty);
        },
      );
    }

    test(
      'invalid range validation selects a full GET without retrying validation',
      () async {
        final sink = MemorySink();
        final transport = _Transport(
          (_, _) => Stream.value(_body),
          onValidate: (_) async =>
              const RangeValidation.invalid('Ignored Range'),
        );
        expect(
          (await _task(transport, sink).run()).status,
          DownloadStatus.completed,
        );
        expect(transport.probes, 1);
        expect(transport.validations, 1);
        expect(transport.requests.single, (start: 0, end: null, ifRange: null));
        expect(sink.bytes, _body);
      },
    );
  });

  test(
    'task diagnostics identify the run, transfer mode, and terminal result',
    () async {
      final previous = Logger.root.level;
      Logger.root.level = Level.FINE;
      final records = <LogRecord>[];
      final listener = Logger.root.onRecord.listen(records.add);
      addTearDown(() async {
        await listener.cancel();
        Logger.root.level = previous;
      });
      final sink = MemorySink();
      await _task(
        _Transport(
          (start, end) => Stream.value(_body.sublist(start, end! + 1)),
        ),
        sink,
      ).run();
      final messages = records.map((record) => record.message).join('\n');
      expect(messages, contains('Download adaptive'));
      expect(messages, contains('segmented=true'));
      expect(messages, contains('completed'));
      expect(messages, contains('32/32 bytes'));
    },
  );

  for (final (code, capacity, connections, budget, maxRequests) in [
    ('http-429', 2, 8, 3, 26),
    ('http-503', 2, 8, 3, 26),
    ('network', 2, 8, 3, 26),
    ('network', 1, 32, 1, 218),
  ]) {
    test(
      'adapts to $capacity connections after $code without restarting held ranges',
      () => _withVirtualTime((time) async {
        final release = Completer<void>();
        _taskLogs(
          onMessage: (message) {
            if (message == 'Reducing download request limit to $capacity' &&
                !release.isCompleted) {
              release.complete();
            }
          },
        );
        var active = 0;
        final heldEnds = <int>{};
        final transport = _Transport((start, end) async* {
          if (active >= capacity) {
            throw DownloadError(code, 'Fixture allows $capacity active ranges');
          }
          active++;
          try {
            if (heldEnds.length < capacity) {
              heldEnds.add(end!);
              if (capacity == 2) {
                yield [_body[start]];
                start++;
              }
              await release.future;
            }
            yield _body.sublist(start, end! + 1);
          } finally {
            active--;
          }
        });
        final sink = MemorySink();
        final task = _task(
          transport,
          sink,
          maxConnections: connections,
          maxRetries: budget,
        );
        DownloadInfo? info;
        Object? failure;
        final settled = task.run().then<void>(
          (result) => info = result,
          onError: (Object error) => failure = error,
        );
        try {
          // Drive backoff timers only. The reduction, not elapsed time,
          // releases the fixture; this loop is just a finite test guard.
          for (var i = 0; i < 100 && info == null && failure == null; i++) {
            await _settle();
            time.elapse(const Duration(milliseconds: 10));
          }
          expect(failure, isNull);
          expect(
            release.isCompleted,
            isTrue,
            reason: 'never reduced to $capacity connections',
          );
          expect(info?.status, DownloadStatus.completed);
          expect(sink.bytes, _body);
          expect(active, 0);
          expect(heldEnds, hasLength(capacity));
          expect(
            transport.requests.length,
            inInclusiveRange(connections + 1, maxRequests),
          );
          for (final end in heldEnds) {
            expect(transport.requests.where((r) => r.end == end), hasLength(1));
          }
          expect(
            transport.requests.every(
              (r) => r.end != null && r.ifRange == '"v1"',
            ),
            isTrue,
          );
        } finally {
          if (!release.isCompleted) release.complete();
          task.cancel();
          await settled;
        }
      }),
    );
  }

  test(
    'range fallback clears measured speed before the full GET',
    () => _withVirtualTime((time) async {
      final range = StreamController<List<int>>();
      final rejected = StreamController<List<int>>();
      final full = StreamController<List<int>>();
      final sink = MemorySink();
      final transport = _Transport(
        (start, end) => end == null
            ? full.stream
            : (start == 0 ? range.stream : rejected.stream),
      );
      final task = _task(transport, sink, maxConnections: 2);
      final progress = <DownloadProgress>[];
      task.events.listen((event) {
        if (event is DownloadProgress) progress.add(event);
      });
      final run = task.run();
      try {
        await _settle();
        range.add(_body.sublist(0, 4));
        await _settle();
        time.elapse(const Duration(milliseconds: 500));
        range.add(_body.sublist(4, 8));
        await _settle();
        expect(progress.last.downloadedBytes, 8);
        expect(progress.last.bytesPerSecond, greaterThan(0));
        rejected.addError(
          const DownloadError('range-ignored', 'Ignored Range'),
        );
        await _settle();
        expect(transport.requests.last, (start: 0, end: null, ifRange: null));
        expect(progress.last.downloadedBytes, 0);
        expect(progress.last.bytesPerSecond, 0);
        time.elapse(const Duration(milliseconds: 500));
        full.add([_body.first]);
        await _settle();
        expect(progress.last.downloadedBytes, 1);
        expect(progress.last.bytesPerSecond, greaterThanOrEqualTo(0));
        full.add(_body.sublist(1));
        await full.close();
        expect((await run).status, DownloadStatus.completed);
        expect(sink.bytes, _body);
        expect(progress.every((event) => event.bytesPerSecond >= 0), isTrue);
      } finally {
        task.cancel();
        await run;
        await range.close();
        await rejected.close();
        if (full.hasListener && !full.isClosed) await full.close();
      }
    }),
  );

  test('range fallback waits for sibling stream cancellation', () async {
    final listening = Completer<void>();
    final cancelling = Completer<void>();
    final releaseCancellation = Completer<void>();
    final sibling = StreamController<List<int>>(
      onListen: listening.complete,
      onCancel: () {
        cancelling.complete();
        return releaseCancellation.future;
      },
    );
    final rejected = StreamController<List<int>>();
    final sink = MemorySink();
    final transport = _Transport((start, end) {
      if (end == null) {
        expect(releaseCancellation.isCompleted, isTrue);
        return Stream.value(_body);
      }
      return start == 0 ? rejected.stream : sibling.stream;
    });
    final task = _task(transport, sink, maxConnections: 2);
    final run = task.run();
    try {
      await listening.future.timeout(const Duration(seconds: 2));
      rejected.addError(const DownloadError('range-ignored', 'Ignored Range'));
      unawaited(rejected.close());
      await cancelling.future.timeout(const Duration(seconds: 2));
      expect(transport.requests.any((r) => r.end == null), isFalse);
      releaseCancellation.complete();
      expect(
        (await run.timeout(const Duration(seconds: 2))).status,
        DownloadStatus.completed,
      );
      expect(sink.bytes, _body);
    } finally {
      if (!releaseCancellation.isCompleted) {
        releaseCancellation.complete();
      }
      task.cancel();
      await run;
      await sibling.close();
    }
  });

  test('retries a clean short range from the first missing byte', () async {
    final transport = _Transport((start, end) async* {
      if (start == 0) {
        yield _body.sublist(0, 3);
      } else {
        yield _body.sublist(start, end! + 1);
      }
    });
    final sink = MemorySink();
    final info = await _task(transport, sink, maxConnections: 2).run();
    expect(info.status, DownloadStatus.completed);
    expect(sink.bytes, _body);
    expect(transport.requests.where((r) => r.end == 15).map((r) => r.start), [
      0,
      3,
    ]);
  });

  group('segment retry budget', () {
    test('retains valid bytes without refreshing the retry budget', () async {
      final transport = _Transport((start, _) => Stream.value([_body[start]]));
      final sink = MemorySink();
      await expectLater(
        _task(transport, sink, maxConnections: 1, maxRetries: 1).run(),
        throwsA(_error('truncated')),
      );
      expect(transport.requests.map((r) => r.start), [0, 1]);
      expect(transport.requests.map((r) => r.ifRange), ['"v1"', '"v1"']);
      expect(sink.bytes, [1, 2]);
    });

    test('zero retry budget disallows adaptive retries', () async {
      final cancelled = Completer<void>();
      final sibling = StreamController<List<int>>(onCancel: cancelled.complete);
      final rejected = StreamController<List<int>>();
      final transport = _Transport(
        (start, _) => start == 0 ? rejected.stream : sibling.stream,
      );
      final records = _taskLogs();
      final task = _task(
        transport,
        MemorySink(),
        maxConnections: 2,
        maxRetries: 0,
      );
      final checked = expectLater(task.run(), throwsA(_error('http-429')));
      await _settle();
      expect(transport.requests, hasLength(2));
      rejected.addError(const DownloadError('http-429', 'Wait'));
      await checked;
      expect(cancelled.isCompleted, isTrue);
      expect(transport.requests, hasLength(2));
      expect(
        records.where((m) => m.contains('Reducing download request limit')),
        isEmpty,
      );
      await sibling.close();
      await rejected.close();
    });

    test('logs reduced-limit and charged retries separately', () async {
      final records = _taskLogs();
      var tries = 0;
      final transport = _Transport((start, end) async* {
        if (start == 0 && ++tries <= 3) {
          throw const DownloadError('http-429', 'Wait');
        }
        yield _body.sublist(start, end! + 1);
      });
      await expectLater(
        _task(transport, MemorySink(), maxConnections: 2, maxRetries: 1).run(),
        throwsA(_error('http-429')),
      );
      expect(tries, 3);
      final adaptive = records.singleWhere(
        (m) => m.contains('retrying at lower request limit'),
      );
      expect(adaptive, isNot(contains('retry budget used')));
      expect(
        records.singleWhere((m) => m.contains('retry budget used')),
        contains('1/1'),
      );
    });
  });

  test('an empty range cannot repeatedly reset its retry budget', () async {
    final transport = _Transport((_, _) => Stream.value(<int>[]));
    final sink = MemorySink();
    await expectLater(
      _task(
        transport,
        sink,
        maxConnections: 1,
        maxRetries: 1,
      ).run().timeout(const Duration(seconds: 2)),
      throwsA(_error('truncated')),
    );
    expect(transport.requests.length, 2);
  });

  test('cancel interrupts a long retry delay', () async {
    final rejected = Completer<void>();
    final transport = _Transport((_, _) async* {
      rejected.complete();
      throw const DownloadError('http-429', 'Rate limited');
    });
    final task = _task(
      transport,
      MemorySink(),
      maxConnections: 1,
      retryDelay: const Duration(seconds: 3),
    );
    final run = task.run();
    await rejected.future;
    await Future<void>.delayed(Duration.zero);
    task.cancel();
    final info = await run.timeout(const Duration(milliseconds: 500));
    expect(info.status, DownloadStatus.cancelled);
    expect(transport.requests.length, 1);
  });

  test(
    'Retry-After holds all new requests but lets active streams finish',
    () async {
      final clock = Stopwatch()..start();
      var limitedAt = Duration.zero;
      var limited = false;
      final starts = <Duration>[];
      final transport = _Transport((start, end) async* {
        starts.add(clock.elapsed);
        if (start == 0 && !limited) {
          limited = true;
          limitedAt = clock.elapsed;
          throw const DownloadError(
            'http-429',
            'Slow down',
            retryAfter: Duration(milliseconds: 100),
          );
        }
        yield _body.sublist(start, end! + 1);
      });
      final sink = MemorySink();
      await _task(transport, sink, maxConnections: 2).run();
      expect(sink.bytes, _body);
      expect(starts.length, 3);
      expect(
        starts.last - limitedAt,
        greaterThanOrEqualTo(const Duration(milliseconds: 100)),
      );
    },
  );

  test('range fallback preserves an existing Retry-After cooldown', () async {
    const delay = Duration(milliseconds: 150);
    final clock = Stopwatch()..start();
    final limited = StreamController<List<int>>();
    final ignored = StreamController<List<int>>();
    final bothOpened = Completer<void>();
    var opened = 0;
    var fallbackAt = Duration.zero;
    final transport = _Transport((start, end) {
      if (end == null) {
        fallbackAt = clock.elapsed;
        return Stream.value(_body);
      }
      if (++opened == 2) {
        bothOpened.complete();
      }
      return start == 0 ? limited.stream : ignored.stream;
    });
    final sink = MemorySink();
    final task = _task(transport, sink, maxConnections: 2);
    final run = task.run();
    await bothOpened.future;
    final limitedAt = clock.elapsed;
    limited.addError(
      const DownloadError('http-429', 'Slow down', retryAfter: delay),
    );
    unawaited(limited.close());
    // Let the first response establish the cooldown before reporting the
    // ignored range on the other connection.
    await Future<void>.delayed(Duration.zero);
    ignored.addError(const DownloadError('range-ignored', 'Ignored Range'));
    unawaited(ignored.close());
    expect(
      (await run.timeout(const Duration(seconds: 2))).status,
      DownloadStatus.completed,
    );
    expect(sink.bytes, _body);
    expect(fallbackAt - limitedAt, greaterThanOrEqualTo(delay));
  });

  test('pause and resume do not bypass the server cooldown', () async {
    var tries = 0;
    final rejected = Completer<void>();
    final clock = Stopwatch()..start();
    var limitedAt = Duration.zero;
    var retriedAt = Duration.zero;
    final transport = _Transport((start, end) async* {
      if (tries++ == 0) {
        limitedAt = clock.elapsed;
        rejected.complete();
        throw const DownloadError(
          'http-503',
          'Unavailable',
          retryAfter: Duration(milliseconds: 160),
        );
      }
      retriedAt = clock.elapsed;
      yield _body.sublist(start, end! + 1);
    });
    final task = _task(transport, MemorySink(), maxConnections: 1);
    final run = task.run();
    await rejected.future;
    await Future<void>.delayed(Duration.zero);
    task.pause();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(tries, 1);
    task.resume();
    await run;
    expect(
      retriedAt - limitedAt,
      greaterThanOrEqualTo(const Duration(milliseconds: 160)),
    );
  });

  test(
    'cancel interrupts server cooldown without leaving an active timer',
    () => _withVirtualTime((time) async {
      final transport = _Transport((_, _) async* {
        throw const DownloadError(
          'http-429',
          'Wait',
          retryAfter: Duration(seconds: 30),
        );
      });
      final task = _task(transport, MemorySink(), maxConnections: 1);
      final run = task.run();
      await _settle();
      expect(time.pendingTimers, hasLength(1));
      task.cancel();
      expect((await run).status, DownloadStatus.cancelled);
      expect(transport.requests, hasLength(1));
      expect(time.pendingTimers, isEmpty);
    }),
  );

  test('an authorization error is not retried at lower concurrency', () async {
    final transport = _Transport(
      (_, _) => Stream.error(const DownloadError('http-403', 'Forbidden')),
    );
    await expectLater(
      _task(transport, MemorySink(), maxConnections: 1).run(),
      throwsA(_error('http-403')),
    );
    expect(transport.requests.length, 1);
  });
}
