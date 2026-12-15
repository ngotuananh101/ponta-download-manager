import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:path/path.dart' as p;

import 'external_tool_process.dart';
import 'yt_dlp_cookies.dart';
import 'yt_dlp_progress.dart';

/// Starts a process. Injectable so tests can use a fake yt-dlp.
typedef ProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

class _RunningDownload {
  _RunningDownload({
    required this.downloadId,
    required this.controller,
    required this.outputTemplate,
    required this.outputDir,
    required this.reportFinishedOnStop,
  });

  final String downloadId;
  final StreamController<DownloadEvent> controller;
  final String outputTemplate;
  final String outputDir;
  final bool reportFinishedOnStop;
  final stopped = Completer<void>();
  Process? process;
  Timer? killTimer;

  void requestStop() {
    if (!stopped.isCompleted) stopped.complete();
    final active = process;
    if (active == null || killTimer != null) return;
    active.kill();
    killTimer = Timer(const Duration(seconds: 1), () {
      active.kill(ProcessSignal.sigkill);
    });
  }

  String? finalPath;
  String lastErrorLine = '';

  /// Temp cookies file for this run, deleted when the run reaches a
  /// terminal state (or on shutdown). Null when no cookie was given
  /// or the file could not be created.
  TempCookieFile? cookieFile;
  bool paused = false;
  bool cancelled = false;

  /// Folds the per-stream progress lines of this run into one
  /// monotonic download progress (see [YtDlpProgressTracker]). yt-dlp
  /// downloads a `<video>+bestaudio` pick as two passes that each print
  /// 0→100%, so the raw percent cannot be shown as-is.
  final progress = YtDlpProgressTracker();

  /// True when the engine is shutting down: the process is killed
  /// but no terminal event is emitted, so the record stays
  /// non-terminal and recovery resumes it on restart.
  bool shuttingDown = false;

  /// Completes when the run is fully cleaned up (removed from
  /// _running). pause/cancel await it so a following resume cannot
  /// trip over a run that is still being torn down.
  final done = Completer<void>();
}

/// Runs yt-dlp as a subprocess for one download, translating its
/// stdout into [DownloadEvent]s.
///
/// The process is started as:
/// `yt-dlp --ffmpeg-location <dir> --newline --print after_move:filepath -o <template> <url>`
/// `--newline` forces one progress line per update (parseable);
/// `--print after_move:filepath` reports the final file path, because
/// yt-dlp chooses the extension (mp4/mkv) itself.
///
/// Only the download's own stream is exposed; the engine merges it
/// into its event stream. Pause kills the process and keeps the
/// partial output; resume re-runs yt-dlp with the same template.
/// Cancel kills the process. Only the caller knows whether the
/// output directory is private and safe to clean up.
class YtDlpDownloader {
  YtDlpDownloader({
    required this.ytDlpPath,
    required this.ffmpegDir,
    this.jsRuntimes = const [],
    ProcessStarter? processStarter,
  }) : _processStarter = processStarter ?? Process.start;

  final String ytDlpPath;
  final String ffmpegDir;

  /// JavaScript runtimes (yt-dlp `--js-runtimes` values, e.g.
  /// `quickjs:/app/bin/qjs`, `node`, `bun`) enabled for both the probe
  /// and the download. YouTube only yields most formats when one of
  /// them can solve the player challenges.
  final List<String> jsRuntimes;
  final ProcessStarter _processStarter;

  /// The `--js-runtimes` flags for one run. Each value stays a single
  /// argument: the separator is `:`, so splitting would truncate a
  /// Windows path like `C:\app\bin\qjs`.
  List<String> get _jsRuntimeArgs => [
    for (final runtime in jsRuntimes) ...['--js-runtimes', runtime],
  ];

  final _running = <String, _RunningDownload>{};

  bool get isRunning => _running.isNotEmpty;

