import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:logging/logging.dart';

final _log = Logger('HttpTransport');

/// `dart:io` HttpClient implementation of [DownloadTransport].
class HttpTransport implements DownloadTransport {
  HttpTransport({
    HttpClient? client,
    this.connectionTimeout = const Duration(seconds: 15),
    this.requestTimeout = const Duration(seconds: 30),
  }) : _client = client ?? (HttpClient()..autoUncompress = false) {
    _client.connectionTimeout = connectionTimeout;
  }

  final HttpClient _client;

  /// Timeout for establishing a connection.
  final Duration connectionTimeout;

  /// Timeout for opening a request and receiving headers, not for the body.
  final Duration requestTimeout;

  @override
  Future<ResourceInfo> probe(Uri url, {Map<String, String>? headers}) async {
    try {
      final response = await _request('HEAD', url, headers: headers);
      if (response.statusCode == HttpStatus.methodNotAllowed ||
          response.statusCode == HttpStatus.notImplemented) {
        await response.drain<void>();
        _log.fine('HEAD not allowed for $url; falling back to range GET');
        return await _probeWithRange(url, headers: headers);
      }
      if (response.statusCode >= HttpStatus.badRequest) {
        final retryAfterHeader = response.headers.value('retry-after');
        await response.drain<void>();
        _throwForStatus(
          url,
          response.statusCode,
          retryAfterHeader: retryAfterHeader,
        );
      }
      final info = _resourceInfo(url, response);
      await response.drain<void>();
      _log.fine(
        'Probed $url: ${info.contentLength} bytes, '
        'range=${info.supportsRange}',
      );
      return info;
    } on DownloadError {
      rethrow;
    } on TimeoutException {
      throw DownloadError(
        'timeout',
        'Probe timed out after ${requestTimeout.inSeconds}s: $url',
      );
    } on SocketException catch (e) {
      throw DownloadError('network', e.message);
    } on HttpException catch (e) {
      throw DownloadError('network', e.message);
    }
  }

