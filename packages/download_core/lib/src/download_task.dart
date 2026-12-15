import 'dart:async';

import 'package:clock/clock.dart';
import 'package:download_api/download_api.dart';
import 'package:download_core/src/chunk_sink.dart';
import 'package:download_core/src/segment.dart';
import 'package:download_core/src/segment_planner.dart';
import 'package:download_core/src/segment_progress.dart';
import 'package:download_limiter/download_limiter.dart';
import 'package:logging/logging.dart';

final _log = Logger('DownloadTask');

/// Thrown when a server answers a range request with more bytes than the
/// requested range: the server ignored Range (§5.3).
class _RangeIgnored implements Exception {
  const _RangeIgnored();
}

/// Mutable download progress of one segment.
class _SegmentState {
  _SegmentState(this.segment);

  final Segment segment;
  var downloaded = 0;

  bool get isComplete =>
      segment.length != null && downloaded >= segment.length!;
}

/// Runs one download: probe, validate, plan, fetch segments, report
/// progress (docs/architecture.md §5.1, §6, §7).
class DownloadTask {
  DownloadTask({
    required this.transport,
    required this.sink,
    required this.url,
    required this.id,
    this.maxConnections = 4,
    this.maxRetries = 3,
    this.retryDelay = const Duration(seconds: 1),
    this.readTimeout = const Duration(seconds: 30),
    this.resumeFrom = const [],
    this.resumeETag,
    this.resumeFinalUrl,
    this.limiter,
    this.priority = 0,
    this.cookie,
    this.referrer,
  }) : _headers = _buildHeaders(cookie, referrer);

  /// Builds the request headers once from the browser-supplied values.
  /// The HTTP header is spelled `referer`; the Dart field stays
  /// `referrer`.
  static Map<String, String>? _buildHeaders(String? cookie, String? referrer) {
    if (cookie == null && referrer == null) {
      return null;
    }
    return {'cookie': ?cookie, 'referer': ?referrer};
  }

  final DownloadTransport transport;
  final ChunkSink sink;
  final Uri url;
  final String id;
  final int maxConnections;
  final int maxRetries;
  final Duration retryDelay;

  /// Maximum time spent awaiting the next network chunk, not time
  /// spent applying the rate limit or writing to disk.
  final Duration readTimeout;
  final List<SegmentProgress> resumeFrom;

  /// Strong validator and resource identity associated with saved bytes.
  final String? resumeETag;
  final Uri? resumeFinalUrl;
  final BandwidthLimiter? limiter;
  final int priority;

  /// Browser session cookie for this download, when the extension
  /// supplied one. In-memory only: never persisted, never logged.
  final String? cookie;

  /// Page the download came from, when the extension supplied one.
  /// In-memory only: never persisted, never logged.
  final String? referrer;

  final Map<String, String>? _headers;

  DownloadStatus get status => _status;
  int get downloadedBytes => _downloaded;

  /// Total bytes when known, -1 when unknown.
  int get totalBytes => _total;

  /// Strong probe ETag used to request the current ranged bytes.
  String? get eTag => _eTag;

  /// URL after following redirects, when the probe ran.
  Uri? get finalUrl => _finalUrl;

  /// Live per-segment progress. Empty before the segments are planned.
  List<SegmentProgress> get segments => _segmentStates
      .map(
        (s) => SegmentProgress(
          segmentId: s.segment.id,
          start: s.segment.start,
          end: s.segment.end,
          downloaded: s.downloaded,
        ),
      )
      .toList();

  Stream<DownloadEvent> get events => _events.stream;