  /// Starts downloading [url]. [outputTemplate] is the yt-dlp `-o`
  /// template (e.g. `/dir/live.%(ext)s`). Returns the event stream
  /// for this download; it closes when the download reaches a
  /// terminal state (completed / failed / paused / cancelled). A run
  /// with cookies that fails at format selection is retried once
  /// without cookies (see [_run]). Set [reportFinishedOnStop] when the
  /// caller must publish a successfully staged file even if a stop
  /// arrived just after the process had finished. The caller owns the
  /// work directory and its cleanup.
  Stream<DownloadEvent> start({
    required String downloadId,
    required String url,
    required String outputTemplate,
    bool reportFinishedOnStop = false,
    bool directPlaylist = false,
    String? format,
    String? cookie,
    String? referrer,
  }) {
    if (_running.containsKey(downloadId)) {
      throw StateError('Download $downloadId is already running');
    }
    final controller = StreamController<DownloadEvent>.broadcast();
    final running = _RunningDownload(
      downloadId: downloadId,
      controller: controller,
      outputTemplate: outputTemplate,
      outputDir: p.absolute(p.dirname(outputTemplate).replaceAll('%%', '%')),
      reportFinishedOnStop: reportFinishedOnStop,
    );
    _running[downloadId] = running;
    unawaited(
      _run(
        running,
        url,
        directPlaylist: directPlaylist,
        format: format,
        cookie: directPlaylist ? null : cookie,
        referrer: directPlaylist ? null : referrer,
      ),
    );
    return controller.stream;
  }

