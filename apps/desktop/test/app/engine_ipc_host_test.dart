import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/app/engine_ipc_host.dart';

/// A controllable stand-in for a real engine.
class FakeEngine implements DownloadEngine {
  final _events = StreamController<DownloadEvent>.broadcast();
  final infos = <String, DownloadInfo>{};
  final calls = <String>[];
  var _counter = 0;

  @override
  Stream<DownloadEvent> get events => _events.stream;

  @override
  Future<DownloadInfo> createDownload(CreateDownloadRequest request) async {
    calls.add('create:${request.url}');
    final id = 'dl-${++_counter}';
    final info = DownloadInfo(
      id: id,
      url: request.url,
      fileName: request.destination.split('/').last,
      status: DownloadStatus.queued,
      totalBytes: 1000,
    );
    infos[id] = info;
    return info;
  }

  @override
  Future<List<DownloadInfo>> listDownloads() async => infos.values.toList();

  @override
  Future<void> pauseDownload(String downloadId) async {
    calls.add('pause:$downloadId');
  }

  @override
  Future<void> resumeDownload(String downloadId) async {
    calls.add('resume:$downloadId');
  }

  @override
  Future<void> cancelDownload(String downloadId) async {
    calls.add('cancel:$downloadId');
  }

  @override
  Future<void> retryDownload(String downloadId) async {
    calls.add('retry:$downloadId');
  }

  @override
  Future<void> deleteDownload(
    String downloadId, {
    bool deleteFile = false,
  }) async {
    calls.add('delete:$downloadId');
    infos.remove(downloadId);
  }

  @override
  Future<void> deleteFile(String downloadId) async {}

  @override
  Future<void> renameFile(String downloadId, String newFileName) async {}

  @override
  Future<void> moveFile(String downloadId, String directory) async {}

  @override
  Future<void> changeUrl(String downloadId, String url) async {}

  @override
  Future<void> addMirror(String downloadId, String url) async {}
  @override
  Future<void> addTag(String downloadId, String tag) async {}
  @override
  Future<void> removeTag(String downloadId, String tag) async {}

  @override
  Future<UpdateCheckResult> checkForUpdate(String downloadId) async =>
      const UpdateCheckResult(
        hasUpdate: false,
        inconclusive: false,
        newTotalBytes: 0,
      );

  @override
  Future<IntegrityResult> verifyFile(String downloadId) async =>
      const IntegrityResult.ok(bytes: 0);

  @override
  Future<void> setPriority(String downloadId, int priority) async {}

  @override
  Future<void> setGlobalBandwidthLimit(int? bytesPerSecond) async {}

  @override
  Future<void> setDownloadBandwidthLimit(
    String downloadId,
    int? bytesPerSecond,
  ) async {}

  @override
  Future<List<DownloadSegment>> getSegments(String downloadId) async => [];

  @override
  Future<ProbeResult> probeUrl(String url) async =>
      ProbeResult(url: url, fileName: 'f.bin', totalBytes: 1000);
  @override
  Future<YtDlpProbeResult> probeYtDlp(
    String url, {
    String? cookie,
    String? referrer,
  }) {
    throw UnimplementedError();
  }
}