  DownloadStatus _status = DownloadStatus.queued;
  int _downloaded = 0;
  int _total = -1;
  String? _fileName;
  String? _eTag;
  Uri? _finalUrl;
  final _segmentStates = <_SegmentState>[];
  final _events = StreamController<DownloadEvent>.broadcast();
  // Speed sampling window: the rate is recomputed from the bytes
  // downloaded in the last window, so a single fast chunk does not
  // spike the reading and the value tracks the current rate.
  static const _speedWindow = Duration(milliseconds: 500);
  static const _maxRetryDelay = Duration(seconds: 60);
  // RFC 9110 opaque-tag: exclude whitespace, control bytes, and quotes
  // inside the tag. In particular, a joined list is not a strong tag.
  static final _strongETag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$');
  Duration? _speedWindowStart;
  int _speedWindowBytes = 0;
  int _bytesPerSecond = 0;
  bool _paused = false;
  bool _cancelled = false;
  bool _aborted = false;
  Completer<void>? _resumeGate;
  // Completed by pause(), cancel() and _abort() so a segment
  // waiting on the token bucket wakes up instead of sitting in
  // the queue until tokens arrive. Reset by resume().
  Completer<void>? _cancelGate;
  final _bandwidthWaits = <TokenReservation>{};
  final _iterators = <StreamIterator<List<int>>, Future<void>?>{};
  // Segment boundaries are fixed for checkpoints. Only request admission
  // changes, and successful streams are allowed to finish at the old limit.
  var _connectionLimit = 1;
  var _activeRequests = 0;
  Completer<void>? _requestChanged;
  // Keep system clock adjustments out of retry deadlines. A scoped clock
  // lets tests drive elapsed time and timers together.
  final _requestClock =
      (identical(clock, const Clock()) ? Stopwatch() : clock.stopwatch())
        ..start();
  var _cooldownUntil = Duration.zero;
  var _sinkClosed = false;

  /// Starts the download. Subscribe to [events] before calling this.
  /// Returns the final [DownloadInfo] for completed and cancelled runs;
  /// throws [DownloadError] when the download fails.
  Future<DownloadInfo> run() async {
    _setStatus(DownloadStatus.queued);
    try {
      _log.fine(
        'Download $id starting: $url maxConnections=$maxConnections '
        'cookiePresent=${cookie != null} referrerPresent=${referrer != null}',
      );
      final info = await _runStartupStage(
        'probe',
        () => transport.probe(url, headers: _headers),
      );
      if (info == null || _cancelled) {
        return _finish(DownloadStatus.cancelled);
      }
      _total = info.contentLength ?? -1;
      _fileName = info.fileName;
      var tag = info.eTag;
      _eTag = tag != null && _strongETag.hasMatch(tag) ? tag : null;
      _finalUrl = info.finalUrl;
      var segmented = false;
      // Fresh ranges can share a run without a validator. Only a strong
      // ETag permits reusing saved bytes or sending If-Range.
      final segmentBlockers = [
        if (_eTag == null && maxConnections == 1) 'single-connection',
        if (!info.supportsRange) 'range-not-advertised',
        if (_total <= 0) 'no-positive-content-length',
      ];
      if (segmentBlockers.isEmpty) {
        final validation = await _runStartupStage(
          'range validation',
          () =>
              transport.validateRange(url, start: 0, end: 0, headers: _headers),
        );
        if (validation == null || _cancelled) {
          return _finish(DownloadStatus.cancelled);
        }
        final rangeTag = validation.eTag;
        if (!validation.valid) {
          segmentBlockers.add('range-validation-failed');
        } else if (validation.finalUrl != null &&
            !sameResourceLocation(validation.finalUrl!, _finalUrl!)) {
          segmentBlockers.add('range-url-changed');
        } else if (rangeTag != null && _eTag != null && rangeTag != _eTag) {
          segmentBlockers.add('range-etag-changed');
        } else {
          segmented = true;
          if (rangeTag != null && _strongETag.hasMatch(rangeTag)) {
            tag = _eTag = rangeTag;
          }
        }
        if (segmented &&
            validation.totalBytes != null &&
            validation.totalBytes != _total) {
          // HEAD and Content-Range disagree: trust the range response,
          // which describes the representation that will actually be
          // downloaded, before planning segments over the total.
          _log.info(
            'HEAD said $_total bytes but Content-Range says '
            '${validation.totalBytes}; using the range total',
          );
          _total = validation.totalBytes!;
        }
      }
      final validator = switch (tag) {
        null => 'missing',
        _ when _eTag != null => 'strong',
        _ when tag.startsWith('W/') => 'weak',
        _ => 'invalid',
      };
      _log.fine(
        'Download $id probed: finalUrl=$_finalUrl contentType=${info.contentType} '
        'total=$_total segmented=$segmented validator=$validator '
        'segmentBlockers=${segmentBlockers.isEmpty ? 'none' : segmentBlockers.join(',')}',
      );
      // A pause that landed during the probe takes effect here: wait
      // for resume instead of starting the download while paused.
      await _waitIfPaused();
      if (_cancelled) {
        return _finish(DownloadStatus.cancelled);
      }
      if (!segmented) {
        // A full GET need not be the representation returned by HEAD.
        _eTag = null;
      }
      _setStatus(DownloadStatus.downloading);
      try {
        if (segmented) {
          final segments = planSegments(
            totalBytes: _total,
            maxConnections: maxConnections,
          );
          _segmentStates.clear();
          _segmentStates.addAll(segments.map(_stateFor));
          _downloaded = _segmentStates.fold(0, (sum, s) => sum + s.downloaded);
          _connectionLimit = _segmentStates.length;
          await Future.wait(_segmentStates.map(_runSegment));
        } else {
          const single = Segment(id: 0, start: 0, end: null);
          _segmentStates.clear();
          _segmentStates.add(_stateFor(single));
          _downloaded = _segmentStates.first.downloaded;
          await _runSegment(_segmentStates.first);
        }
      } on _RangeIgnored {
        await _fallbackToSingleStream();
      }
      if (_cancelled) {
        return _finish(DownloadStatus.cancelled);
      }
      if (_total >= 0 && _downloaded != _total) {
        throw DownloadError(
          'size-mismatch',
          'Downloaded $_downloaded bytes, expected $_total',
        );
      }
      return _finish(DownloadStatus.completed);
    } on DownloadError catch (e) {
      _fail(e);
      rethrow;
    } catch (e) {
      final wrapped = DownloadError('internal', e.toString());
      _fail(wrapped);
      throw wrapped;
    } finally {
      DownloadError? closeFailure;
      try {
        await _closeSink();
      } catch (e) {
        // The download already reported completed, but its sink never
        // closed: the file is not final. Report the failure instead of
        // leaving a completed status on a .partial file. The scheduler
        // holds the completed event back, so the failed event is the
        // one the UI sees.
        if (_status == DownloadStatus.completed) {
          closeFailure = DownloadError(
            'close-failed',
            'Could not close the file: $e',
          );
          _fail(closeFailure);
        }
        // Otherwise the download already failed or was cancelled; the
        // close failure adds nothing and the original outcome stands.
      }
      // Always close the event stream before run() returns or throws,
      // so every event added above has been delivered by then.
      await _events.close();
      _log.info(
        'Download $id ended: ${_status.name} $_downloaded/$_total bytes',
      );
      if (closeFailure != null) {
        throw closeFailure;
      }
    }
  }