  Future<void> _run(
    _RunningDownload running,
    String url, {
    required bool directPlaylist,
    String? format,
    String? cookie,
    String? referrer,
  }) async {
    if (cookie != null && cookie.trim().isNotEmpty) {
      // Best effort: a run without cookies still proceeds when the
      // temp file cannot be created.
      try {
        running.cookieFile = TempCookieFile.create(
          cookieHeader: cookie,
          url: Uri.parse(url),
        );
      } catch (_) {
        running.cookieFile = null;
      }
    }
    // A failed run with cookies is retried once without them (see
    // the failure path at the end of this loop). The loop body keeps
    // its old indentation so the diff stays reviewable; every path
    // inside returns except the retry, which requires attempt 0.
    String? firstError;
    for (var attempt = 0; ; attempt++) {
      final args = [
        '--ffmpeg-location',
        ffmpegDir,
        // Do not load local config that could add browser cookies or headers.
        if (directPlaylist) ...['--ignore-config', '--force-generic-extractor'],
        '--newline',
        ..._jsRuntimeArgs,
        '--print',
        'after_move:filepath',
        // Progress goes to stdout, but --print suppresses it unless
        // --progress is also given. Without it the UI sees no
        // progress at all (the row stays queued until it completes).
        '--progress',
        // The default `[download] NN% of ...` lines are per stream: a
        // `<video>+bestaudio` pick prints two full 0→100% passes, which
        // reads as the download restarting at 100%. The template names
        // the stream each update belongs to, and the plan print names
        // all the streams up front, so the run can be folded into one
        // monotonic progress (see _onStdout).
        '--progress-template',
        ytDlpProgressTemplate,
        '--print',
        ytDlpStreamPlanPrint,
        '-o',
        running.outputTemplate,
        if (format != null && format.isNotEmpty) ...['-f', format],
        if (running.cookieFile != null) ...[
          '--cookies',
          running.cookieFile!.file.path,
        ],
        if (referrer != null && referrer.trim().isNotEmpty) ...[
          '--referer',
          referrer,
        ],
        url,
      ];
      Process process;
      try {
        process = await _processStarter(ytDlpPath, args);
      } catch (e) {
        _fail(
          running,
          'yt-dlp-spawn-failed',
          directPlaylist
              ? 'Could not start yt-dlp.'
              : 'Could not start yt-dlp: $e',
        );
        return;
      }
      running.process = process;
      // A pause, cancel or shutdown can land while the process is still
      // spawning. At that moment [running.process] was null, so there was
      // nothing to kill and the intent was silently lost: the run then
      // continued to completion after the caller had already been told it
      // stopped. Now that the process exists, honour the intent; the
      // normal exit path below emits the matching event and completes
      // [running.done], which is what pause()/cancel() wait on.
      if (running.stopped.isCompleted) running.requestStop();
      // Wait for the output streams to drain, not just for exitCode:
      // exitCode can complete before the last stdout lines (including
      // the printed final path) have been delivered to the listener.
      final stdoutDone = Completer<void>();
      final stderrDone = Completer<void>();
      final stdoutLines = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      final stderrLines = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      final stdoutSub = stdoutLines.listen(
        (line) => _onStdout(running, line),
        onDone: stdoutDone.complete,
        onError: (Object _, StackTrace _) => stdoutDone.complete(),
        cancelOnError: true,
      );
      final stderrSub = stderrLines.listen(
        (line) {
          if (!directPlaylist && line.trim().isNotEmpty) {
            // Error lines reach the UI; never surface cookie material.
            running.lastErrorLine = scrubCookieMaterial(
              line.trim(),
              running.cookieFile?.file.path,
            );
          }
        },
        onDone: stderrDone.complete,
        onError: (Object _, StackTrace _) => stderrDone.complete(),
        cancelOnError: true,
      );
      final exitCode = await process.exitCode;
      running.killTimer?.cancel();
      running.killTimer = null;
      running.process = null;
      if (running.shuttingDown) {
        // Engine shutdown: close the stream without an event. The
        // record stays non-terminal so recovery resumes it.
        //
        // Unless the process already finished: exit 0 means the file
        // was transferred and yt-dlp only has to report it. Dropping
        // that leaves a finished download recorded as downloading, and
        // the next startup downloads it again from the beginning — the
        // "reaches 100% then starts over" symptom. A finished run is
        // reported like any other; nothing here needs shutting down.
        if (exitCode != 0) {
          await stdoutSub.cancel();
          await stderrSub.cancel();
          running.cookieFile?.delete();
          _running.remove(running.downloadId);
          unawaited(running.controller.close());
          running.done.complete();
          return;
        }
      }
      if (!running.paused && !running.cancelled && !running.shuttingDown) {
        // Normal exit: drain the output so the final printed path and
        // the last progress lines are not lost. After a pause/cancel
        // the process was killed and a child may hold the pipe open,
        // so the streams are not awaited there (those lines are not
        // needed for a paused/cancelled download). Same under
        // shutdown, where a grandchild may hold the pipe open forever:
        // the finished run is reported from the path on disk instead.
        await Future.any<void>([
          Future.wait([
            stdoutDone.future,
            stderrDone.future,
          ]).then<void>((_) {}),
          running.stopped.future,
        ]);
      }
      await stdoutSub.cancel();
      await stderrSub.cancel();
      if (running.reportFinishedOnStop &&
          exitCode == 0 &&
          (running.cancelled || running.paused)) {
        final path = _finishedPath(running);
        if (path != null) {
          _complete(running, path);
          return;
        }
      }
      if (running.cancelled) {
        _finish(
          running,
          DownloadEvent.stateChanged(
            downloadId: running.downloadId,
            status: DownloadStatus.cancelled,
          ),
        );
        return;
      }
      if (running.paused) {
        _finish(
          running,
          DownloadEvent.stateChanged(
            downloadId: running.downloadId,
            status: DownloadStatus.paused,
          ),
        );
        return;
      }
      if (exitCode == 0) {
        final filePath = _finishedPath(running);
        if (filePath == null) {
          _fail(
            running,
            'yt-dlp-no-output',
            'yt-dlp finished but produced no file',
          );
          return;
        }
        _complete(running, filePath);
        return;
      }
      if (directPlaylist) {
        _fail(
          running,
          'yt-dlp-failed',
          'Could not download this stream. The URL may have expired or require browser access.',
        );
        return;
      }
      final message = running.lastErrorLine.isNotEmpty
          ? running.lastErrorLine
          : 'yt-dlp exited with code $exitCode';
      // Format selection happens before any transfer, so a failure
      // here means nothing was downloaded yet: retrying without
      // cookies is safe. The original error is kept when the retry
      // fails too.
      if (attempt == 0 &&
          running.cookieFile != null &&
          message.contains('Requested format is not available')) {
        firstError = message;
        running.cookieFile?.delete();
        running.cookieFile = null;
        running.lastErrorLine = '';
        running.finalPath = null;
        continue;
      }
      _fail(running, 'yt-dlp-failed', firstError ?? message);
      return;
    } // for (attempt)
  }

