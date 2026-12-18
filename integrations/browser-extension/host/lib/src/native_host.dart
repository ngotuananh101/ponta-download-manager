import 'dart:async';

import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'native_message_codec.dart';

/// The Native Messaging host: reads length-prefixed JSON messages
/// from the browser extension, forwards `download.create` and
/// `ytdlp.probe` to the running engine over IPC, and writes a
/// length-prefixed reply.
/// The host is long-lived for one native port; the loop ends when
/// stdin closes (EOF). Only a bounded summary (host + file name)
/// is ever logged — never the full URL, never cookies.
class NativeHost {
  NativeHost({
    required Future<IpcClient> Function() clientFactory,
    required this.downloadDirectory,
    this.runningClientFactory,
    this.torrentOfferTimeout = const Duration(seconds: 15),
  }) : _clientFactory = clientFactory;

  final Future<IpcClient> Function() _clientFactory;
  final String downloadDirectory;
  final Future<IpcClient> Function()? runningClientFactory;
  final Duration torrentOfferTimeout;
  final _log = Logger('NativeHost');

  IpcClient? _client;
  final _uncertainTorrentOffers = <String>{};

  Future<void> run(
    Stream<List<int>> input,
    StreamSink<List<int>> output,
  ) async {
    var queue = Future<void>.value();
    final done = Completer<void>();
    var stopped = false;

    // The browser port can close while a request is in flight. A failed
    // write means no later reply can be delivered either, so stop the
    // loop instead of leaving the queue on a failed future (which would
    // swallow every message after it and never complete [done]).
    void stop(Object error) {
      if (stopped) {
        return;
      }
      stopped = true;
      _log.warning('Stopping native host after a failed output write: $error');
      if (!done.isCompleted) {
        done.complete();
      }
    }

    final subscription = NativeMessageCodec.decode(input).listen(
      (message) {
        queue = queue.then((_) async {
          if (stopped) {
            return;
          }
          final reply = await _handle(message);
          if (stopped) {
            return;
          }
          try {
            output.add(NativeMessageCodec.encode(reply));
          } catch (e) {
            stop(e);
          }
        });
      },
      onError: (Object _) {
        _log.warning('Dropping malformed native message');
      },
      onDone: () async {
        await queue;
        if (!done.isCompleted) {
          done.complete();
        }
      },
      cancelOnError: false,
    );
    await done.future;
    await subscription.cancel();
    await _client?.close();
  }

  Future<Map<String, Object?>> _handle(Map<String, Object?> message) async {
    final id = message['id'];
    if (id is! String) {
      return _error(id, IpcErrorCode.invalidMessage, 'Unknown message');
    }
    final type = message['type'];
    if (type == 'settings.exclusions.sync') {
      final edits = parseExclusionEdits(message['edits']);
      if (edits == null || message.length != 3) {
        return _error(id, IpcErrorCode.invalidParams, 'Invalid site changes');
      }
      try {
        // Settings maintenance must not launch the desktop app.
        final connect = runningClientFactory;
        if (connect == null && _client == null) {
          return _error(id, 'settings-unavailable', 'Could not sync settings');
        }
        final client = _client ??= await connect!();
        final result = await client.request('settings.exclusions.sync', {
          'edits': edits,
        });
        final sites = result['excludedSites'];
        if (sites is! List ||
            sites.any((s) => s is! String || normalizeExcludedSite(s) != s)) {
          return _error(id, 'settings-unavailable', 'Could not sync settings');
        }
        return {'id': id, 'ok': true, 'excludedSites': sites};
      } catch (_) {
        return _error(id, 'settings-unavailable', 'Could not sync settings');
      }
    }
    if (type == 'torrent.offer') {
      return _handleTorrent(id, message);
    }
    if (type == 'stream.download' || type == 'stream.probe') {
      return _handleStream(id, message);
    }
    if (type == 'handoff.hello') {
      return {'id': id, 'ok': true};
    }
    if (type == 'download.create' || type == 'handoff.create') {
      return _handleCreate(id, message, durable: type == 'handoff.create');
    }
    if (type == 'handoff.resolve') {
      try {
        final client = await _ensureClient();
        return {
          'id': id,
          'ok': true,
          'downloadId': await client.resolveDownloadHandoff(id),
        };
      } catch (_) {
        return _error(id, 'handoff-unknown', 'Could not confirm the handoff');
      }
    }
    if (type == 'ytdlp.probe') {
      return _handleProbe(id, message);
    }
    return _error(id, IpcErrorCode.invalidMessage, 'Unknown message');
  }