  void pause() {
    // Also accepts queued: the task may still be probing, and a pause
    // then must stick — run() waits on the resume gate after the probe
    // instead of switching to downloading.
    if (_status == DownloadStatus.completed ||
        _status == DownloadStatus.failed ||
        _status == DownloadStatus.cancelled) {
      return;
    }
    _paused = true;
    _setStatus(DownloadStatus.paused);
    _completeCancelGate();
    _cancelIterators();
    _notifyRequestChanged();
  }

  void resume() {
    if (!_paused) {
      return;
    }
    _paused = false;
    _setStatus(DownloadStatus.downloading);
    _cancelGate = null;
    final gate = _resumeGate;
    _resumeGate = null;
    gate?.complete();
    _notifyRequestChanged();
  }

  void cancel() {
    if (_status == DownloadStatus.completed ||
        _status == DownloadStatus.failed ||
        _status == DownloadStatus.cancelled) {
      return;
    }
    _cancelled = true;
    _paused = false;
    _completeCancelGate();
    final gate = _resumeGate;
    _resumeGate = null;
    gate?.complete();
    _cancelIterators();
    _notifyRequestChanged();
  }

  DownloadInfo _finish(DownloadStatus status) {
    _setStatus(status);
    final info = DownloadInfo(
      id: id,
      url: url.toString(),
      fileName: _fileName ?? 'download',
      status: status,
      downloadedBytes: _downloaded,
      totalBytes: _total,
    );
    if (status == DownloadStatus.completed) {
      _events.add(
        DownloadEvent.completed(downloadId: id, filePath: sink.filePath ?? ''),
      );
    }
    return info;
  }

  void _fail(DownloadError error) {
    _log.warning('Download $id failed (${error.code}): ${error.message}');
    _setStatus(DownloadStatus.failed);
    _events.add(
      DownloadEvent.failed(
        downloadId: id,
        code: error.code,
        message: error.message,
      ),
    );
  }