  /// Probes [url] with `yt-dlp -J --no-playlist` and returns the video
  /// metadata and formats, or a `supported: false` result when no
  /// extractor matches or the probe fails. Never throws for a yt-dlp
  /// failure; those are reported in the result. The temp cookies file
  /// (when [cookie] is given) is deleted before this returns. A run
  /// with cookies that fails is retried once without them, so a bad
  /// cookie can never make a public video un-probeable.
  Future<YtDlpProbeResult> probe({
    required String url,
    String? cookie,
    String? referrer,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    TempCookieFile? cookieFile;
    if (cookie != null && cookie.trim().isNotEmpty) {
      try {
        cookieFile = TempCookieFile.create(
          cookieHeader: cookie,
          url: Uri.parse(url),
        );
      } catch (_) {
        // Best effort: probe without cookies when the temp file
        // cannot be created.
        cookieFile = null;
      }
    }
    try {
      final first = await _probeOnce(
        url: url,
        cookieFile: cookieFile,
        referrer: referrer,
        timeout: timeout,
      );
      // A failed run with cookies is retried once without them:
      // cookies must only ever add capability (login-walled videos),
      // never make a public video un-probeable. The original error is
      // kept when the retry fails too.
      if (cookieFile != null &&
          !first.supported &&
          first.errorCode != 'yt-dlp-unsupported' &&
          first.errorCode != 'yt-dlp-timeout') {
        final retry = await _probeOnce(
          url: url,
          referrer: referrer,
          timeout: timeout,
        );
        if (retry.supported) return retry;
      }
      return first;
    } finally {
      cookieFile?.delete();
    }
  }

  Future<YtDlpProbeResult> probePlaylist(String url) => _probeOnce(
    url: url,
    directPlaylist: true,
    timeout: const Duration(seconds: 20),
  );

  /// One `yt-dlp -J --no-playlist` run. Never throws for a yt-dlp
  /// failure; those are reported in the result. The temp cookies file
  /// (when [cookieFile] is given) is owned by the caller and deleted
  /// by it, so a retry can run without cookies afterwards.
  Future<YtDlpProbeResult> _probeOnce({
    required String url,
    TempCookieFile? cookieFile,
    String? referrer,
    bool directPlaylist = false,
    required Duration timeout,
  }) async {
    {
      // One attempt, in a block so the old body keeps its shape.
      final args = <String>[
        '-J',
        '--no-playlist',
        if (directPlaylist) ...['--ignore-config', '--force-generic-extractor'],
        ..._jsRuntimeArgs,
        if (cookieFile != null) ...['--cookies', cookieFile.file.path],
        if (referrer != null && referrer.trim().isNotEmpty) ...[
          '--referer',
          referrer,
        ],
        url,
      ];
      final ProcessResult process;
      try {
        process = await runExternalToolProcess(
          ytDlpPath,
          args,
          startProcess: _processStarter,
          timeout: timeout,
          stdoutEncoding: utf8,
          // Diagnostics are best effort and must not invalidate valid JSON.
          stderrEncoding: const Utf8Codec(allowMalformed: true),
        );
      } on TimeoutException {
        return const YtDlpProbeResult(
          supported: false,
          errorCode: 'yt-dlp-timeout',
          errorMessage: 'yt-dlp probe timed out',
        );
      } catch (e) {
        return YtDlpProbeResult(
          supported: false,
          errorCode: 'yt-dlp-probe-failed',
          errorMessage: scrubCookieMaterial(
            'Could not read yt-dlp output: $e',
            cookieFile?.file.path,
          ),
        );
      }
      final stderrLines = const LineSplitter()
          .convert(process.stderr as String)
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty);
      // Error lines reach the UI; never surface cookie material.
      final lastError = stderrLines.isEmpty
          ? 'yt-dlp exited with code ${process.exitCode}'
          : scrubCookieMaterial(stderrLines.last, cookieFile?.file.path);
      if (process.exitCode == 0) {
        final result = _probeResultFromJson(
          process.stdout as String,
          directPlaylist: directPlaylist,
        );
        if (result != null) {
          return result;
        }
        return const YtDlpProbeResult(
          supported: false,
          errorCode: 'yt-dlp-probe-failed',
          errorMessage: 'Could not parse yt-dlp output',
        );
      }
      if (stderrLines.any((line) => line.contains('Unsupported URL'))) {
        return YtDlpProbeResult(
          supported: false,
          errorCode: 'yt-dlp-unsupported',
          errorMessage: lastError,
        );
      }
      if (stderrLines.any(
        (line) =>
            line.contains('Video unavailable') ||
            line.contains('Private video'),
      )) {
        return YtDlpProbeResult(
          supported: false,
          errorCode: 'unavailable',
          errorMessage: lastError,
        );
      }
      return YtDlpProbeResult(
        supported: false,
        errorCode: 'yt-dlp-probe-failed',
        errorMessage: lastError,
      );
    }
  }