void main() {
  test('a pinned IPC client cannot replay an offer after desktop restart', () async {
    final temp = await Directory.systemTemp.createTemp('pdm-torrent-ipc-');
    addTearDown(() => temp.delete(recursive: true));
    final socketPath = '${temp.path}/engine.sock';
    final engine = FakeEngine();
    var first = 0;
    var second = 0;
    final host = await EngineIpcHost.start(engine: engine, socketPath: socketPath,
      offerTorrent: (_, _) async { first++; });
    addTearDown(host.close);
    final client = await IpcClient.connect(
      channelFactory: () => UnixSocketTransport(socketPath: socketPath).connect(),
      token: await File('$socketPath.token').readAsString(),
    );
    addTearDown(client.close);
    final params = {
      'id': 't1:1797552000000:0123456789abcdef0123456789abcdef',
      'magnet': 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
    };
    expect(await client.request('torrent.offer', params), {'accepted': true});
    await client.reconnect();
    expect(await client.request('torrent.offer', params), {'accepted': true});
    expect(first, 2);
    await host.close();
    final restarted = await EngineIpcHost.start(engine: engine, socketPath: socketPath,
      offerTorrent: (_, _) async { second++; });
    addTearDown(restarted.close);
    await expectLater(client.reconnect(), throwsA(isA<DownloadError>()
      .having((e) => e.code, 'code', IpcErrorCode.unauthorized)));
    expect(second, 0);
    expect(engine.calls, isEmpty);
  });

  test('the app-hosted IPC server answers a real client', () async {
    final temp = await Directory.systemTemp.createTemp('pdm-ipc-host-');
    addTearDown(() => temp.delete(recursive: true));
    final socketPath = '${temp.path}/engine.sock';
    final engine = FakeEngine();

    final host = await EngineIpcHost.start(
      engine: engine,
      socketPath: socketPath,
    );
    addTearDown(host.close);

    // The token file exists next to the socket, and the socket is bound.
    final tokenFile = File('$socketPath.token');
    expect(await tokenFile.exists(), isTrue);
    expect(await File(socketPath).exists(), isTrue);
    final token = await tokenFile.readAsString();
    expect(token, isNotEmpty);

    final client = await IpcClient.connect(
      channelFactory: () =>
          UnixSocketTransport(socketPath: socketPath).connect(),
      token: token,
    );
    addTearDown(client.close);

    final info = await client.createDownload(
      CreateDownloadRequest(
        url: 'http://127.0.0.1:9/f.bin',
        destination: '/tmp/f.bin',
      ),
    );
    expect(info.id, 'dl-1');
    expect(engine.calls, ['create:http://127.0.0.1:9/f.bin']);
    expect((await client.listDownloads()).single.id, 'dl-1');
  });

  test('close removes the socket and the token file', () async {
    final temp = await Directory.systemTemp.createTemp('pdm-ipc-host-');
    addTearDown(() => temp.delete(recursive: true));
    final socketPath = '${temp.path}/nested/engine.sock';
    final host = await EngineIpcHost.start(
      engine: FakeEngine(),
      socketPath: socketPath,
    );
    // The token write creates the socket's parent dir (the regression
    // from the extension part: serve crashed on a first run when the
    // dir did not exist yet).
    expect(await File('$socketPath.token').exists(), isTrue);
    await host.close();
    expect(await File(socketPath).exists(), isFalse);
    expect(await File('$socketPath.token').exists(), isFalse);
  });

  test(
    'start on Windows binds loopback TCP and writes the port file',
    () async {
      final temp = await Directory.systemTemp.createTemp('pdm-ipc-host-');
      addTearDown(() => temp.delete(recursive: true));
      final socketPath = '${temp.path}/engine.sock';
      final engine = FakeEngine();

      final host = await EngineIpcHost.start(
        engine: engine,
        socketPath: socketPath,
        isWindows: true,
      );
      addTearDown(host.close);

      // No Unix socket file on Windows: the port file is the endpoint.
      expect(await File(socketPath).exists(), isFalse);
      final portFile = File('$socketPath.port');
      expect(await portFile.exists(), isTrue);
      final port = int.tryParse(await portFile.readAsString());
      expect(port, isNotNull);
      expect(port, greaterThan(0));
      final token = await File('$socketPath.token').readAsString();
      expect(token, isNotEmpty);

      final client = await IpcClient.connect(
        channelFactory: () =>
            connectIpcChannel(socketPath: socketPath, isWindows: true),
        token: token,
      );
      addTearDown(client.close);

      final info = await client.createDownload(
        CreateDownloadRequest(
          url: 'http://127.0.0.1:9/f.bin',
          destination: '/tmp/f.bin',
        ),
      );
      expect(info.id, 'dl-1');
    },
  );

  test('close on Windows removes the port file and the token file', () async {
    final temp = await Directory.systemTemp.createTemp('pdm-ipc-host-');
    addTearDown(() => temp.delete(recursive: true));
    final socketPath = '${temp.path}/engine.sock';
    final host = await EngineIpcHost.start(
      engine: FakeEngine(),
      socketPath: socketPath,
      isWindows: true,
    );
    expect(await File('$socketPath.port').exists(), isTrue);
    await host.close();
    expect(await File('$socketPath.port').exists(), isFalse);
    expect(await File('$socketPath.token').exists(), isFalse);
  });
}