  void _setStatus(DownloadStatus status) {
    if (_status == status) {
      return;
    }
    _status = status;
    _events.add(DownloadEvent.stateChanged(downloadId: id, status: status));
  }

  void _emitProgress() {
    final now = _requestClock.elapsed;
    final start = _speedWindowStart;
    if (start == null) {
      // First chunk: start the window. The speed stays 0 until the
      // window elapses, so a sub-second download never reports a
      // meaningless one-chunk rate.
      _speedWindowStart = now;
      _speedWindowBytes = _downloaded;
    } else {
      final elapsed = now - start;
      if (elapsed >= _speedWindow) {
        final bytes = _downloaded - _speedWindowBytes;
        final micros = elapsed.inMicroseconds;
        _bytesPerSecond = micros > 0 ? (bytes * 1000000 / micros).round() : 0;
        _speedWindowStart = now;
        _speedWindowBytes = _downloaded;
      }
    }
    _events.add(
      DownloadEvent.progress(
        downloadId: id,
        downloadedBytes: _downloaded,
        totalBytes: _total,
        bytesPerSecond: _bytesPerSecond,
      ),
    );
  }

  void _resetTransferProgress() {
    _downloaded = _segmentStates.fold(0, (sum, s) => sum + s.downloaded);
    _speedWindowStart = null;
    _speedWindowBytes = 0;
    _bytesPerSecond = 0;
    _emitProgress();
  }

  _SegmentState _stateFor(Segment segment) {
    final state = _SegmentState(segment);
    // Weak or missing validators do not prove that saved bytes still
    // belong to this representation. Restart instead of splicing.
    if (_eTag == null ||
        _eTag != resumeETag ||
        !sameResourceLocation(_finalUrl!, resumeFinalUrl ?? url)) {
      return state;
    }
    for (final entry in resumeFrom) {
      if (entry.segmentId == segment.id &&
          entry.start == segment.start &&
          entry.end == segment.end) {
        final length = segment.length;
        state.downloaded = length == null
            ? entry.downloaded
            : entry.downloaded.clamp(0, length);
        break;
      }
    }
    return state;
  }

  Future<void> _fallbackToSingleStream() async {
    if (_cancelled) {
      return;
    }
    _log.info('Server ignored Range for $url; falling back to single-stream');
    _abort();
    _aborted = false;
    if (!_paused) {
      _cancelGate = null;
    }
    _connectionLimit = 1;
    _eTag = null;
    const single = Segment(id: 0, start: 0, end: null);
    _segmentStates.clear();
    _segmentStates.add(_SegmentState(single));
    _resetTransferProgress();
    await _runSegment(_segmentStates.first);
  }

  Future<void> _runSegment(_SegmentState state) async {
    final segment = state.segment;
    var attempts = 0;
    var retryAt = Duration.zero;
    while (!state.isComplete) {
      final admittedLimit = await _admitRequest(retryAt);
      if (admittedLimit == null) {
        return;
      }
      _cancelGate ??= Completer<void>();
      final interrupted = _cancelGate!;
      try {
        if (_cancelled || _aborted) {
          return;
        }
        if (_paused) {
          continue;
        }
        if (_eTag == null && state.downloaded > 0) {
          // Without If-Range, restart this segment from its own first byte.
          // Keep bytes already written by other segments in the total.
          state.downloaded = 0;
          _resetTransferProgress();
        }
        await _pumpSegment(segment, state, interrupted);
        if (interrupted.isCompleted) {
          continue;
        }
        if (state.isComplete || segment.length == null) {
          return;
        }
        throw DownloadError(
          'truncated',
          'Stream ended before segment ${segment.id} was complete',
        );
      } on _RangeIgnored {
        if (_aborted) {
          return;
        }
        _abort();
        rethrow;
      } on DownloadError catch (error) {
        if (interrupted.isCompleted) {
          continue;
        }
        if (error.code == 'range-ignored') {
          _abort();
          throw const _RangeIgnored();
        }
        if (_cancelled || _aborted) {
          return;
        }
        final terminalHint = _overlongRetryAfter(error);
        if (terminalHint != null) {
          _abort();
          throw terminalHint;
        }
        final overloaded = _isOverloaded(error);
        final shouldBackOffConnections =
            maxRetries > 0 &&
            admittedLimit > 1 &&
            (overloaded ||
                (attempts > 0 &&
                    (error.code == 'network' || error.code == 'timeout')));
        if (!_isTransient(error) ||
            (!shouldBackOffConnections && attempts >= maxRetries)) {
          _abort();
          rethrow;
        }
        retryAt = _scheduleRetry(error, attempts + 1);
        if (shouldBackOffConnections) {
          // A rejected request gets a chance at the lower limit without
          // spending a retry. Late errors from the same burst share that
          // reduction; every subsequent burst can only step down to one.
          final reducedLimit = admittedLimit ~/ 2;
          if (reducedLimit < _connectionLimit) {
            _connectionLimit = reducedLimit;
            _log.fine('Reducing download request limit to $_connectionLimit');
          }
          _log.fine(
            'Segment ${segment.id} failed (${error.code}); '
            'retrying at lower request limit ($admittedLimit -> $_connectionLimit)',
          );
        } else {
          attempts++;
          _log.fine(
            'Segment ${segment.id} failed (${error.code}); '
            'retry budget used: $attempts/$maxRetries',
          );
        }
      } catch (_) {
        if (_cancelled || _aborted) {
          return;
        }
        _abort();
        rethrow;
      } finally {
        _releaseRequest();
      }
    }
  }