  /// Parses `yt-dlp -J` stdout into a probe result, or null when it
  /// is not a JSON object with at least one format.
  YtDlpProbeResult? _probeResultFromJson(
    String stdout, {
    required bool directPlaylist,
  }) {
    try {
      final decoded = jsonDecode(stdout);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final formats = <YtDlpFormat>[];
      final rawFormats = decoded['formats'];
      if (rawFormats is List) {
        for (final raw in rawFormats) {
          if (raw is Map<String, dynamic>) {
            // HLS variants can declare RESOLUTION without CODECS. Missing
            // codec is not the same as an explicit audio-only vcodec=none.
            final format = _formatFromJson(raw, directPlaylist: directPlaylist);
            if (format != null) {
              formats.add(format);
            }
          }
        }
      }
      if (formats.isEmpty) {
        return null;
      }
      final duration = decoded['duration'];
      return YtDlpProbeResult(
        supported: true,
        title: decoded['title'] as String?,
        thumbnail: decoded['thumbnail'] as String?,
        durationSeconds: duration is num ? duration.round() : null,
        formats: formats,
      );
    } catch (_) {
      return null;
    }
  }

  /// Maps one yt-dlp `-J` format object to [YtDlpFormat], or null
  /// when it has no format id. yt-dlp uses snake_case keys and
  /// numeric fields may be int or double.
  YtDlpFormat? _formatFromJson(
    Map<String, dynamic> json, {
    required bool directPlaylist,
  }) {
    final formatId = json['format_id'];
    if (formatId is! String || formatId.isEmpty) {
      return null;
    }
    int? asInt(dynamic value) => value is num ? value.toInt() : null;
    double? asDouble(dynamic value) => value is num ? value.toDouble() : null;
    return YtDlpFormat(
      formatId: formatId,
      ext: json['ext'] as String? ?? '',
      resolution: json['resolution'] as String?,
      width: asInt(json['width']),
      height: asInt(json['height']),
      filesize: asInt(json['filesize']),
      filesizeApprox: asInt(json['filesize_approx']),
      vcodec:
          json['vcodec'] as String? ?? (directPlaylist ? 'unknown' : 'none'),
      acodec: json['acodec'] as String? ?? 'none',
      fps: asDouble(json['fps']),
      note: json['format_note'] as String?,
    );
  }

  void _onStdout(_RunningDownload running, String line) {
    final update = parseYtDlpStreamProgress(line);
    if (update != null) {
      final progress = running.progress.update(update);
      running.controller.add(
        DownloadEvent.progress(
          downloadId: running.downloadId,
          downloadedBytes: progress.downloadedBytes,
          totalBytes: progress.totalBytes,
          bytesPerSecond: progress.bytesPerSecond,
        ),
      );
      return;
    }
    final plan = parseYtDlpStreamPlan(line);
    if (plan != null) {
      // The plan can print before or after the first progress line;
      // applying it either way makes every update count against the
      // whole run.
      running.progress.applyPlan(plan);
      return;
    }
    // Older yt-dlp builds (and a run where the template did not print)
    // still emit the classic line; it carries no stream id, so it is
    // folded in as the current stream.
    final classic = parseYtDlpProgress(line);
    if (classic != null) {
      final progress = running.progress.update(
        YtDlpStreamUpdate(
          formatId: '',
          finished: false,
          downloadedBytes: classic.downloadedBytes,
          totalBytes: classic.totalBytes,
          bytesPerSecond: classic.bytesPerSecond,
        ),
      );
      running.controller.add(
        DownloadEvent.progress(
          downloadId: running.downloadId,
          downloadedBytes: progress.downloadedBytes,
          totalBytes: progress.totalBytes,
          bytesPerSecond: progress.bytesPerSecond,
        ),
      );
      return;
    }
    // The `--print after_move:filepath` line is a bare absolute path
    // inside the output directory (not a `[xxx]` log line).
    final trimmed = line.trim();
    if (trimmed.isNotEmpty &&
        !trimmed.startsWith('[') &&
        p.isAbsolute(trimmed) &&
        p.isWithin(running.outputDir, trimmed) &&
        !trimmed.endsWith('.part')) {
      running.finalPath = trimmed;
    }
  }