  Future<Map<String, Object?>> _handleTorrent(String id, Map<String, Object?> message) async {
    final magnet = message['magnet'];
    if (message.length != 3 || torrentOfferIssuedAt(id) == null || !isTorrentOfferMagnet(magnet)) {
      return _error(torrentOfferIssuedAt(id) == null ? null : id,
        IpcErrorCode.invalidParams, 'Invalid torrent offer.');
    }
    Map<String, Object?> unknown() => _error(
      id, 'torrent-outcome-unknown', 'PDM did not confirm whether the torrent prompt opened.',
    );
    if (_uncertainTorrentOffers.contains(id)) return unknown();
    if (_uncertainTorrentOffers.length >= 64) {
      return _error(id, 'torrent-unavailable', 'The PDM torrent prompt is unavailable.');
    }
    final clock = Stopwatch()..start();
    Duration remaining() => torrentOfferTimeout - clock.elapsed;
    Duration bounded(Duration cap) {
      final left = remaining();
      return left < cap ? left : cap;
    }
    final IpcClient client;
    try {
      client = await _torrentClient(remaining());
    } catch (_) {
      return _error(id, 'torrent-unavailable', 'Could not connect to PDM.');
    }
    final params = {'id': id, 'magnet': magnet};
    var uncertain = false;
    while (remaining() > Duration.zero) {
      final timeout = bounded(const Duration(seconds: 2));
      try {
        final reply = await client.request('torrent.offer', params, timeout).timeout(timeout);
        if (reply['accepted'] == true) return {'id': id, 'ok': true};
        uncertain = true;
        break;
      } catch (error) {
        if (uncertain) break;
        final code = error is DownloadError ? error.code : null;
        switch (code) {
          case 'torrent-not-ready':
            const retryDelay = Duration(milliseconds: 100);
            if (remaining() <= retryDelay) {
              return _error(id, 'torrent-not-ready', 'The PDM torrent prompt is not ready.');
            }
            await Future<void>.delayed(retryDelay);
            continue;
          case 'torrent-busy':
            return _error(id, code!, 'Close the current PDM download prompt and try again.');
          case 'torrent-unavailable':
            return _error(id, code!, 'The PDM torrent prompt is unavailable.');
          case IpcErrorCode.invalidParams:
            return _error(id, IpcErrorCode.invalidParams, 'Invalid torrent offer.');
          case IpcErrorCode.unknownMethod:
            return _error(id, 'torrent-upgrade-required', 'Update PDM and its browser host to open torrents.');
        }
        uncertain = true;
        if (remaining() <= Duration.zero ||
            (error is! TimeoutException && code != IpcErrorCode.timeout && code != IpcErrorCode.connectionClosed)) {
          break;
        }
        // Reconnect only using the original client's token, not the
        // launch factory. Desktop rotates its token on each start.
        final reconnectTimeout = bounded(const Duration(seconds: 2));
        try {
          await client.reconnect(helloTimeout: reconnectTimeout).timeout(reconnectTimeout);
        } catch (_) {
          _client = null;
          unawaited(client.close().catchError((Object _) {}));
          break;
        }
      }
    }
    if (!uncertain) return _error(id, 'torrent-not-ready', 'The PDM torrent prompt is not ready.');
    // Under an unknown result, never let this port replay the request
    // through a later client. Browser-side tokens enforce the same rule.
    _uncertainTorrentOffers.add(id);
    return unknown();
  }

  Future<IpcClient> _torrentClient(Duration timeout) async {
    final current = _client;
    if (current != null) return current;
    final pending = _clientFactory();
    try {
      return _client = await pending.timeout(timeout);
    } on TimeoutException {
      // A late connection must neither post an offer nor replace a client
      // acquired for a later request.
      unawaited(pending.then((client) => client.close()).catchError((Object _) {}));
      rethrow;
    }
  }