  Future<T?> _runStartupStage<T extends Object>(
    String stage,
    Future<T> Function() request,
  ) async {
    var attempts = 0;
    var retryAt = Duration.zero;
    while (await _admitRequest(retryAt) != null) {
      try {
        if (_cancelled) return null;
        if (_paused) continue;
        final result = await request();
        return _cancelled ? null : result;
      } on DownloadError catch (error) {
        if (_cancelled) return null;
        final terminalHint = _overlongRetryAfter(error);
        if (terminalHint != null) throw terminalHint;
        if (!_isTransient(error) || attempts >= maxRetries) rethrow;
        retryAt = _scheduleRetry(error, ++attempts);
        _log.fine(
          '$stage failed (${error.code}); '
          'retry budget used: $attempts/$maxRetries',
        );
      } catch (_) {
        if (_cancelled) return null;
        rethrow;
      } finally {
        _releaseRequest();
      }
    }
    return null;
  }

  void _releaseRequest() {
    _activeRequests--;
    _notifyRequestChanged();
  }

  Future<int?> _admitRequest(Duration retryAt) async {
    while (!_cancelled && !_aborted) {
      await _waitIfPaused();
      if (_cancelled || _aborted || _paused) {
        continue;
      }
      final available = _activeRequests < _connectionLimit;
      final readyAt = retryAt > _cooldownUntil ? retryAt : _cooldownUntil;
      final remaining = readyAt - _requestClock.elapsed;
      if (available && remaining <= Duration.zero) {
        _activeRequests++;
        return _connectionLimit;
      }
      _requestChanged ??= Completer<void>();
      final changed = _requestChanged!.future;
      if (!available) {
        await changed;
      } else {
        final elapsed = Completer<void>();
        final timer = Timer(remaining, elapsed.complete);
        try {
          await Future.any([changed, elapsed.future]);
        } finally {
          timer.cancel();
        }
      }
    }
    return null;
  }

  void _notifyRequestChanged() {
    final changed = _requestChanged;
    _requestChanged = null;
    changed?.complete();
  }

