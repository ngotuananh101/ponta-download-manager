import 'dart:async';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_external/download_external.dart';
import 'package:path/path.dart' as p;
import 'package:pdm_engine/pdm_engine.dart';
import 'package:test/test.dart';

void main() {
  final enabled = Platform.environment['PDM_NETWORK_PLAYLIST_SMOKE'] == '1';
  test(
    'packaged tools publish playable extensionless HLS and DASH media',
    () async {
      String binary(String variable) {
        final path = Platform.environment[variable];
        if (path == null || !p.isAbsolute(path) || !File(path).existsSync()) {
          fail(
            '$variable must point to a test binary in the isolated container.',
          );
        }
        return path;
      }

      final ytDlp = binary('PDM_TEST_YT_DLP');
      final ffmpeg = binary('PDM_TEST_FFMPEG');
      final temp = await Directory.systemTemp.createTemp('pdm-stream-smoke-');
      addTearDown(() => temp.delete(recursive: true));
      final fixtures = Directory(p.join(temp.path, 'fixtures'))..createSync();
      final hls = Directory(p.join(fixtures.path, 'hls'))..createSync();
      final dash = Directory(p.join(fixtures.path, 'dash'))..createSync();
      final output = Directory(p.join(temp.path, 'output'))..createSync();

      Future<void> runTool(String tool, List<String> args) async {
        final result = await Process.run(
          tool,
          args,
        ).timeout(const Duration(seconds: 20));
        expect(
          result.exitCode,
          0,
          reason: '${p.basename(tool)}: ${result.stderr}',
        );
      }

      final clip = p.join(temp.path, 'pattern.mp4');
      await runTool(ffmpeg, [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=160x90:rate=24',
        '-f',
        'lavfi',
        '-i',
        'anullsrc=r=44100:cl=stereo',
        '-t',
        '2',
        '-c:v',
        'libx264',
        '-g',
        '24',
        '-c:a',
        'aac',
        clip,
      ]);
      await runTool(ffmpeg, [
        '-v',
        'error',
        '-i',
        clip,
        '-c',
        'copy',
        '-f',
        'hls',
        '-hls_time',
        '1',
        '-hls_playlist_type',
        'vod',
        p.join(hls.path, 'index.m3u8'),
      ]);
      await runTool(ffmpeg, [
        '-v',
        'error',
        '-i',
        clip,
        '-c',
        'copy',
        '-f',
        'dash',
        '-seg_duration',
        '1',
        p.join(dash.path, 'index.mpd'),
      ]);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final path = request.uri.path;
        if (path == '/forbidden') {
          request.response.statusCode = HttpStatus.forbidden;
          await request.response.close();
          return;
        }
        final name = p.posix.basename(path);
        final directory = path.startsWith('/hls/')
            ? hls
            : path.startsWith('/dash/')
            ? dash
            : null;
        final manifest = name == 'manifest';
        final file = directory == null
            ? null
            : File(
                p.join(
                  directory.path,
                  manifest
                      ? (directory == hls ? 'index.m3u8' : 'index.mpd')
                      : name,
                ),
              );
        if (file == null || name == '..' || !file.existsSync()) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        if (manifest) {
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            directory == hls
                ? 'application/vnd.apple.mpegurl'
                : 'application/dash+xml',
          );
        }
        request.response.contentLength = file.lengthSync();
        await request.response.addStream(file.openRead());
        await request.response.close();
      });

      final engine = PdmEngine.open(
        config: EngineConfig(downloadDirectory: output.path),
        databasePath: p.join(temp.path, 'downloads.db'),
        ytDlpDownloader: YtDlpDownloader(
          ytDlpPath: ytDlp,
          ffmpegDir: p.dirname(ffmpeg),
        ),
      );
      addTearDown(engine.dispose);
      final base = 'http://127.0.0.1:${server.port}';
      for (final kind in StreamKind.values) {
        final stem = '${kind.name}-output';
        final occupied = File(p.join(output.path, '$stem.mp4'))
          ..writeAsStringSync('keep');
        final terminal = engine.events
            .where((e) => e is DownloadCompleted || e is DownloadFailed)
            .first
            .timeout(const Duration(seconds: 30));
        final job = await engine.createDownload(
          CreateDownloadRequest(
            url: '$base/${kind.name}/manifest',
            destination: p.join(output.path, stem),
            streamKind: kind,
            conflictPolicy: FileConflictPolicy.rename,
          ),
        );
        expect(job.id, startsWith('yt-'));
        final done = await terminal;
        expect(done, isA<DownloadCompleted>());
        final file = File((done as DownloadCompleted).filePath);
        expect(file.lengthSync(), greaterThan(0));
        expect(p.extension(file.path), isNot(anyOf('.m3u8', '.mpd', '')));
        expect(occupied.readAsStringSync(), 'keep');
        await runTool(ffmpeg, [
          '-v',
          'error',
          '-i',
          file.path,
          '-frames:v',
          '1',
          '-f',
          'null',
          '-',
        ]);
      }

      final failed = engine.events
          .where((e) => e is DownloadFailed)
          .cast<DownloadFailed>()
          .first
          .timeout(const Duration(seconds: 30));
      await engine.createDownload(
        CreateDownloadRequest(
          url: '$base/forbidden?sig=secret-sentinel',
          destination: p.join(output.path, 'forbidden'),
          streamKind: StreamKind.hls,
        ),
      );
      expect((await failed).message, isNot(contains('secret-sentinel')));
      expect(
        output.listSync().where(
          (file) => p.basename(file.path).startsWith('forbidden'),
        ),
        isEmpty,
      );
    },
    skip: enabled
        ? false
        : 'Requires the opt-in isolated packaged-tools fixture.',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