  @override
  Future<RangeValidation> validateRange(
    Uri url, {
    required int start,
    required int end,
    Map<String, String>? headers,
  }) async {
    try {
      final response = await _request(
        'GET',
        url,
        headers: {...?headers, 'range': 'bytes=$start-$end'},
      );
      try {
        if (response.statusCode == HttpStatus.ok) {
          return const RangeValidation.invalid(
            'Server ignored Range and returned 200; use single-stream mode',
          );
        }
        if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
          return const RangeValidation.invalid('Server rejected Range with 416');
        }
        if (response.statusCode != HttpStatus.partialContent) {
          _throwForStatus(
            url,
            response.statusCode,
            retryAfterHeader: response.headers.value('retry-after'),
          );
        }
        final ranges = response.headers['content-range'];
        final contentRange = ranges != null && ranges.length == 1
            ? ranges.single
            : null;
        final parsed = _parseContentRange(contentRange);
        if (parsed == null) {
          return const RangeValidation.invalid(
            'Missing or malformed Content-Range header',
          );
        }
        final (rangeStart, rangeEnd, total) = parsed;
        if (rangeStart != start || rangeEnd != end) {
          return RangeValidation.invalid(
            'Content-Range $contentRange does not match requested '
            'bytes $start-$end',
          );
        }
        final expectedLength = end - start + 1;
        final contentLength = response.headers.contentLength;
        if (contentLength >= 0 && contentLength != expectedLength) {
          return RangeValidation.invalid(
            'Body length $contentLength does not match requested range '
            'length $expectedLength',
          );
        }
        if (total != null && total <= rangeEnd) {
          return const RangeValidation.invalid('Invalid Content-Range total');
        }
        final tags = response.headers['etag'];
        if (tags != null && tags.length != 1) {
          return const RangeValidation.invalid('Ambiguous range ETag');
        }
        return RangeValidation.valid(
          totalBytes: total,
          finalUrl: _finalUrl(url, response),
          eTag: tags?.single,
        );
      } finally {
        await response.listen(null).cancel();
      }
    } on DownloadError {
      rethrow;
    } on TimeoutException {
      throw DownloadError(
        'timeout',
        'Range validation timed out after ${requestTimeout.inSeconds}s: $url',
      );
    } on SocketException catch (e) {
      throw DownloadError('network', e.message);
    } on HttpException catch (e) {
      throw DownloadError('network', e.message);
    }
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
    final requestHeaders = <String, String>{...?headers};
    if (start != null) {
      requestHeaders['range'] = end != null
          ? 'bytes=$start-$end'
          : 'bytes=$start-';
    }
    if (ifRange != null) {
      requestHeaders['if-range'] = ifRange;
    }
    final response = await _openResponse(url, requestHeaders);
    if (response.statusCode == HttpStatus.partialContent) {
      final violation =
          expectedFinalUrl != null &&
              !sameResourceLocation(
                _finalUrl(url, response),
                expectedFinalUrl,
              )
          ? 'Server answered 206 from a different resource URL'
          : _contentRangeViolation(
              response,
              start: start,
              end: end,
              ifRange: ifRange,
              expectedTotalBytes: expectedTotalBytes,
            );
      if (violation != null) {
        // Never yield bytes from a 206 that was not requested, serves a
        // different range, or carries a stale validator: the task would
        // write them at the wrong offsets. Release the body without
        // reading the file before the fallback restarts at zero.
        await _discard(response);
        throw DownloadError('range-ignored', violation);
      }
      yield* _withNetworkErrors(response);
    } else if (response.statusCode == HttpStatus.ok) {
      if (start != null && (start != 0 || end != null)) {
        // A bounded range (or a resume from a non-zero offset) was
        // requested but the server answered 200 with the whole file:
        // it ignored the Range. Fail fast instead of streaming the
        // full body into a segment offset, which would write wrong
        // bytes up to the segment length and only then trigger the
        // fallback (progress reaching 100% first, then resetting
        // to 0). An open `bytes=0-` request is excluded: a 200 there
        // is the full file, which is exactly what a single-stream
        // download (and the fallback) wants.
        // Discard the response without reading the entire file before
        // allowing the task to restart at offset zero.
        await _discard(response);
        throw const DownloadError(
          'range-ignored',
          'Server ignored Range and returned 200',
        );
      }
      final length = response.headers.contentLength;
      onFullResponse?.call(length >= 0 ? length : null);
      yield* _withNetworkErrors(response);
    } else if (start != null &&
        response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      await _discard(response);
      throw const DownloadError('range-ignored', 'Server rejected Range with 416');
    } else {
      final retryAfterHeader = response.headers.value('retry-after');
      await _discard(response);
      _throwForStatus(
        url,
        response.statusCode,
        retryAfterHeader: retryAfterHeader,
      );
    }
  }

  /// A 206 must serve the range that was asked for: a server
  /// answering with a different range would write bytes at the wrong
  /// offsets yet still complete. The probe-time `validateRange` only
  /// checks the `bytes=0-0` probe, so every segment stream checks
  /// its own response. A mismatch is a 'range-ignored': the task
  /// falls back to a single stream from the start.
  ///
  /// A response to a request without a Range must not be a 206: nothing
  /// was requested for its Content-Range to match, and streaming the
  /// returned prefix as the whole file would silently truncate it.
  ///
  /// A 206 for a resume also carries If-Range. When that is a strong
  /// validator, the response ETag must be the same: a different ETag
  /// means the representation changed and these bytes do not continue
  /// the existing file.
  ///
  /// Returns the reason the response cannot be streamed, or null when
  /// it is safe.
  String? _contentRangeViolation(
    HttpClientResponse response, {
    required int? start,
    required int? end,
    String? ifRange,
    int? expectedTotalBytes,
  }) {
    if (start == null) {
      return 'Server answered 206 for a request without a Range';
    }
    final ranges = response.headers['content-range'];
    final parsed = _parseContentRange(
      ranges != null && ranges.length == 1 ? ranges.single : null,
    );
    if (parsed == null ||
        parsed.$1 != start ||
        (end != null && parsed.$2 != end)) {
      return 'Server answered 206 with a Content-Range that does not match '
          'the requested range';
    }
    if (expectedTotalBytes != null && parsed.$3 != expectedTotalBytes) {
      return 'Server answered 206 with a different total length';
    }
    final strongIfRange = _strongIfRange(ifRange);
    if (strongIfRange != null) {
      final tags = response.headers['etag'];
      if (tags != null && (tags.length != 1 || tags.single != strongIfRange)) {
        return 'Server answered 206 with an ETag that does not match If-Range';
      }
    }
    return null;
  }

  // A weak validator or an HTTP-date cannot be compared with a response ETag.
  static final _strongETag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$');

  String? _strongIfRange(String? ifRange) {
    final value = ifRange?.trim();
    return value != null && _strongETag.hasMatch(value) ? value : null;
  }

  /// Releases a response body without reading it: cancelling destroys
  /// the connection, while draining a 200 fallback would download the
  /// whole file just to throw it away.
  Future<void> _discard(HttpClientResponse response) async {
    try {
      await response.listen(null, onError: (Object _) {}).cancel();
    } catch (error) {
      // The body was already closed or the connection failed; there is
      // nothing left to release.
      _log.finest('Could not discard response body: $error');
    }
  }

  /// Converts a dropped connection mid-body into a transient network
  /// error. Errors from a `yield*` stream bypass a try/catch around
  /// the yield, so the conversion has to happen on the stream itself:
  /// the task retries a DownloadError('network') instead of failing
  /// on the raw HttpException.
  Stream<List<int>> _withNetworkErrors(Stream<List<int>> source) {
    return source.handleError((Object error) {
      if (error is SocketException) {
        throw DownloadError('network', error.message);
      }
      if (error is HttpException) {
        throw DownloadError('network', error.message);
      }
      throw error;
    });
  }

  @override
  void close() {
    _client.close(force: true);
  }

  Future<HttpClientResponse> _openResponse(
    Uri url,
    Map<String, String> headers,
  ) async {
    try {
      return await _request('GET', url, headers: headers);
    } on TimeoutException {
      throw DownloadError(
        'timeout',
        'Timed out waiting for HTTP headers: $url',
      );
    } on SocketException catch (e) {
      throw DownloadError('network', e.message);
    } on HttpException catch (e) {
      throw DownloadError('network', e.message);
    }
  }

  Future<HttpClientResponse> _request(
    String method,
    Uri url, {
    Map<String, String>? headers,
  }) async {
    HttpClientRequest? activeRequest;
    var timedOut = false;

    Future<HttpClientResponse> send() async {
      final request = await _client.openUrl(method, url);
      activeRequest = request;
      if (timedOut) {
        // Observe done before aborting a request that opened after the deadline.
        final done = request.done;
        request.abort();
        return done;
      }
      // File downloads want the raw bytes: never let the server send a
      // compressed body whose Content-Length no longer matches it.
      request.headers.set('accept-encoding', 'identity');
      headers?.forEach(request.headers.set);
      _log.fine(
        'HTTP $method $url range=${headers?['range'] ?? 'none'} '
        'cookiePresent=${headers?.containsKey('cookie') ?? false} '
        'referrerPresent=${headers?.containsKey('referer') ?? false}',
      );
      final response = await request.close();
      // A response that races the timeout still owns a body to release.
      if (timedOut) await _discard(response);
      return response;
    }

    final response = await send().timeout(
      requestTimeout,
      onTimeout: () {
        timedOut = true;
        activeRequest?.abort();
        throw TimeoutException(
          'Timed out waiting for HTTP headers',
          requestTimeout,
        );
      },
    );
    final type = response.headers.contentType?.mimeType;
    _log.fine(
      'HTTP $method response: status=${response.statusCode} '
      'finalUrl=${_finalUrl(url, response)} redirects=${response.redirects.length} '
      'contentType=$type contentLength=${response.headers.contentLength} '
      'contentRange=${response.headers['content-range']} '
      'acceptRanges=${response.headers['accept-ranges']}',
    );
    if (method == 'GET' &&
        (type == 'text/html' || type == 'application/xhtml+xml')) {
      _log.warning(
        'HTTP GET returned HTML, which may be a landing, login, or challenge page; '
        'an HTTP 200 is not proof that the intended file was served',
      );
    }
    return response;
  }

  Future<ResourceInfo> _probeWithRange(
    Uri url, {
    Map<String, String>? headers,
  }) async {
    try {
      final response = await _request(
        'GET',
        url,
        headers: {...?headers, 'range': 'bytes=0-0'},
      );
      try {
        if (response.statusCode == HttpStatus.partialContent) {
          final total = _parseContentRangeTotal(
            response.headers.value('content-range'),
          );
          final info = _resourceInfo(url, response);
          // Content-Length on 206 is the size of the slice, not the file.
          return info.copyWith(contentLength: total);
        }
        if (response.statusCode == HttpStatus.ok) {
          return _resourceInfo(url, response);
        }
        _throwForStatus(
          url,
          response.statusCode,
          retryAfterHeader: response.headers.value('retry-after'),
        );
      } finally {
        await response.listen(null).cancel();
      }
    } on DownloadError {
      rethrow;
    } on TimeoutException {
      throw DownloadError(
        'timeout',
        'Probe timed out after ${requestTimeout.inSeconds}s: $url',
      );
    } on SocketException catch (e) {
      throw DownloadError('network', e.message);
    } on HttpException catch (e) {
      throw DownloadError('network', e.message);
    }
  }

  ResourceInfo _resourceInfo(Uri url, HttpClientResponse response) {
    final headers = response.headers;
    final contentLength = headers.contentLength;
    return ResourceInfo(
      finalUrl: _finalUrl(url, response),
      statusCode: response.statusCode,
      contentLength: contentLength >= 0 ? contentLength : null,
      supportsRange: (headers['accept-ranges'] ?? const <String>[]).any(
        (field) => field
            .split(',')
            .any((unit) => unit.trim().toLowerCase() == 'bytes'),
      ),
      eTag: headers.value('etag'),
      lastModified: headers.value('last-modified'),
      contentDisposition: headers.value('content-disposition'),
      contentType: headers.contentType?.mimeType,
      fileName: _fileName(url, headers.value('content-disposition')),
    );
  }

  Uri _finalUrl(Uri url, HttpClientResponse response) {
    // Redirect locations are often relative, and Dart keeps them
    // that way in RedirectInfo.location: resolve each hop against
    // the previous URL so the final URL is absolute even after a
    // chain of relative redirects.
    var current = url;
    for (final redirect in response.redirects) {
      current = current.resolveUri(redirect.location);
    }
    return current;
  }

  String _fileName(Uri url, String? contentDisposition) {
    if (contentDisposition != null) {
      final match = RegExp(
        'filename\\*?=(?:UTF-8\'\')?"?([^";]+)"?',
      ).firstMatch(contentDisposition);
      if (match != null) {
        // A bare '%' (or other invalid encoding) in the header is
        // not valid percent-encoding: fall through to the URL path
        // segment below instead of throwing ArgumentError.
        try {
          final name = Uri.decodeComponent(match.group(1)!).trim();
          if (name.isNotEmpty) {
            return name;
          }
        } on ArgumentError {
          // Fall through to the path-segment fallback below.
        }
      }
    }
    if (url.pathSegments.isNotEmpty && url.pathSegments.last.isNotEmpty) {
      return url.pathSegments.last;
    }
    return 'download';
  }

  (int, int, int?)? _parseContentRange(String? contentRange) {
    if (contentRange == null) {
      return null;
    }
    final match = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+|\*)$',
    ).firstMatch(contentRange.trim());
    if (match == null) {
      return null;
    }
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    if (start == null || end == null) {
      return null;
    }
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    if (totalText != '*' && total == null) {
      return null;
    }
    return (start, end, total);
  }

  int? _parseContentRangeTotal(String? contentRange) {
    return _parseContentRange(contentRange)?.$3;
  }

  Never _throwForStatus(Uri url, int statusCode, {String? retryAfterHeader}) {
    throw DownloadError(
      'http-$statusCode',
      'HTTP $statusCode for $url',
      retryAfter: _retryAfterFor(statusCode, retryAfterHeader),
    );
  }

  Duration? _retryAfterFor(int statusCode, String? retryAfterHeader) {
    if (statusCode != HttpStatus.tooManyRequests &&
        statusCode != HttpStatus.serviceUnavailable) {
      return null;
    }
    if (retryAfterHeader == null) {
      return null;
    }
    final value = retryAfterHeader.trim();
    if (value.isEmpty) {
      return null;
    }

    // Use the HTTP delta-seconds overflow sentinel (2^31 seconds) as
    // the scheduling ceiling. Bound the value before converting to
    // microseconds, and leave room for the task to add its elapsed time.
    const maxDelay = Duration(seconds: 2147483648);
    if (RegExp(r'^\d+$').hasMatch(value)) {
      final seconds = int.tryParse(value);
      return seconds == null || seconds > maxDelay.inSeconds
          ? maxDelay
          : Duration(seconds: seconds);
    }

    // HTTP-date
    try {
      final date = HttpDate.parse(value).toUtc();
      final delta = date.difference(DateTime.now().toUtc());
      if (delta.isNegative) {
        return Duration.zero;
      }
      return delta > maxDelay ? maxDelay : delta;
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }
}