  Future<void> _pumpSegment(
    Segment segment,
    _SegmentState state,
    Completer<void> interrupted,
  ) async {
    final start = segment.start + state.downloaded;
    final stream = transport.openStream(
      url,
      start: start == 0 && segment.end == null ? null : start,
      end: segment.end,
      ifRange: _eTag,
      expectedFinalUrl: segment.end != null ? _finalUrl : null,
      expectedTotalBytes: segment.end != null ? _total : null,
      onFullResponse: segment.end != null
          ? null
          : (length) {
              if (!interrupted.isCompleted) {
                // HEAD and an earlier range describe earlier responses. A full
                // attempt must use its own framing, including unknown length.
                _total = length ?? -1;
              }
            },
      headers: _headers,
    );
    final iterator = StreamIterator<List<int>>(stream);
    _iterators[iterator] = null;
    try {
      while (await iterator.moveNext().timeout(
        readTimeout,
        onTimeout: () => throw const DownloadError(
          'timeout',
          'Timed out waiting for the next download chunk',
        ),
      )) {
        final chunk = iterator.current;
        final remaining = segment.length == null
            ? null
            : segment.length! - state.downloaded;
        if (remaining != null && chunk.length > remaining) {
          throw const _RangeIgnored();
        }
        if (chunk.isEmpty) {
          continue;
        }
        if (interrupted.isCompleted) {
          return;
        }
        final reservation = limiter?.reserve(
          id,
          chunk.length,
          priority: priority,
        );
        if (reservation != null) {
          _bandwidthWaits.add(reservation);
          try {
            if (!await reservation.ready || interrupted.isCompleted) {
              reservation.cancel();
              return;
            }
            reservation.commit();
          } finally {
            _bandwidthWaits.remove(reservation);
          }
        }
        await sink.write(segment.start + state.downloaded, chunk);
        state.downloaded += chunk.length;
        _downloaded += chunk.length;
        _emitProgress();
        if (interrupted.isCompleted) {
          return;
        }
      }
    } finally {
      final cancellation = _iterators.remove(iterator);
      await (cancellation ?? iterator.cancel());
    }
  }

  Future<void> _waitIfPaused() async {
    if (!_paused) {
      return;
    }
    _resumeGate ??= Completer<void>();
    await _resumeGate!.future;
  }

  void _completeCancelGate() {
    for (final reservation in _bandwidthWaits) {
      reservation.cancel();
    }
    final gate = _cancelGate;
    if (gate != null && !gate.isCompleted) {
      gate.complete();
    }
  }

  void _abort() {
    _aborted = true;
    _completeCancelGate();
    _cancelIterators();
    _notifyRequestChanged();
  }

  void _cancelIterators() {
    for (final iterator in _iterators.keys.toList()) {
      // Keep the first cancellation future: a second cancel() does not
      // wait for cleanup. Late errors from an interrupted stream belong
      // to that request and must not escape as unhandled async errors.
      _iterators[iterator] ??= iterator.cancel().then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          _log.fine('Interrupted stream closed with an error', error, stack);
        },
      );
    }
  }

  Future<void> _closeSink() async {
    if (_sinkClosed) {
      return;
    }
    _sinkClosed = true;
    await sink.close();
  }

  bool _isOverloaded(DownloadError error) =>
      error.code == 'http-429' || error.code == 'http-503';

  DownloadError? _overlongRetryAfter(DownloadError error) {
    final hint = error.retryAfter;
    if (!_isOverloaded(error) || hint == null || hint <= _maxRetryDelay) {
      return null;
    }
    final status = error.code.substring('http-'.length);
    final seconds =
        hint.inSeconds +
        (hint.inMicroseconds % Duration.microsecondsPerSecond == 0 ? 0 : 1);
    return DownloadError(
      'retry-after-too-long',
      'HTTP $status requested a wait of $seconds seconds. '
          'Automatic retry stopped; try again after the requested wait.',
      retryAfter: hint,
    );
  }

  Duration _scheduleRetry(DownloadError error, int attempt) {
    final now = _requestClock.elapsed;
    final backoff = _backoffDelay(attempt);
    final retryAt = now + backoff;
    if (_isOverloaded(error)) {
      final hint = error.retryAfter;
      final until = hint != null && hint > backoff ? now + hint : retryAt;
      if (until > _cooldownUntil) {
        _cooldownUntil = until;
      }
    }
    return retryAt;
  }

  Duration _backoffDelay(int attempt) {
    var delay = retryDelay;
    if (delay <= Duration.zero) return Duration.zero;
    const halfMax = Duration(seconds: 30);
    for (var i = 1; i < attempt; i++) {
      if (delay >= halfMax) return _maxRetryDelay;
      delay *= 2;
    }
    return delay > _maxRetryDelay ? _maxRetryDelay : delay;
  }

  bool _isTransient(DownloadError error) {
    switch (error.code) {
      case 'network':
      case 'timeout':
      case 'truncated':
      case 'http-429':
        return true;
      default:
        if (error.code.startsWith('http-')) {
          final status = int.tryParse(error.code.substring(5));
          return status != null && status >= 500 && status < 600;
        }
        return false;
    }
  }
}