  String? _finishedPath(_RunningDownload running) {
    final path = running.finalPath;
    if (path != null &&
        FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.file) {
      return path;
    }
    // Only the owner of a private directory can use a disk fallback
    // when stopping prevented the final stdout line from being read.
    return running.reportFinishedOnStop ? _stagedFinalPath(running) : null;
  }

  String? _stagedFinalPath(_RunningDownload running) {
    final stem = p.basename(running.outputTemplate).replaceAll('.%(ext)s', '');
    try {
      final outputs = Directory(running.outputDir)
          .listSync(followLinks: false)
          .whereType<File>()
          .where(
            (file) =>
                p.basenameWithoutExtension(file.path) == stem &&
                _outputExtensions.any(
                  (ext) => p.extension(file.path) == '.$ext',
                ),
          )
          .toList();
      return outputs.length == 1 ? outputs.single.path : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Extensions yt-dlp can write for the `-o <stem>.%(ext)s` template
  /// (default merge, no --remux/--recode).
  static const _outputExtensions = <String>{
    'mp4',
    'mkv',
    'webm',
    'mov',
    'm4v',
    'avi',
    '3gp',
    'flv',
    'wmv',
    'mp3',
    'm4a',
    'opus',
    'ogg',
    'oga',
    'wav',
    'flac',
    'aac',
    'mka',
    'ts',
    'm2ts',
  };

  void _complete(_RunningDownload running, String path) {
    _finish(
      running,
      DownloadEvent.completed(downloadId: running.downloadId, filePath: path),
    );
  }

  void _fail(_RunningDownload running, String code, String message) {
    _finish(
      running,
      DownloadEvent.failed(
        downloadId: running.downloadId,
        code: code,
        message: message,
      ),
    );
  }

  void _finish(_RunningDownload running, DownloadEvent event) {
    running.cookieFile?.delete();
    _running.remove(running.downloadId);
    running.controller.add(event);
    unawaited(running.controller.close());
    running.done.complete();
  }

  /// Kills the process, keeping the partial output (pause).
  /// Waits until the run is fully cleaned up, so a following resume
  /// cannot trip over a run that is still being torn down.
  Future<void> pause(String downloadId) async {
    final running = _running[downloadId];
    if (running == null) {
      return;
    }
    running.paused = true;
    await _stopAndWait(running);
  }

  /// Kills the process and waits until it has stopped. The caller may
  /// then clean up any work directory it owns.
  Future<void> cancel(String downloadId) async {
    final running = _running[downloadId];
    if (running == null) {
      return;
    }
    running.cancelled = true;
    await _stopAndWait(running);
  }

  Future<void> _stopAndWait(_RunningDownload running) async {
    running.requestStop();
    // Do not report success or let the caller remove the staging directory
    // while an unresponsive process might still be writing to it.
    await running.done.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        throw const DownloadError(
          'yt-dlp-stop-timeout',
          'yt-dlp did not stop in time',
        );
      },
    );
  }

  /// Kills all running processes without emitting a terminal event
  /// (engine shutdown). Their records stay non-terminal so recovery
  /// resumes them on restart.
  Future<void> shutdown() async {
    final runs = _running.values.toList();
    for (final running in runs) {
      running.shuttingDown = true;
      running.requestStop();
    }
    // Wait for every run to settle before returning. A run that has
    // already exited still has an outcome to report (see _run), and
    // the caller is about to drop the event subscriptions: returning
    // before that event is delivered loses a finished download. The
    // timeout only covers a process that ignores the kill signal —
    // the caller must be able to finish shutting down regardless.
    await Future.wait([
      for (final running in runs) running.done.future,
    ]).timeout(const Duration(seconds: 2), onTimeout: () => const []);
  }
}
