import 'dart:async';
import 'dart:io';

import 'dart:typed_data';

import '../../../network_policy.dart';

///
/// Because access announce or scrape url , the access workflow is the same , but different url
/// with diffrent query string. So this class implement the http access announce main processes,
/// such as connect , catch error , close client and so on.
///
/// The classes which [with] this mixin , need to implement ```generateQueryParameters``` method, ```url``` property
/// ```processResponseData``` method.
/// - ```generateQueryParameters``` return the query parameters map , this class will make them to be the query string
/// - ```url``` the announce or scrape url
/// - ```processResponseData``` deal with the response byte buffer , and return the useful informations from announce.
///
///
/// Invoke ```httpGet``` method to start access remote , see HttpTracker:
///
/// ```dart
///    @override
///    Future announce(String event) {
///      _currentEvent = event;
///      return httpGet();
///    }
///
/// ```
///
/// It record the event type and invoke httpGet directly to access remote. of course , it has implemented the abstract method and
/// property of this mixin.
///
///
mixin HttpTrackerBase {
  HttpClient? _httpClient;

  HttpClientRequest? _request;
  StreamSubscription? _sc;

  NetworkPolicy? networkPolicy;
  Future<Object?>? _managedRequest;
  static const _requestTimeout = Duration(seconds: 10);
  static const _maxResponseBytes = 1024 * 1024;

  /// Return a map with query params.
  /// [options] is a map , it help to generate paramter
  ///
  /// *NOTE*
  ///
  /// The param map's key is the query pair'key , it allow the duplicated key:
  ///
  /// `http://some.com?key=value1&key=value2`
  ///
  /// so , the param map's value is not `String` type but `dynamic`, because it can be a `List`.
  /// If the value is `List` , the query string will be generated with duplicate key :
  /// ```dart
  ///   var map = <String,List>{};
  ///   var list = ['Sam','Bob'];
  ///   map['name'] = list;
  ///   return map;
  /// ```
  /// Then access url with the query string will be : `http://remoteurl?name=Sam&name=Bob`
  Map<String, dynamic>? generateQueryParameters(Map<String, dynamic> options);

  /// Return the remote Url
  Uri get url;

  bool _closed = false;

  bool get isClosed => _closed;

  /// Create an access URL.
  ///
  /// Subclasses must implement the 'url' property and
  /// the 'generateQueryParameters' method to correctly initiate the access
  String _createAccessURL(Map<String, dynamic> options) {
    var parameters = generateQueryParameters(options);
    if (parameters == null || parameters.isEmpty) {
      throw Exception('Query params can not be empty');
    }
    var queryStr = parameters.keys.fold<String>('', (previousValue, key) {
      var values = parameters[key];
      if (values is String) {
        previousValue += '&$key=$values';
        return previousValue;
      }
      if (values is List) {
        for (var value in values) {
          previousValue += '&$key=$value';
        }
        return previousValue;
      }
      return previousValue;
    });
    // Preserve the original path encoding and tracker-supplied query.
    return '${url.toString()}${url.hasQuery ? '' : '?'}'
        '${url.query.isEmpty ? queryStr.substring(1) : queryStr}';
  }

  ///
  /// close the http client
  Future<void> close() async {
    _closed = true;
    await _clear();
    try {
      await _managedRequest;
    } on Object {
      // Announce caller owns the error; close only drains the request.
    }
  }

  Future<void> _clear() async {
    _httpClient?.close(force: true);
    _httpClient = null;
    _request?.abort();
    _request = null;
    await _sc?.cancel();
    _sc = null;
  }

  Future<List<int>> _receiveResponseData(HttpClientResponse? response) async {
    var c = Completer<List<int>>();
    var d = <int>[];
    _sc = response?.listen((event) {
      d.addAll(event);
    }, onDone: () {
      if (!c.isCompleted) c.complete(d);
    }, onError: (e) {
      if (!c.isCompleted) c.completeError(e);
    });
    return c.future;
  }

  ///
  /// HTTP GET request. Returns a Future. If there is an issue with the access,
  /// such as a non-200 response code, timeout, problems with data reception,
  /// URL parsing errors, etc., they will all be caught by the Future's
  /// catchError.
  ///
  Future<T?> httpGet<T>(Map<String, dynamic> options) async {
    if (isClosed) {
      return null;
    }
    final policy = networkPolicy;
    if (policy != null) {
      final operation = _managedGet<T>(options, policy);
      _managedRequest = operation;
      try {
        return await operation;
      } finally {
        if (identical(_managedRequest, operation)) _managedRequest = null;
      }
    }
    try {
      var url = _createAccessURL(options);
      var uri = Uri.parse(url);
      _httpClient?.close();
      _httpClient = HttpClient();
      _request?.abort();
      _request = await _httpClient?.getUrl(uri);
      var response = await _request?.close();

      var datas = await _receiveResponseData(response);
      await _clear();
      return processResponseData(Uint8List.fromList(datas)) as T?;
    } catch (e) {
      await _clear();
      rethrow;
    }
  }

  Future<T?> _managedGet<T>(Map<String, dynamic> options, NetworkPolicy policy) async {
    var target = Uri.parse(_createAccessURL(options));
    // Use the same validation for the initial URL and every redirect.
    target = policy.trackerRedirect(url, target.toString());
    for (var hop = 0; hop <= 3 && !isClosed; hop++) {
      final client = HttpClient()
        ..findProxy = ((_) => 'DIRECT')
        ..connectionTimeout = _requestTimeout
        ..autoUncompress = false;
      _httpClient = client;
      try {
        final addresses = await policy.resolve(target.host, target.port)
            .timeout(_requestTimeout);
        if (isClosed) return null;
        client.connectionFactory = (uri, proxyHost, proxyPort) async {
          if (isClosed || proxyHost != null || proxyPort != null ||
              uri.host != target.host || uri.port != target.port ||
              uri.scheme != target.scheme ||
              !policy.allows(addresses.first, uri.port)) {
            throw const SocketException('Tracker connection denied');
          }
          final tcp = await Socket.startConnect(addresses.first, uri.port);
          if (isClosed) tcp.cancel();
          if (uri.scheme != 'https') return tcp;
          Socket? socket;
          final secure = tcp.socket.then<Socket>((connected) {
            socket = connected;
            if (isClosed) {
              connected.destroy();
              throw const SocketException('Tracker closed');
            }
            return SecureSocket.secure(connected, host: uri.host);
          });
          return ConnectionTask.fromSocket(secure, () {
            tcp.cancel();
            socket?.destroy();
          });
        };
        final request = await client.getUrl(target).timeout(_requestTimeout);
        if (isClosed) return null;
        request.followRedirects = false;
        _request = request;
        final response = await request.close().timeout(_requestTimeout);
        if (response.isRedirect) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          if (location == null) break;
          target = policy.trackerRedirect(target, location);
          continue;
        }
        if (response.statusCode != HttpStatus.ok ||
            response.contentLength > _maxResponseBytes) {
          throw const HttpException('Invalid tracker response');
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(_requestTimeout)) {
          if (bytes.length + chunk.length > _maxResponseBytes) {
            throw const HttpException('Tracker response too large');
          }
          bytes.add(chunk);
        }
        return isClosed ? null : processResponseData(bytes.takeBytes()) as T?;
      } finally {
        await _clear();
      }
    }
    return null;
  }

  /// Process the remote response byte buffer and return the useful informations they need.
  Object? processResponseData(Uint8List data);
}