  Future<Map<String, Object?>> _handleStream(
    String id,
    Map<String, Object?> message,
  ) async {
    final probe = message['type'] == 'stream.probe';
    final fields = {
      'type',
      'id',
      'url',
      'streamKind',
      if (!probe) ...['height', 'title'],
    };
    final title = message['title'];
    final height = message['height'];
    if (message.containsKey('height') &&
        (height is! int || height < 1 || height > 16384)) {
      return _error(id, IpcErrorCode.invalidParams, 'Invalid stream height');
    }
    final kind = switch (message['streamKind']) {
      'hls' => StreamKind.hls,
      'dash' => StreamKind.dash,
      _ => null,
    };
    final url = message['url'];
    final uri = url is String ? Uri.tryParse(url) : null;
    if (kind == null ||
        url is! String ||
        uri == null ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        (message.containsKey('title') && title is! String) ||
        message.keys.any((key) => !fields.contains(key))) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'Invalid stream parameters',
      );
    }
    if (probe) {
      try {
        final client = await _ensureClient();
        final result = await client.request('stream.probe', {
          'url': url,
        }, IpcClient.probeTimeout);
        final heights = result['heights'];
        if (heights is! List ||
            heights.any((h) => h is! int || h < 1 || h > 16384)) {
          return _error(
            id,
            'stream-probe-failed',
            'No quality information available',
          );
        }
        return {'id': id, 'ok': true, 'heights': heights};
      } catch (_) {
        return _error(
          id,
          'stream-probe-failed',
          'No quality information available',
        );
      }
    }
    try {
      final client = await _ensureClient();
      final result = await client.createDownload(
        CreateDownloadRequest(
          url: url,
          destination: p.join(
            downloadDirectory,
            _streamFileName(title as String?, kind),
          ),
          conflictPolicy: FileConflictPolicy.rename,
          streamKind: kind,
        ),
        streamHeight: height as int?,
      );
      return {'id': id, 'ok': true, 'downloadId': result.id};
    } on DownloadError catch (e) {
      if (e.code == IpcErrorCode.unknownMethod) {
        return _error(
          id,
          'stream-upgrade-required',
          'Update PDM and its browser host to download detected streams.',
        );
      }
      if (e.code != IpcErrorCode.timeout &&
          e.code != IpcErrorCode.connectionClosed) {
        return _error(id, e.code, 'PDM could not add the stream.');
      }
    } catch (_) {
      // The create may have reached the engine before the reply was lost.
    }
    return _error(
      id,
      'stream-outcome-unknown',
      'PDM did not confirm whether the stream was added.',
    );
  }

  static String _streamFileName(String? title, StreamKind kind) {
    if (title == null) return 'stream';
    final clean = title
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f\x7f-\x9f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
    final stem = StringBuffer();
    var bytes = 0;
    for (final rune in clean.runes) {
      // Leave room for the extension and any conflict suffix in a 255-byte name.
      bytes += rune <= 0x7f ? 1 : rune <= 0x7ff ? 2 : rune <= 0xffff ? 3 : 4;
      if (bytes > 220) break;
      stem.writeCharCode(rune);
    }
    var name = stem.toString().replaceFirst(RegExp(r'[. ]+$'), '');
    if (name.isEmpty) return 'stream';
    final device = name.split('.').first.trimRight();
    final reserved = RegExp(
      r'^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$',
      caseSensitive: false,
    );
    if (reserved.hasMatch(device)) {
      name = '_$name';
    }
    // The engine replaces the placeholder extension with yt-dlp's actual
    // output extension. This keeps dots within the title intact.
    return '$name.${kind == StreamKind.hls ? 'm3u8' : 'mpd'}';
  }

  Future<Map<String, Object?>> _handleCreate(
    String id,
    Map<String, Object?> message, {
    required bool durable,
  }) async {
    final url = message['url'];
    if (url is! String) {
      return _error(id, IpcErrorCode.invalidParams, 'Missing url');
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'URL must start with http:// or https://',
      );
    }
    final fileName = _fileName(message, uri);
    if (fileName == null) {
      return _error(id, IpcErrorCode.invalidParams, 'Invalid fileName');
    }
    final cookie = message['cookie'];
    if (cookie != null && cookie is! String) {
      return _error(id, IpcErrorCode.invalidParams, 'cookie must be a string');
    }
    final referrer = message['referrer'];
    if (referrer != null && referrer is! String) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'referrer must be a string',
      );
    }
    final ytDlpFormat = message['ytDlpFormat'];
    if (ytDlpFormat != null && ytDlpFormat is! String) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'ytDlpFormat must be a string',
      );
    }
    try {
      final downloadId = await _create(
        url,
        fileName,
        cookie as String?,
        referrer as String?,
        ytDlpFormat as String?,
        handoffId: durable ? id : null,
      );
      _log.info('Accepted $downloadId for ${uri.host} ($fileName)');
      return {'id': id, 'ok': true, 'downloadId': downloadId};
    } on DownloadError catch (e) {
      return _error(id, e.code, e.message);
    } catch (_) {
      return _error(
        id,
        durable ? 'handoff-unknown' : IpcErrorCode.internal,
        'Could not confirm whether PDM received the download',
      );
    }
  }

  Future<Map<String, Object?>> _handleProbe(
    String id,
    Map<String, Object?> message,
  ) async {
    final url = message['url'];
    if (url is! String) {
      return _error(id, IpcErrorCode.invalidParams, 'Missing url');
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'URL must start with http:// or https://',
      );
    }
    final cookie = message['cookie'];
    if (cookie != null && cookie is! String) {
      return _error(id, IpcErrorCode.invalidParams, 'cookie must be a string');
    }
    final referrer = message['referrer'];
    if (referrer != null && referrer is! String) {
      return _error(
        id,
        IpcErrorCode.invalidParams,
        'referrer must be a string',
      );
    }
    try {
      final client = await _ensureClient();
      final probe = await client.probeYtDlp(
        url: url,
        cookie: cookie as String?,
        referrer: referrer as String?,
      );
      _log.info('Probed ${uri.host}');
      return {'id': id, 'ok': true, 'probe': probe.toJson()};
    } on DownloadError catch (e) {
      return _error(id, e.code, e.message);
    } catch (e) {
      // A factory failure (e.g. the token file missing because the
      // app is not running) is not a DownloadError; it still needs an
      // error reply instead of hanging the host.
      return _error(id, IpcErrorCode.internal, 'Failed to probe URL: $e');
    }
  }

  String? _fileName(Map<String, Object?> message, Uri uri) {
    final supplied = message['fileName'];
    if (supplied != null) {
      if (supplied is! String || supplied.isEmpty) {
        return null;
      }
      if (supplied.contains('/') ||
          supplied.contains(r'\') ||
          supplied.contains('..')) {
        return null;
      }
      return supplied;
    }
    final segments = uri.pathSegments;
    final last = segments.isNotEmpty ? segments.last : '';
    return last.isNotEmpty ? last : 'download';
  }

  Future<String> _create(
    String url,
    String fileName,
    String? cookie,
    String? referrer,
    String? ytDlpFormat, {
    required String? handoffId,
  }) async {
    // The extension cannot show the app's file-exists dialog, so a
    // browser download never overwrites and never fails on an
    // existing file: it renames to the first free name instead.
    final request = CreateDownloadRequest(
      url: url,
      destination: p.join(downloadDirectory, fileName),
      conflictPolicy: FileConflictPolicy.rename,
      cookie: cookie,
      referrer: referrer,
      ytDlpFormat: ytDlpFormat,
    );
    final client = await _ensureClient();
    if (handoffId == null) {
      // A legacy create has no receipt: never replay it after a lost ACK.
      return (await client.createDownload(request)).id;
    }
    try {
      return await client.createDownloadOnce(handoffId, request);
    } on DownloadError catch (e) {
      if (e.code != IpcErrorCode.connectionClosed &&
          e.code != IpcErrorCode.timeout) {
        rethrow;
      }
      _client = null;
      try {
        await client.close();
        final fresh = await _ensureClient();
        return await fresh.createDownloadOnce(handoffId, request);
      } catch (_) {
        // Failure on the second connection says nothing about whether
        // the original request committed. Let the browser reconcile it.
        throw const DownloadError(
          'handoff-unknown',
          'Could not confirm the handoff',
        );
      }
    }
  }

  Future<IpcClient> _ensureClient() async {
    final client = _client;
    if (client != null) {
      return client;
    }
    final fresh = await _clientFactory();
    _client = fresh;
    return fresh;
  }

  Map<String, Object?> _error(Object? id, String code, String message) {
    return {'id': id, 'ok': false, 'code': code, 'message': message};
  }
}
