import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:download_integrity/download_integrity.dart';
import 'package:download_core/download_core.dart';
import 'package:download_external/download_external.dart';
import 'package:download_limiter/download_limiter.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:download_scheduler/download_scheduler.dart';
import 'package:download_storage/download_storage.dart';
import 'package:download_transport/download_transport.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'engine_config.dart';
import 'file_naming.dart';
import 'torrent/dtorrent_backend.dart';
import 'torrent/torrent_backend.dart';
import 'torrent/torrent_jobs.dart';

final _log = Logger('PdmEngine');

/// Default database path: `$XDG_DATA_HOME/pdm/pdm.db` (Linux),
/// `~/.local/share/pdm/pdm.db` when XDG is unset, and
/// `%LOCALAPPDATA%\pdm\pdm.db` on Windows.
String defaultDatabasePath() {
  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final base =
        localAppData ??
        p.join(Platform.environment['USERPROFILE'] ?? '.', 'AppData', 'Local');
    return p.join(base, 'pdm', 'pdm.db');
  }
  final xdg = Platform.environment['XDG_DATA_HOME'];
  final base =
      xdg ?? p.join(Platform.environment['HOME'] ?? '.', '.local', 'share');
  return p.join(base, 'pdm', 'pdm.db');
}

/// Browser headers captured for one download at creation, with the
/// origin they were captured for.
typedef _RequestHeaders = ({String? cookie, String? referrer, String origin});

/// Cache key for a yt-dlp probe: the URL plus whether cookies were
/// supplied, so a login-state change re-probes instead of reusing a
/// result from the other state.
typedef _ProbeCacheKey = ({String url, bool hasCookies});

/// One cached probe result with its probe time (10 minute TTL).
class _CachedProbe {
  _CachedProbe(this.result, this.probedAt);

  final YtDlpProbeResult result;
  final DateTime probedAt;
}

/// The standalone download engine: the §16 DownloadEngine backed by
/// the scheduler, the SQLite checkpoint store and the bandwidth
/// limiter. Created with [PdmEngine.open]; shut down with [dispose].
class PdmEngine
    implements DownloadEngine, DownloadHandoffEngine, StreamProbeEngine, TorrentEngine {
  PdmEngine._({
    required EngineConfig config,
    required DownloadStore store,
    required DatabaseOwnership? databaseOwnership,
    required DownloadScheduler scheduler,
    required CheckpointWriter writer,
    required BandwidthLimiter limiter,
    required DownloadTransport transport,
    ExternalTools? externalTools,
    Future<ExternalTools> Function()? resolveExternalTools,
    YtDlpDownloader? ytDlpDownloader,
  }) : _config = config,
       _store = store,
       _databaseOwnership = databaseOwnership,
       _scheduler = scheduler,
       _writer = writer,
       _limiter = limiter,
       _transport = transport,
       _externalTools = externalTools,
       _resolveExternalTools = resolveExternalTools ?? ExternalTools.resolve,
       _ytDlp = ytDlpDownloader;

  factory PdmEngine.open({
    EngineConfig config = const EngineConfig(),
    String? databasePath,
    BandwidthLimiter? limiter,
    ExternalTools? externalTools,
    Future<ExternalTools> Function()? resolveExternalTools,
    YtDlpDownloader? ytDlpDownloader,
    TorrentBackend? torrentBackend,
  }) {
    final dbPath = databasePath ?? defaultDatabasePath();
    final ownership = dbPath == ':memory:'
        ? null
        : DatabaseOwnership.acquire(dbPath);
    try {
      return _openOwned(
        config: config,
        databaseOwnership: ownership,
        limiter: limiter,
        externalTools: externalTools,
        resolveExternalTools: resolveExternalTools,
        ytDlpDownloader: ytDlpDownloader,
        torrentBackend: torrentBackend,
      );
    } catch (_) {
      ownership?.close();
      rethrow;
    }
  }

  static PdmEngine _openOwned({
    required EngineConfig config,
    required DatabaseOwnership? databaseOwnership,
    BandwidthLimiter? limiter,
    ExternalTools? externalTools,
    Future<ExternalTools> Function()? resolveExternalTools,
    YtDlpDownloader? ytDlpDownloader,
    TorrentBackend? torrentBackend,
  }) {
    final store = databaseOwnership == null
        ? DownloadStore.inMemory()
        : DownloadStore.open(databaseOwnership.databasePath);
    final bandwidthLimiter = limiter ?? BandwidthLimiter();
    late final PdmEngine engine;
    final scheduler = DownloadScheduler(
      maxConcurrent: config.maxConcurrentDownloads,
      limiter: bandwidthLimiter,
      taskFactory: (job) => engine._taskFactory(job),
    );
    final writer = CheckpointWriter(store);
    engine = PdmEngine._(
      config: config,
      store: store,
      databaseOwnership: databaseOwnership,
      scheduler: scheduler,
      writer: writer,
      limiter: bandwidthLimiter,
      transport: HttpTransport(),
      externalTools: externalTools,
      resolveExternalTools: resolveExternalTools,
      ytDlpDownloader: ytDlpDownloader,
    );
    engine._schedulerSub = engine._scheduler.events.listen(
      engine._onSchedulerEvent,
    );
    if (config.enableTorrents && supportsTorrents) {
      engine._torrents = TorrentJobs(
        store, torrentBackend ?? DTorrentBackend(), engine._infoFromRecord, engine._events.add,
      );
    }
    engine._recover();
    engine._torrents?.recover();
    return engine;
  }

  EngineConfig get config => _config;
  late EngineConfig _config;

  /// Torrent staging requires descriptor-relative directory operations.
  static bool get supportsTorrents => Platform.isLinux && Abi.current() == Abi.linuxX64;

  TorrentJobs? _torrents;

  TorrentJobs get _torrentJobs {
    _throwIfDisposed();
    return _torrents ?? (throw const DownloadError(
      'torrent-disabled', 'Torrent downloads are not enabled in this engine.',
    ));
  }

  @override
  Future<TorrentDraft> prepareMagnet(String magnet, {required Future<void> cancelled}) async =>
      _torrentJobs.prepareMagnet(magnet, cancelled: cancelled);

  @override
  Future<TorrentDraft> prepareTorrentFile(Uint8List bytes) async =>
      _torrentJobs.prepareTorrentFile(bytes);

  @override
  Future<void> discardTorrentDraft(String draftId) async => _torrentJobs.discardDraft(draftId);

  @override
  Future<DownloadInfo> createTorrent({required String draftId, required Set<int> selected,
      required String directory}) async =>
      _torrentJobs.create(draftId: draftId, selected: selected, directory: directory);

  @override
  Future<void> retryTorrentPublication(String id, {required String directory, required String name}) async {
    final jobs = _torrentJobs;
    if (!_isTorrent(id)) throw const DownloadError('torrent-not-found', 'Torrent download not found.');
    await jobs.retry(id, directory: directory, name: name);
  }

  /// Applies defaults without recreating the engine or interrupting transfers.
  /// Existing records retain their destination and connection count.
  void updateConfig(EngineConfig value) {
    _throwIfDisposed();
    if (value.enableTorrents != _config.enableTorrents) {
      throw ArgumentError('Torrent activation can only change when opening the engine');
    }
    if (value.maxConcurrentDownloads < 1 ||
        value.maxConnectionsPerDownload < 1 ||
        value.downloadDirectory.trim().isEmpty) {
      throw ArgumentError(
        'Engine defaults require positive limits and a directory',
      );
    }
    _scheduler.setMaxConcurrent(value.maxConcurrentDownloads);
    _config = value;
  }

  final DownloadStore _store;
  final DatabaseOwnership? _databaseOwnership;
  final DownloadScheduler _scheduler;
  final CheckpointWriter _writer;
  final BandwidthLimiter _limiter;
  final DownloadTransport _transport;
  var _disposed = false;

  /// True from the moment [dispose] closes the store. Separate from
  /// [_disposed]: shutdown starts long before the store closes, and
  /// the yt-dlp events that land in that window still have a row to
  /// settle (a run reporting completion has its file on disk).
  var _storeClosed = false;

  /// Lazily resolved external tools (injected in tests).
  ExternalTools? _externalTools;

  /// How the tools are resolved when they were not injected.
  final Future<ExternalTools> Function() _resolveExternalTools;

  /// Lazily created yt-dlp downloader (injected in tests).
  YtDlpDownloader? _ytDlp;

  /// Merged event stream: scheduler events plus yt-dlp events.
  final _events = StreamController<DownloadEvent>.broadcast();
  StreamSubscription<DownloadEvent>? _schedulerSub;
  final _ytDlpSubs = <String, StreamSubscription<DownloadEvent>>{};
  // A row may be gone while its last completion is still being delivered.
  // True means the user also asked to discard the produced file.
  final _ytDlpDeleting = <String, bool>{};
  final _toolsBusyEvents = StreamController<bool>.broadcast();
  var _externalOperations = 0;
  var _toolsMaintenance = false;

  bool get isExternalToolsBusy =>
      _toolsMaintenance ||
      _externalOperations > 0 ||
      _ytDlpSubs.isNotEmpty ||
      (_ytDlp?.isRunning ?? false);

  Stream<bool> get externalToolsBusyChanges => Stream<bool>.multi((sink) {
    final subscription = _toolsBusyEvents.stream.listen(
      sink.add,
      onError: sink.addError,
      onDone: sink.close,
    );
    sink.add(isExternalToolsBusy);
    sink.onCancel = subscription.cancel;
  });

  void _notifyToolsBusy() {
    if (!_toolsBusyEvents.isClosed) _toolsBusyEvents.add(isExternalToolsBusy);
  }

  Future<T> _withExternalOperation<T>(Future<T> Function() action) async {
    _throwIfDisposed();
    if (_toolsMaintenance) {
      throw const DownloadError(
        'external-tools-updating',
        'External tools are being updated. Try again after the update finishes.',
      );
    }
    _externalOperations++;
    _notifyToolsBusy();
    try {
      return await action();
    } finally {
      _externalOperations--;
      _notifyToolsBusy();
    }
  }

  /// The scoped refresh capability is valid only while this action owns the
  /// maintenance gate. No await separates the busy check from acquisition.
  Future<T> withExternalToolsMaintenance<T>(
    Future<T> Function(Future<void> Function() refresh) action,
  ) async {
    _throwIfDisposed();
    if (isExternalToolsBusy) throw StateError('External tools are busy');
    _toolsMaintenance = true;
    _notifyToolsBusy();
    var ownsGate = true;
    try {
      return await action(() async {
        if (!ownsGate || _disposed) throw StateError('Maintenance has ended');
        await _refreshExternalTools();
      });
    } finally {
      ownsGate = false;
      _toolsMaintenance = false;
      _notifyToolsBusy();
    }
  }

  Future<void> refreshExternalTools() =>
      withExternalToolsMaintenance((refresh) => refresh());

  Future<void> _refreshExternalTools() async {
    await _ytDlp?.shutdown();
    _externalTools = null;
    _ytDlpResolution = null;
    _ytDlp = null;
    _probeCache.clear();
  }

  /// Monotonic per-download sequence of yt-dlp intents (pause, resume,
  /// cancel, retry, delete, startup recovery).
  ///
  /// Every action bumps it synchronously before its first await, and a
  /// start-like action re-reads it after each await. That is what makes
  /// the later user action win: a resume or retry still resolving the
  /// tools when a cancel, pause, delete or another start is issued sees
  /// a newer sequence and aborts before it deletes an output or spawns
  /// a process. The sequence is not derived from the stored status: a
  /// retry of an already-cancelled row is legitimate, and a cancel of a
  /// completed row changes no status but must still stop a retry that
  /// began before it.
  final _intentSeq = <String, int>{};

  /// Counter for yt-dlp download ids (`yt-N`), a separate id space
  /// from the scheduler's `dl-N` so the two can never collide.
  var _ytCounter = 0;

  /// Which mirror a download is currently trying (-1 = the primary
  /// URL, 0..n-1 = the mirrors in record order). In-memory only: a
  /// restart always begins from the primary again.
  final _mirrorIndex = <String, int>{};

  /// Browser headers captured for one download at creation, keyed by
  /// download id. In-memory only: never written to the store, dropped
  /// on cancel/delete/dispose, and gone after a restart by design.
  final _requestHeaders = <String, _RequestHeaders>{};

  /// Chosen yt-dlp format id per download, keyed by download id.
  /// In-memory only, like [_requestHeaders]: dropped on cancel/delete/
  /// dispose, and gone after a restart (a resumed download then falls
  /// back to yt-dlp's default format selection).
  final _ytDlpFormats = <String, String>{};

  /// Probe results per URL and cookie state, 10 minute TTL. Probing
  /// spawns a yt-dlp process, so reopening the popup reuses the last
  /// probe instead of running yt-dlp again.
  final _probeCache = <_ProbeCacheKey, _CachedProbe>{};

  /// Headers stored for [downloadId] when [url] has the same origin
  /// they were captured for; null otherwise (unknown id, or another
  /// origin). A retry or failover re-sends a session cookie only to
  /// the origin it came from, never to a mirror or a changed URL.
  _RequestHeaders? _headersFor(String downloadId, String url) {
    final stored = _requestHeaders[downloadId];
    if (stored == null) return null;
    if (Uri.parse(url).origin != stored.origin) return null;
    return stored;
  }

  @override
  Stream<DownloadEvent> get events => _events.stream;

  /// Number of yt-dlp event subscriptions currently held. Test-only
  /// seam: the subscriptions are pruned when their download reaches
  /// a terminal event, and this count is how the tests observe that.
  int get ytDlpSubscriptionCount => _ytDlpSubs.length;

  /// True for HLS (.m3u8) and DASH (.mpd) playlist URLs, which the
  /// native segment downloader cannot handle (it would save the
  /// playlist file itself). These go to the yt-dlp downloader.
  bool _isStreamingPlaylist(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.m3u8') || path.endsWith('.mpd');
  }

  bool _usesYtDlp(CreateDownloadRequest request) =>
      request.streamKind != null ||
      _isStreamingPlaylist(request.url) ||
      request.ytDlpFormat != null;

  /// True for downloads the yt-dlp branch owns: streaming playlists,
  /// or any download created with a chosen yt-dlp format. The `yt-`
  /// id prefix is the persisted marker — the yt-dlp branch always
  /// creates `yt-N` ids while the scheduler creates `dl-N` — so this
  /// also holds after a restart, when the in-memory format map is gone.
  bool _isYtDlpDownload(DownloadRecord record) =>
      record.streamKind != null ||
      _isStreamingPlaylist(record.url) ||
      record.id.startsWith('yt-');

  /// True when the download reached an end state of its own, so no
  /// user action may move it again (pause/cancel/resume are no-ops).
  static bool _isTerminalStatus(DownloadStatus status) =>
      status == DownloadStatus.completed ||
      status == DownloadStatus.failed ||
      status == DownloadStatus.cancelled;

  /// Advances the yt-dlp id counter past [id] (e.g. 'yt-7'), so a
  /// later generated id never collides with one already in the store.
  void _reserveYtId(String id) {
    final match = RegExp(r'^yt-(\d+)$').firstMatch(id);
    if (match != null) {
      final n = int.parse(match.group(1)!);
      if (n >= _ytCounter) {
        _ytCounter = n + 1;
      }
    }
  }

  /// The yt-dlp downloader, resolved lazily (tools are only needed
  /// when a playlist URL is added). Returns null when ffmpeg or
  /// yt-dlp is missing.
  ///
  /// Concurrent callers share one resolution. Two playlist downloads
  /// added before the tools resolve each used to build their own
  /// downloader, and the second became the one the engine holds: the
  /// first run was then invisible to pause, cancel and dispose, which
  /// kept transferring after the UI said cancelled.
  Future<YtDlpDownloader?> _ytDlpDownloader() {
    return _ytDlpResolution ??= _resolveYtDlpDownloader();
  }

  Future<YtDlpDownloader?>? _ytDlpResolution;

  Future<YtDlpDownloader?> _resolveYtDlpDownloader() async {
    if (_ytDlp != null) {
      return _ytDlp;
    }
    final tools = _externalTools ?? await _resolveExternalTools();
    _externalTools = tools;
    if (!tools.available) {
      return null;
    }
    _ytDlp ??= YtDlpDownloader(
      ytDlpPath: tools.ytDlpPath!,
      ffmpegDir: p.dirname(tools.ffmpegPath!),
      jsRuntimes: tools.ytDlpJsRuntimeArgs,
    );
    return _ytDlp;
  }

  /// Each media download writes into a private work directory on the
  /// destination filesystem. The stored path survives pause and restart.
  DownloadRecord _withYtDlpWorkDirectory(DownloadRecord record) {
    if (_hasYtDlpWorkDirectory(record)) {
      final type = FileSystemEntity.typeSync(
        record.partialPath,
        followLinks: false,
      );
      if (type == FileSystemEntityType.directory) return record;
      if (type != FileSystemEntityType.notFound) {
        throw const DownloadError(
          'yt-dlp-work-dir',
          'Media work path is not a directory',
        );
      }
    }
    final parent = Directory(p.normalize(p.absolute(record.directory)))
      ..createSync(recursive: true);
    final work = parent.createTempSync('.pdm-media-');
    final next = record.copyWith(partialPath: work.path);
    _store.upsertDownload(next);
    return next;
  }

  bool _hasYtDlpWorkDirectory(DownloadRecord record) =>
      record.hasOwnedPartialPath &&
      p.basename(record.partialPath).startsWith('.pdm-media-') &&
      p.equals(
        p.dirname(record.partialPath),
        p.normalize(p.absolute(record.directory)),
      );

  void _deleteYtDlpWorkDirectory(DownloadRecord record) {
    if (!_hasYtDlpWorkDirectory(record)) return;
    final path = record.partialPath;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.directory) {
        Directory(path).deleteSync(recursive: true);
      }
    } on FileSystemException catch (e) {
      _log.warning(
        'Could not remove the media work directory for ${record.id}',
        e,
      );
    }
  }

  /// Caps a probe result at the best 30 formats (best first), so the
  /// IPC line stays far under the 1 MiB cap and the popup stays usable.
  YtDlpProbeResult _trimProbeResult(YtDlpProbeResult result) {
    if (result.formats.length <= 30) {
      return result;
    }
    final sorted = [...result.formats]..sort(_compareFormats);
    return result.copyWith(formats: sorted.take(30).toList());
  }

  /// Best first: taller, then larger, then by format id for stability.
  int _compareFormats(YtDlpFormat a, YtDlpFormat b) {
    final height = (b.height ?? 0).compareTo(a.height ?? 0);
    if (height != 0) return height;
    final size = _formatSize(b).compareTo(_formatSize(a));
    if (size != 0) return size;
    return a.formatId.compareTo(b.formatId);
  }

  int _formatSize(YtDlpFormat format) =>
      format.filesize ?? format.filesizeApprox ?? 0;

  /// The yt-dlp `-f` argument for [record]: the chosen format id, with
  /// `+bestaudio` appended for video-only picks (the cached probe says
  /// which formats carry audio). Without a cached probe the id is
  /// passed verbatim. Null when no format was chosen, so yt-dlp picks
  /// its default format.
  String? _formatArgFor(DownloadRecord record) {
    if (record.streamKind != null) {
      final height = record.streamHeight;
      return height == null ? null : streamSelector(height);
    }
    final formatId = _ytDlpFormats[record.id];
    if (formatId == null) return null;
    final cookie = _headersFor(record.id, record.url)?.cookie;
    final key = (
      url: record.url,
      hasCookies: cookie != null && cookie.trim().isNotEmpty,
    );
    final cached = _probeCache[key];
    YtDlpFormat? format;
    if (cached != null) {
      for (final candidate in cached.result.formats) {
        if (candidate.formatId == formatId) {
          format = candidate;
          break;
        }
      }
    }
    if (format == null) return formatId;
    if (format.vcodec != 'none' && format.acodec == 'none') {
      return '$formatId+bestaudio';
    }
    return formatId;
  }

  /// Starts a yt-dlp download for [record] and wires its events into
  /// the engine event stream and the store.
  ///
  /// A record that already has a live run is not started again: the
  /// second process would write the same output file and restart the
  /// transfer from the beginning, which the user sees as a download
  /// that reaches 100% and then downloads again. The downloader
  /// refuses the duplicate id anyway, so this keeps the call a no-op
  /// instead of an unhandled error.
  void _startYtDlp(DownloadRecord record, YtDlpDownloader downloader) {
    if (_disposed) {
      // Every start path awaits before it gets here (the tools, the
      // run teardown). Once the engine shut down, the downloader was
      // shut down with it: a process spawned now would belong to
      // nothing and outlive the app.
      return;
    }
    if (_ytDlpSubs.containsKey(record.id)) {
      return;
    }
    final headers = _headersFor(record.id, record.url);
    try {
      final staged = _withYtDlpWorkDirectory(record);
      // Use a fixed basename so yt-dlp never interprets a user file
      // name as an output-template expression.
      final template = p.join(
        staged.partialPath.replaceAll('%', '%%'),
        'media.%(ext)s',
      );
      final sub = downloader
          .start(
            downloadId: staged.id,
            url: staged.url,
            outputTemplate: template,
            reportFinishedOnStop: true,
            directPlaylist: staged.streamKind != null,
            format: _formatArgFor(staged),
            cookie: headers?.cookie,
            referrer: headers?.referrer,
          )
          .listen(
            (event) => _onYtDlpEvent(staged, event),
            onDone: () {
              // Shutdown can stop the process without emitting a terminal event.
              if (_ytDlpDeleting.containsKey(staged.id)) {
                _finishYtDlpDelete(staged);
              }
            },
          );
      _ytDlpSubs[staged.id] = sub;
      _notifyToolsBusy();
    } on FileSystemException catch (e) {
      _onYtDlpEvent(
        record,
        DownloadEvent.failed(
          downloadId: record.id,
          code: 'yt-dlp-work-dir',
          message: e.message,
        ),
      );
    } on DownloadError catch (e) {
      _onYtDlpEvent(
        record,
        DownloadEvent.failed(
          downloadId: record.id,
          code: e.code,
          message: e.message,
        ),
      );
    }
  }

  /// Forwards scheduler events to the engine stream and finalizes
  /// native downloads in the store. The scheduler emits completed
  /// only after the sink rename, so this is where the writer learns
  /// the final file exists; the writer deliberately ignores the
  /// task's own (pre-rename) completed events.
  void _onSchedulerEvent(DownloadEvent event) {
    if (event is DownloadFailed) _discardPublicationWitness(event.downloadId);
    // A failed download with mirrors left tries the next mirror
    // instead of failing: the failed event is swallowed and the
    // download restarts from the mirror URL.
    final failedOver = event.maybeWhen(
      failed: (downloadId, code, _) =>
          !_disposed &&
          code != 'file-exists' &&
          code != 'retry-after-too-long' &&
          _tryFailOver(downloadId),
      orElse: () => false,
    );
    if (failedOver) return;
    // The task reports a failure twice: stateChanged(failed), then a
    // failed event with the message. When a failover is coming it is
    // the failed event that is swallowed, so forwarding this state
    // change would leave the UI on Failed with no reason until the
    // mirror's queued event arrives. Hold it back too: the failed
    // event that follows is the one that decides.
    if (event.maybeWhen(
      stateChanged: (downloadId, status) =>
          status == DownloadStatus.failed && _canFailOver(downloadId),
      orElse: () => false,
    )) {
      return;
    }
    _events.add(event);
    event.when(
      progress: (_, _, _, _) {},
      stateChanged: (downloadId, status) {
        if (status == DownloadStatus.completed) {
          _mirrorIndex.remove(downloadId);
          _writer.complete(downloadId);
          _discardPublicationWitness(downloadId);
        }
      },
      completed: (downloadId, _) {
        _mirrorIndex.remove(downloadId);
        _writer.complete(downloadId);
      },
      failed: (downloadId, code, message) {
        _mirrorIndex.remove(downloadId);
        _writer.fail(downloadId, code, message);
      },
    );
  }

  /// True when a failure of [downloadId] has a mirror left to try, so
  /// the failure is not the row's outcome and must not be announced.
  bool _canFailOver(String downloadId) {
    final record = _store.getDownload(downloadId);
    if (record == null) return false;
    if (_isYtDlpDownload(record)) return false;
    return (_mirrorIndex[downloadId] ?? -1) + 1 < record.mirrors.length;
  }

  /// Tries the next mirror URL for a failed download. Returns true
  /// when the download was re-enqueued with a mirror (the failed
  /// event is then swallowed); false when there is no mirror left.
  bool _tryFailOver(String downloadId) {
    final record = _store.getDownload(downloadId);
    if (record == null) return false;
    // Playlists fail through yt-dlp's own path, not the scheduler.
    if (_isYtDlpDownload(record)) return false;
    final next = (_mirrorIndex[downloadId] ?? -1) + 1;
    if (next >= record.mirrors.length) return false;
    _mirrorIndex[downloadId] = next;
    final mirrorUrl = record.mirrors[next];
    // A resume would need the primary's validators, which the
    // mirror may not honour: restart from scratch.
    _deleteOwnedPartial(record);
    final partialPath = _newPartialPath(record.directory);
    final headers = _headersFor(downloadId, mirrorUrl);
    _scheduler.enqueue(
      id: downloadId,
      url: mirrorUrl,
      fileName: record.fileName,
      directory: record.directory,
      priority: record.priority,
      maxConnections: record.maxConnections,
      overwrite: record.overwrite,
      partialPath: partialPath,
      cookie: headers?.cookie,
      referrer: headers?.referrer,
    );
    _store.saveCheckpoint(
      record.copyWith(
        status: DownloadStatus.queued,
        downloadedBytes: 0,
        totalBytes: -1,
        clearETag: true,
        partialPath: partialPath,
      ),
      const [],
    );
    return true;
  }

  /// Drops the yt-dlp event subscription for [downloadId]. The
  /// downloader closes the stream after its terminal event, so the
  /// subscription can never deliver another event; keeping it would
  /// retain the engine and the stream forever (review item 17).
  void _pruneYtDlpSub(String downloadId) {
    final sub = _ytDlpSubs.remove(downloadId);
    _notifyToolsBusy();
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }

  /// Forwards a yt-dlp event to the engine stream and updates the
  /// store record the same way the scheduler's writer does for
  /// native downloads.
  void _onYtDlpEvent(DownloadRecord staged, DownloadEvent event) {
    if (_storeClosed) {
      // Only a pending delete may still be subscribed. It can settle
      // the owned work directory without reopening the database.
      if (_ytDlpDeleting.containsKey(staged.id)) {
        _onDeletedMediaEvent(staged, event);
      }
      return;
    }
    final current = _storedRecord(staged.id);
    if (current == null) {
      _onDeletedMediaEvent(staged, event);
      return;
    }
    if (event is DownloadCompleted) {
      // Keep publication and row/event updates in one synchronous turn.
      event = _publishYtDlpOutput(current, event);
    }
    if (_disposed) {
      // Shutdown is under way. The event stream is closed or about to
      // be, so nothing is forwarded — but a run that already finished
      // has its file on disk, and its row has to say so. Dropping that
      // leaves the record downloading, and the next startup downloads
      // the finished file again. Only terminal outcomes are settled:
      // a pause or cancel arriving here is an artefact of the
      // teardown, not a user intent.
      event.when(
        progress: (_, _, _, _) {},
        stateChanged: (_, _) {},
        completed: (downloadId, filePath) =>
            _recordYtDlpCompleted(downloadId, filePath),
        failed: (downloadId, code, message) =>
            _recordYtDlpFailed(downloadId, code, message),
      );
      return;
    }
    _events.add(event);
    event.when(
      progress: (downloadId, downloadedBytes, totalBytes, bytesPerSecond) {
        final record = _store.getDownload(downloadId);
        if (record != null) {
          _store.upsertDownload(
            record.copyWith(
              downloadedBytes: downloadedBytes,
              totalBytes: totalBytes,
              // The record is created queued; the first progress event
              // is what moves it to downloading.
              status: DownloadStatus.downloading,
            ),
          );
        }
      },
      stateChanged: (downloadId, status) {
        _updateStatus(downloadId, status);
        // The downloader closes the stream after a paused or
        // cancelled event, so this subscription is done.
        if (status == DownloadStatus.paused ||
            status == DownloadStatus.cancelled) {
          _pruneYtDlpSub(downloadId);
        }
      },
      completed: (downloadId, filePath) {
        _recordYtDlpCompleted(downloadId, filePath);
        _pruneYtDlpSub(downloadId);
      },
      failed: (downloadId, code, message) {
        _recordYtDlpFailed(downloadId, code, message);
        _pruneYtDlpSub(downloadId);
      },
    );
  }

  void _onDeletedMediaEvent(DownloadRecord staged, DownloadEvent event) {
    if (event is DownloadProgress) return;
    final deleteFile = _ytDlpDeleting[staged.id];
    if (deleteFile == null) {
      _pruneYtDlpSub(staged.id);
      return;
    }
    if (!deleteFile && event is DownloadCompleted) {
      _publishYtDlpOutput(staged, event, journal: false);
    }
    // No events for a deleted row. The terminal event confirms that
    // the process is no longer writing to the staging directory.
    _finishYtDlpDelete(staged);
  }

  DownloadEvent _publishYtDlpOutput(
    DownloadRecord record,
    DownloadCompleted event, {
    bool journal = true,
  }) {
    try {
      final source = File(event.filePath);
      if (!_hasYtDlpWorkDirectory(record) ||
          !p.equals(p.dirname(source.path), record.partialPath) ||
          FileSystemEntity.typeSync(source.path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw const DownloadError(
          'yt-dlp-no-output',
          'yt-dlp did not produce a file in its work directory',
        );
      }
      final stem = p.basenameWithoutExtension(record.fileName);
      final name = '$stem${p.extension(source.path)}';
      var destination = p.join(record.directory, name);
      void retainWitness() {
        if (journal) {
          _savePublicationWitness(
            record.id,
            source.path,
            destination,
            source.lengthSync(),
          );
        }
      }

      if (!_storeClosed &&
          record.overwrite &&
          p.equals(destination, record.destinationPath)) {
        retainWitness();
        source.renameSync(destination);
      } else if (record.renameDestination) {
        final conflicts = <String>{};
        while (true) {
          destination = resolveUniquePath(
            destination,
            isTaken: (path) =>
                conflicts.contains(path) ||
                (_storeClosed
                    ? FileSystemEntity.typeSync(path, followLinks: false) !=
                          FileSystemEntityType.notFound
                    : _isDestinationTaken(path, exceptId: record.id)),
          );
          retainWitness();
          try {
            publishWithoutReplacing(source, destination);
            break;
          } on DownloadError catch (e) {
            if (journal) _discardPublicationWitness(record.id);
            if (e.code != 'file-exists') rethrow;
            // Another process took the name after resolution. Try again
            // without granting overwrite permission to the new name.
            conflicts.add(destination);
          }
        }
      } else {
        retainWitness();
        publishWithoutReplacing(source, destination);
      }
      return DownloadEvent.completed(
        downloadId: record.id,
        filePath: destination,
      );
    } on DownloadError catch (e) {
      return DownloadEvent.failed(
        downloadId: record.id,
        code: e.code,
        message: e.message,
      );
    } on FileSystemException catch (e) {
      return DownloadEvent.failed(
        downloadId: record.id,
        code: 'finish-failed',
        message: e.message,
      );
    }
  }

  /// Stores the finished file of a yt-dlp run: the file name is the
  /// real file yt-dlp produced, which may differ from the playlist
  /// name (live.m3u8 -> live.mp4), and destinationPath is derived
  /// from directory + fileName, so it follows automatically.
  void _recordYtDlpCompleted(String downloadId, String filePath) {
    final record = _storedRecord(downloadId);
    if (record == null) {
      return;
    }
    final file = File(filePath);
    final size = file.existsSync() ? file.lengthSync() : record.totalBytes;
    _store.upsertDownload(
      record.copyWith(
        status: DownloadStatus.completed,
        fileName: p.basename(filePath),
        downloadedBytes: size,
        totalBytes: size,
      ),
    );
    _deleteYtDlpWorkDirectory(record);
    _discardPublicationWitness(downloadId);
  }

  void _recordYtDlpFailed(String downloadId, String code, String message) {
    _discardPublicationWitness(downloadId);
    final record = _storedRecord(downloadId);
    if (record == null) {
      return;
    }
    _store.upsertDownload(
      record.copyWith(
        status: DownloadStatus.failed,
        errorCode: code,
        errorMessage: message,
      ),
    );
  }

  void _preparePublication(String id, FileChunkSink sink, int length) {
    final record = _storedRecord(id);
    if (record == null ||
        record.partialPath != sink.partialPath ||
        record.destinationPath != sink.filePath ||
        record.status == DownloadStatus.cancelled) {
      throw const DownloadError(
        'finish-superseded',
        'Download was stopped or replaced',
      );
    }
    if (record.hasOwnedPartialPath) {
      _savePublicationWitness(id, sink.partialPath, sink.filePath, length);
    }
  }

  void _savePublicationWitness(
    String id,
    String source,
    String destination,
    int length,
  ) {
    // A previous attempt may have finished even though its witness
    // could not be removed. Free the active slot without losing it.
    _discardPublicationWitness(id);
    final witnessDirectory = Directory(
      p.dirname(destination),
    ).createTempSync('.pdm-publish-');
    final witness = p.join(witnessDirectory.path, 'file');
    try {
      // Journal first: a crash cannot leave a full untracked hard link.
      _store.savePublication(
        id,
        partialPath: source,
        witnessPath: witness,
        destinationPath: destination,
        length: length,
      );
    } catch (_) {
      _deletePublicationWitnessFile(witness, destination);
      rethrow;
    }
    // FAT/exFAT do not support hard links. Keep atomic publication
    // available there, but never infer ownership from the byte count.
    if (!retainPublicationWitness(File(source), witness)) {
      _discardPublicationWitness(id);
    }
  }

  void _discardPublicationWitness(String id) {
    final publication = _store.getPublication(id);
    if (publication == null) return;
    if (_deletePublicationWitnessFile(
      publication.witnessPath,
      publication.destinationPath,
    )) {
      _store.deletePublication(id);
    } else {
      _store.retirePublication(id);
    }
  }

  bool _isPublicationWitnessPath(String path, String destination) {
    final directory = p.dirname(path);
    return p.basename(path) == 'file' &&
        p.basename(directory).startsWith('.pdm-publish-') &&
        p.equals(p.dirname(directory), p.dirname(destination));
  }

  bool _deletePublicationWitnessFile(String path, String destination) {
    // An invalid journal must not grant permission to delete other files.
    if (!_isPublicationWitnessPath(path, destination)) return true;
    try {
      // Never recursively remove a directory recorded in the journal.
      final parent = Directory(p.dirname(path));
      final type = FileSystemEntity.typeSync(parent.path, followLinks: false);
      if (type != FileSystemEntityType.directory) {
        return type == FileSystemEntityType.notFound &&
            parent.parent.existsSync();
      }
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file) {
        File(path).deleteSync();
      }
      parent.deleteSync();
      return true;
    } on FileSystemException catch (e) {
      _log.warning('Could not clean publication witness', e);
      return false;
    }
  }

  void _recoverPublications() {
    for (final cleanup in _store.listPublicationCleanup()) {
      if (_deletePublicationWitnessFile(
        cleanup.witnessPath,
        cleanup.destinationPath,
      )) {
        _store.deletePublicationCleanup(cleanup.witnessPath);
      }
    }
    for (final id in _store.listPublicationIds()) {
      final publication = _store.getPublication(id);
      if (publication == null) continue;
      final record = _store.getDownload(id);
      if (record == null) {
        _discardPublicationWitness(id);
        continue;
      }
      if (_isTorrent(id)) continue;
      final target = File(publication.destinationPath);
      try {
        final media =
            _isYtDlpDownload(record) && _hasYtDlpWorkDirectory(record);
        final pathsMatch = media
            ? p.equals(
                    p.dirname(publication.partialPath),
                    record.partialPath,
                  ) &&
                  p.equals(p.dirname(target.path), record.directory)
            : record.hasOwnedPartialPath &&
                  record.partialPath == publication.partialPath &&
                  record.destinationPath == target.path;
        final finalMatches =
            pathsMatch &&
            _isPublicationWitnessPath(publication.witnessPath, target.path) &&
            FileSystemEntity.typeSync(
                  publication.witnessPath,
                  followLinks: false,
                ) ==
                FileSystemEntityType.file &&
            FileSystemEntity.typeSync(target.path, followLinks: false) ==
                FileSystemEntityType.file &&
            FileSystemEntity.identicalSync(
              publication.witnessPath,
              target.path,
            ) &&
            target.lengthSync() == publication.length;
        if (finalMatches &&
            (record.status == DownloadStatus.queued ||
                record.status == DownloadStatus.downloading ||
                record.status == DownloadStatus.paused)) {
          _store.upsertDownload(
            record.copyWith(
              status: DownloadStatus.completed,
              fileName: p.basename(target.path),
              downloadedBytes: publication.length,
              totalBytes: publication.length,
            ),
          );
          if (media) {
            _deleteYtDlpWorkDirectory(record);
          } else if (FileSystemEntity.typeSync(
                    record.partialPath,
                    followLinks: false,
                  ) ==
                  FileSystemEntityType.file &&
              FileSystemEntity.identicalSync(record.partialPath, target.path)) {
            File(record.partialPath).deleteSync();
          }
        }
      } on FileSystemException catch (e) {
        _log.warning('Could not reconcile publication for $id', e);
      }
      _discardPublicationWitness(id);
    }
  }

  /// Keep work files on the destination filesystem without claiming a
  /// pre-existing file named after the destination.
  String _newPartialPath(String directory) {
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return p.join(directory, '.pdm-$token.partial');
  }

  void _deleteOwnedPartial(DownloadRecord record) {
    if (!record.hasOwnedPartialPath) return;
    try {
      final partial = File(record.partialPath);
      if (partial.existsSync()) partial.deleteSync();
    } on FileSystemException catch (e) {
      _log.warning('Could not remove the partial for ${record.id}', e);
    }
  }

  /// A destination is taken when it exists or a stored download claims it.
  bool _isDestinationTaken(String path, {String? exceptId}) {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return true;
    }
    return _store.listDownloads().any(
      (r) => r.id != exceptId && p.equals(r.destinationPath, path),
    );
  }

  @override
  Future<ProbeResult> probeUrl(String url) async {
    _throwIfDisposed();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const DownloadError(
        'invalid-url',
        'URL must start with http:// or https:// and include a host',
      );
    }
    if (_isStreamingPlaylist(url)) {
      // yt-dlp decides the size at download time; probing the playlist
      // file itself would report the playlist's own (tiny) size.
      final segments = uri.pathSegments;
      final fileName = segments.isNotEmpty && segments.last.isNotEmpty
          ? segments.last
          : 'download';
      return ProbeResult(url: url, fileName: fileName, totalBytes: -1);
    }
    final info = await _transport.probe(uri);
    return ProbeResult(
      url: url,
      fileName: info.fileName,
      totalBytes: info.contentLength ?? -1,
    );
  }

  @override
  Future<List<int>> probeStreamHeights(
    String url,
  ) => _withExternalOperation(() async {
    _throwIfDisposed();
    final downloader = await _ytDlpDownloader();
    if (downloader == null) return <int>[];
    // A page probe may use a site extractor or browser context. Never reuse it here.
    final result = await downloader.probePlaylist(url);
    final heights = <int>{};
    for (final format in result.formats) {
      final height = format.height;
      if (format.vcodec != 'none' &&
          height != null &&
          height > 0 &&
          height <= 16384) {
        heights.add(height);
      }
    }
    return heights.toList()..sort((a, b) => b.compareTo(a));
  });

  @override
  Future<YtDlpProbeResult> probeYtDlp(
    String url, {
    String? cookie,
    String? referrer,
  }) => _withExternalOperation(
    () => _probeYtDlp(url, cookie: cookie, referrer: referrer),
  );

  Future<YtDlpProbeResult> _probeYtDlp(
    String url, {
    String? cookie,
    String? referrer,
  }) async {
    _throwIfDisposed();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const DownloadError(
        'invalid-url',
        'URL must start with http:// or https:// and include a host',
      );
    }
    // The downloader never throws for a yt-dlp failure: it returns a
    // supported:false result carrying the error code, so the popup can
    // show the right copy. Only a bad URL or missing tools throw here.
    final hasCookies = cookie != null && cookie.trim().isNotEmpty;
    final key = (url: url, hasCookies: hasCookies);
    final cached = _probeCache[key];
    if (cached != null &&
        DateTime.now().difference(cached.probedAt) <
            const Duration(minutes: 10)) {
      return cached.result;
    }
    final downloader = await _ytDlpDownloader();
    if (downloader == null) {
      throw const DownloadError(
        'external-tools-missing',
        'ffmpeg and yt-dlp are required to probe this page. '
            'They are bundled with PDM; check the app bundle.',
      );
    }
    final result = await downloader.probe(
      url: url,
      cookie: cookie,
      referrer: referrer,
    );
    final trimmed = _trimProbeResult(result);
    // Only successful probes are cached: a failed probe is re-run on
    // the next call, so a transient failure (bad cookies, a YouTube
    // hiccup) can heal on its own instead of showing the same error
    // until the TTL expires.
    if (trimmed.supported) {
      _probeCache[key] = _CachedProbe(trimmed, DateTime.now());
    }
    return trimmed;
  }

  @override
  Future<DownloadInfo> createDownload(CreateDownloadRequest request) =>
      _usesYtDlp(request)
      ? _withExternalOperation(() => _createDownload(request))
      : _createDownload(request);

  @override
  Future<String> createDownloadOnce(
    String handoffId,
    CreateDownloadRequest request,
  ) async {
    _throwIfDisposed();
    final existing = _acceptedHandoff(handoffId);
    if (existing != null) return existing;
    // The media path can await tool resolution. Recheck the durable
    // decision immediately before allocating or starting a job.
    Future<DownloadInfo> create() =>
        _createDownload(request, handoffId: handoffId);
    try {
      final info = await (_usesYtDlp(request)
          ? _withExternalOperation(create)
          : create());
      return info.id;
    } on DownloadError catch (e) {
      if (e.code == 'handoff-accepted') return e.message;
      rethrow;
    }
  }

  static final _timedHandoffId = RegExp(r'^h1:([0-9]{13}):[A-Za-z0-9_-]+$');
  static const _handoffRetention = Duration(days: 30);
  static const _handoffPruneInterval = Duration(days: 1);
  static const _handoffClockSkew = Duration(minutes: 5);
  int? _lastHandoffPrune;
  var _handoffFloor = 0;

  void _pruneHandoffs(int now) {
    final last = _lastHandoffPrune;
    if (last != null && now - last < _handoffPruneInterval.inMilliseconds) {
      return;
    }
    _handoffFloor = _store.pruneExpiredHandoffs(
      now - _handoffRetention.inMilliseconds,
    );
    _lastHandoffPrune = now;
  }

  void _validateHandoff(String id) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _pruneHandoffs(now);
    // Pre-upgrade extensions sent opaque IDs and have no expiry contract.
    // Their receipts must stay readable, and their IDs must stay fenced.
    if (!id.startsWith('h1:')) return;
    final match = _timedHandoffId.firstMatch(id);
    final issued = match == null ? null : int.parse(match[1]!);
    if (issued == null || issued > now + _handoffClockSkew.inMilliseconds) {
      throw const DownloadError(
        'invalid-handoff-id',
        'Invalid browser handoff ID',
      );
    }
    if (issued < max(_handoffFloor, now - _handoffRetention.inMilliseconds)) {
      // An absent receipt after expiry says nothing about whether the
      // original create ran. Never let the browser infer a release.
      throw const DownloadError(
        'handoff-expired',
        'Could not confirm an expired browser handoff',
      );
    }
  }

  @override
  String? resolveDownloadHandoff(String handoffId) {
    _throwIfDisposed();
    _validateHandoff(handoffId);
    return _store.resolveHandoff(handoffId);
  }

  String? _acceptedHandoff(String id) {
    _validateHandoff(id);
    final receipt = _store.getHandoff(id);
    if (receipt == null) return null;
    return receipt.downloadId ??
        (throw const DownloadError(
          'handoff-released',
          'The browser kept this download',
        ));
  }

  Future<DownloadInfo> _createDownload(
    CreateDownloadRequest request, {
    String? handoffId,
  }) async {
    _throwIfDisposed();
    final uri = Uri.tryParse(request.url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const DownloadError(
        'invalid-url',
        'URL must start with http:// or https:// and include a host',
      );
    }
    final destination = request.destination;
    var directory = p.dirname(destination);
    if (directory == '.') {
      directory = config.downloadDirectory;
    }
    var fileName = p.basename(destination);
    if (fileName.isEmpty) {
      final segments = uri.pathSegments;
      fileName = segments.isNotEmpty ? segments.last : 'download';
      if (fileName.isEmpty) {
        fileName = 'download';
      }
    }
    final destPath = p.join(directory, fileName);
    String resolveName(String candidatePath) {
      switch (request.conflictPolicy) {
        case FileConflictPolicy.overwrite:
          // Proceed: the sink rename at the end replaces the file.
          return p.basename(candidatePath);
        case FileConflictPolicy.rename:
          return p.basename(
            resolveUniquePath(candidatePath, isTaken: _isDestinationTaken),
          );
        case null:
          if (File(candidatePath).existsSync()) {
            throw DownloadError(
              'file-exists',
              'Destination already exists: $candidatePath',
            );
          }
          return p.basename(candidatePath);
      }
    }

    fileName = resolveName(destPath);
    if (_usesYtDlp(request)) {
      final downloader = await _ytDlpDownloader();
      if (downloader == null) {
        throw const DownloadError(
          'external-tools-missing',
          'ffmpeg and yt-dlp are required to download streams. '
              'They are bundled with PDM; check the app bundle.',
        );
      }
      _throwIfDisposed();
      if (handoffId != null) {
        final accepted = _acceptedHandoff(handoffId);
        if (accepted != null) throw DownloadError('handoff-accepted', accepted);
      }
      // Resolve the conflict again: the check above ran before the
      // tools were awaited, so another playlist download added in that
      // window saw the same free name and both would write one file.
      fileName = resolveName(p.join(directory, fileName));
      final id = 'yt-${++_ytCounter}';
      final record = DownloadRecord(
        id: id,
        url: request.url,
        fileName: fileName,
        directory: directory,
        overwrite: request.conflictPolicy == FileConflictPolicy.overwrite,
        renameDestination: request.conflictPolicy == FileConflictPolicy.rename,
        streamKind: request.streamKind,
        streamHeight: request.streamKind == null
            ? null
            : selectedStreamHeight(request.ytDlpFormat),
        status: request.paused ? DownloadStatus.paused : DownloadStatus.queued,
        priority: request.priority ?? 0,
        maxConnections:
            request.maxConnections ?? config.maxConnectionsPerDownload,
      );
      _saveCreatedDownload(record, handoffId);
      // Announce the new row before yt-dlp produces anything. The
      // scheduler branch emits stateChanged(queued) from enqueue(); the
      // UI only learns about a download created elsewhere (the browser
      // extension, over IPC) from an engine event, so without this the
      // row stayed hidden until the first progress line arrived.
      _events.add(
        DownloadEvent.stateChanged(downloadId: id, status: record.status),
      );
      // The yt-dlp branch stores the browser headers and the chosen
      // format in memory, like the scheduler branch stores headers:
      // retry/resume re-send them, and they never reach the store.
      if (request.cookie != null || request.referrer != null) {
        _requestHeaders[id] = (
          cookie: request.cookie,
          referrer: request.referrer,
          origin: uri.origin,
        );
      }
      if (request.streamKind == null && request.ytDlpFormat != null) {
        _ytDlpFormats[id] = request.ytDlpFormat!;
      }
      // A paused playlist is stored paused and starts only on resume
      // (resumeDownload starts it through the downloader).
      if (!request.paused) {
        _startYtDlp(record, downloader);
      }
      return _infoFromRecord(record);
    }
    final partialPath = _newPartialPath(directory);
    final overwrite = request.conflictPolicy == FileConflictPolicy.overwrite;
    final id = _scheduler.nextDownloadId();
    if (request.cookie != null || request.referrer != null) {
      _requestHeaders[id] = (
        cookie: request.cookie,
        referrer: request.referrer,
        origin: uri.origin,
      );
    }
    final record = DownloadRecord(
      id: id,
      url: request.url,
      fileName: fileName,
      directory: directory,
      partialPath: partialPath,
      overwrite: overwrite,
      status: request.paused ? DownloadStatus.paused : DownloadStatus.queued,
      priority: request.priority ?? 0,
      maxConnections:
          request.maxConnections ?? config.maxConnectionsPerDownload,
    );
    _saveCreatedDownload(record, handoffId);
    _scheduler.enqueue(
      id: id,
      url: record.url,
      fileName: record.fileName,
      directory: record.directory,
      priority: record.priority,
      maxConnections: record.maxConnections,
      overwrite: overwrite,
      partialPath: partialPath,
      paused: request.paused,
      cookie: request.cookie,
      referrer: request.referrer,
    );
    return _infoFromRecord(record);
  }

  void _saveCreatedDownload(DownloadRecord record, String? handoffId) {
    if (handoffId == null) {
      _store.upsertDownload(record);
    } else {
      _store.saveAcceptedHandoff(handoffId, record);
    }
  }

  @override
  Future<void> pauseDownload(String downloadId) async {
    if (_isTorrent(downloadId)) return _torrentJobs.pause(downloadId);
    final record = _store.getDownload(downloadId);
    // Only a queued or downloading download can be paused. Pausing a
    // terminal download (completed/failed/cancelled) or an already
    // paused one is a no-op: the record must keep its real status.
    if (record == null ||
        (record.status != DownloadStatus.queued &&
            record.status != DownloadStatus.downloading)) {
      return;
    }
    if (_isYtDlpDownload(record)) {
      // The pause is a stop intent: a start that is still resolving
      // the tools (startup recovery is the common case) must not
      // spawn a run after it. Claim the intent before the first await
      // so that start sees a newer intent and gives up.
      final seq = _claimIntent(downloadId);
      final hadLiveRun = _ytDlpSubs.containsKey(downloadId);
      await _ytDlp?.pause(downloadId);
      if (!_intentCurrent(downloadId, seq)) {
        // A later cancel, delete or retry took over: it owns the
        // outcome and this pause must not write over it.
        return;
      }
      // The pause waits for the downloader to tear the run down, and
      // the run can reach a terminal state in that window: a short
      // stream finishes between the status check above and the kill,
      // and its completed event lands in the store. Writing paused
      // here would overwrite a finished download (and deny the user
      // the file it just produced).
      final current = _liveRecord(downloadId);
      if (current != null && _isTerminalStatus(current.status)) {
        return;
      }
      _updateStatus(downloadId, DownloadStatus.paused);
      if (!hadLiveRun) {
        // A live run announces its own paused state; with none, the
        // store would say paused while the UI still showed the row
        // running, since it learns state only from events.
        _events.add(
          DownloadEvent.stateChanged(
            downloadId: downloadId,
            status: DownloadStatus.paused,
          ),
        );
      }
      return;
    }
    _scheduler.pause(downloadId);
    _updateStatus(downloadId, DownloadStatus.paused);
  }

  @override
  Future<void> resumeDownload(String downloadId) async {
    if (_isTorrent(downloadId)) return _torrentJobs.resume(downloadId);
    final record = _store.getDownload(downloadId);
    return record != null && _isYtDlpDownload(record)
        ? _withExternalOperation(() => _resumeDownload(downloadId))
        : _resumeDownload(downloadId);
  }

  Future<void> _resumeDownload(String downloadId) async {
    final record = _store.getDownload(downloadId);
    // Only a paused download can be resumed. Resuming a terminal
    // download must not re-queue it (or restart a finished playlist),
    // and resuming a running one must not reset it to queued.
    if (record == null || record.status != DownloadStatus.paused) {
      return;
    }
    if (_isYtDlpDownload(record)) {
      // Every start is an intent of its own, recorded before the first
      // await. A pause, cancel or delete issued while the tools resolve
      // bumps the sequence, and any *other* start still resolving sees
      // that and gives up. This resume re-checks the store instead of
      // its own sequence: every stop action writes its status
      // synchronously before it awaits, so the store is the record of
      // "a later stop already happened".
      _claimIntent(downloadId);
      final downloader = await _ytDlpDownloader();
      // Re-read the record: an edit made while the tools resolved (a
      // rename, move or URL change writes only the store) must be the
      // one the run uses, or yt-dlp fetches the address the user
      // replaced.
      final current = _liveRecord(downloadId);
      if (current == null || current.status != DownloadStatus.paused) {
        return;
      }
      if (downloader == null) {
        throw const DownloadError(
          'external-tools-missing',
          'ffmpeg and yt-dlp are required to resume this download.',
        );
      }
      _updateStatus(downloadId, DownloadStatus.queued);
      // Announce the new state before yt-dlp prints anything. The UI
      // deliberately holds a paused row at Paused when progress
      // arrives (an in-flight chunk must not revive it), so without
      // this event the row stayed "Paused 93%" while the resumed
      // transfer's bytes kept climbing. The scheduler branch already
      // emits stateChanged(queued) from resume().
      _events.add(
        DownloadEvent.stateChanged(
          downloadId: downloadId,
          status: DownloadStatus.queued,
        ),
      );
      _startYtDlp(current, downloader);
      return;
    }
    _scheduler.resume(downloadId);
    _updateStatus(downloadId, DownloadStatus.queued);
  }

  @override
  Future<void> cancelDownload(String downloadId) async {
    if (_isTorrent(downloadId)) return _torrentJobs.cancel(downloadId);
    final record = _store.getDownload(downloadId);
    // A completed or cancelled download is not cancelled again: there is
    // nothing to stop and the status is already what cancel means. A
    // failed one is different — the row menu offers Cancel there to
    // dismiss the error — so it is allowed through. No-op means no-op,
    // including the in-memory headers and format: those are the only
    // record of what the user picked, and retry reuses them.
    if (record != null &&
        (record.status == DownloadStatus.completed ||
            record.status == DownloadStatus.cancelled)) {
      // Even as a status no-op the intent matters: a retry of a
      // completed row is in flight and would replace the finished
      // file. Bumping the sequence stops it before it deletes
      // anything. A cancelled row's own retry is issued after this
      // call, so it claims a newer sequence and still runs.
      _claimIntent(downloadId);
      return;
    }
    _requestHeaders.remove(downloadId);
    _ytDlpFormats.remove(downloadId);
    if (record != null && _isYtDlpDownload(record)) {
      // The cancel is the stop intent: claim it before the first await
      // so a resume or retry still resolving the tools gives up
      // instead of spawning a run for a row the user just stopped. The
      // sequence is re-read after the await below, because the row can
      // be taken over in that window too.
      final seq = _claimIntent(downloadId);
      // A live run emits its own cancelled state from the downloader.
      // A paused (or not yet started) one has no live run, so
      // YtDlpDownloader.cancel has nothing to kill and emits nothing:
      // without the event below the store said cancelled while the UI
      // kept showing Paused.
      final hadLiveRun = _ytDlpSubs.containsKey(downloadId);
      if (!hadLiveRun) {
        // With no live run there is no progress or terminal event to
        // wait for and no run whose completion must win, so the status
        // can be written now, before the first await. Writing it after
        // the await let a resume that was resolving the tools slip
        // through and spawn a transfer for a cancelled row.
        _updateStatus(downloadId, DownloadStatus.cancelled);
        _events.add(
          DownloadEvent.stateChanged(
            downloadId: downloadId,
            status: DownloadStatus.cancelled,
          ),
        );
      }
      await _ytDlp?.cancel(downloadId);
      if (!_intentCurrent(downloadId, seq)) {
        // A retry (or another start) claimed the row while this cancel
        // waited for the run to be torn down: it is the later intent
        // and may already be transferring. Writing cancelled over it
        // would lock the UI on Cancelled under a live run.
        return;
      }
      // The cancel waits for the run to be torn down, and the run can
      // reach a terminal state in that window (the process exits with
      // the final file while the kill is in flight). Its own event
      // already told the UI the download finished or was cancelled;
      // rewriting the store to cancelled would leave the two
      // disagreeing.
      final current = _liveRecord(downloadId);
      if (current != null && current.status != DownloadStatus.completed) {
        _deleteYtDlpWorkDirectory(current);
      }
      if (current != null &&
          (current.status == DownloadStatus.completed ||
              current.status == DownloadStatus.cancelled)) {
        return;
      }
      _updateStatus(downloadId, DownloadStatus.cancelled);
      if (hadLiveRun) {
        // The run ended as failed (its event left the UI on Failed)
        // or was killed before it could announce anything. Either
        // way the last event the UI saw is not cancelled, so it must
        // be told: the store now says cancelled.
        _events.add(
          DownloadEvent.stateChanged(
            downloadId: downloadId,
            status: DownloadStatus.cancelled,
          ),
        );
      }
      return;
    }
    // The scheduler emits cancelled for every job it still holds
    // (running, paused, starting or pending), so no event is added
    // here for those. A failed job is the exception: the scheduler
    // already dropped it, so its cancel() is a silent no-op. Cancel on
    // a failed row is how the user dismisses the error, and the UI
    // learns state only from events, so without one the store says
    // cancelled while the row stays Failed.
    final wasFailed = record?.status == DownloadStatus.failed;
    _scheduler.cancel(downloadId);
    _updateStatus(downloadId, DownloadStatus.cancelled);
    if (wasFailed) {
      _events.add(
        DownloadEvent.stateChanged(
          downloadId: downloadId,
          status: DownloadStatus.cancelled,
        ),
      );
    }
  }

  @override
  Future<void> retryDownload(String downloadId) async {
    if (_isTorrent(downloadId)) return _torrentJobs.retry(downloadId);
    final record = _store.getDownload(downloadId);
    return record != null && _isYtDlpDownload(record)
        ? _withExternalOperation(() => _retryDownload(downloadId))
        : _retryDownload(downloadId);
  }

  Future<void> _retryDownload(String downloadId) async {
    _mirrorIndex.remove(downloadId);
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    if (_isYtDlpDownload(record)) {
      // A retry of a download that is still running would reset the
      // row and hand yt-dlp the same output again: the transfer
      // restarts mid-flight (the "100% then download again" report)
      // and the running process would race the new one for the file.
      if (_ytDlpSubs.containsKey(record.id)) {
        return;
      }
      // The retry is an intent of its own, claimed before the first
      // await. A cancel, pause, delete or another retry that lands
      // while the tools resolve bumps the sequence, and the earlier
      // retry then gives up before it deletes an output or spawns a
      // run: two retries still start only one.
      final seq = _claimIntent(record.id);
      final downloader = await _ytDlpDownloader();
      if (!_intentCurrent(record.id, seq)) {
        // A later pause, cancel, delete or retry owns the row: it may
        // already be writing the output this retry would delete.
        return;
      }
      if (_ytDlpSubs.containsKey(record.id)) {
        // The sequence still says this retry is the latest intent, yet
        // a resume claimed *before* it has just started a run: its
        // await resumed first and wrote the store. Deleting the output
        // now would wipe the file that run is writing, and resetting
        // the row would make the store claim a fresh 0% download while
        // the process keeps transferring (the "100% then download
        // again" report).
        return;
      }
      // Re-read the store: a record edited while the tools resolved
      // (a rename or move updates only the store, not this action) must
      // be retried as it is now. Deleting the old template would leave
      // the renamed file orphaned and write the old name back.
      final current = _liveRecord(record.id);
      if (current == null) {
        // Deleted while the tools were resolving.
        return;
      }
      if (downloader == null) {
        throw const DownloadError(
          'external-tools-missing',
          'ffmpeg and yt-dlp are required to retry this download.',
        );
      }
      _deleteYtDlpWorkDirectory(current);
      final next = DownloadRecord(
        id: current.id,
        url: current.url,
        fileName: current.fileName,
        directory: current.directory,
        status: DownloadStatus.queued,
        priority: current.priority,
        maxConnections: current.maxConnections,
        streamKind: current.streamKind,
        streamHeight: current.streamHeight,
        mirrors: current.mirrors,
        tags: current.tags,
        overwrite:
            current.overwrite || current.status == DownloadStatus.completed,
        renameDestination: current.renameDestination,
        createdAt: current.createdAt,
      );
      _store.upsertDownload(next);
      // Announce the restart before the first progress line, for the
      // same reason as resume: the UI keeps a failed row at Failed
      // when progress arrives.
      _events.add(
        DownloadEvent.stateChanged(
          downloadId: current.id,
          status: DownloadStatus.queued,
        ),
      );
      _startYtDlp(next, downloader);
      return;
    }
    if (record.status == DownloadStatus.queued ||
        record.status == DownloadStatus.downloading) {
      // Same rule as the yt-dlp branch above, for a job that has not
      // settled yet: still queued (waiting for a slot, or still in its
      // factory) or already transferring. Re-enqueueing it would start
      // a second run for the same file on the same partial — the row
      // visibly restarts from 0% while the first run keeps writing.
      // Retry is for a settled row.
      return;
    }
    _deleteOwnedPartial(record);
    final partialPath = _newPartialPath(record.directory);
    final overwrite =
        record.overwrite || record.status == DownloadStatus.completed;
    // Retry reuses the same id: the same row restarts (like IDM/FDM),
    // so no fresh id is generated and no other download can be
    // overwritten. The scheduler's explicit-id path also advances its
    // counter past this id. The record is reset to a fresh queued
    // download, keeping its createdAt so the Added column does not
    // move and the old error is cleared.
    // A retry of a completed download replaces the finished file:
    // without overwrite the sink factory refuses the destination
    // (`file-exists`) and the retry fails before its first request.
    // The old file stays until the new download renames over it, so
    // a failed retry keeps it.
    final headers = _headersFor(downloadId, record.url);
    _scheduler.enqueue(
      id: downloadId,
      url: record.url,
      fileName: record.fileName,
      directory: record.directory,
      priority: record.priority,
      maxConnections: record.maxConnections,
      overwrite: overwrite,
      partialPath: partialPath,
      cookie: headers?.cookie,
      referrer: headers?.referrer,
    );
    _store.saveCheckpoint(
      DownloadRecord(
        id: record.id,
        url: record.url,
        fileName: record.fileName,
        directory: record.directory,
        status: DownloadStatus.queued,
        priority: record.priority,
        maxConnections: record.maxConnections,
        mirrors: record.mirrors,
        tags: record.tags,
        partialPath: partialPath,
        overwrite: overwrite,
        createdAt: record.createdAt,
      ),
      const [],
    );
  }

  @override
  Future<void> deleteDownload(String downloadId, {bool deleteFile = false}) async {
    if (_isTorrent(downloadId)) {
      if (deleteFile) _rejectTorrentAction(downloadId);
      return _torrentJobs.remove(downloadId);
    }
    final record = _store.getDownload(downloadId);
    return record != null && _isYtDlpDownload(record)
        ? _withExternalOperation(
            () => _deleteDownload(downloadId, deleteFile: deleteFile),
          )
        : _deleteDownload(downloadId, deleteFile: deleteFile);
  }

  Future<void> _deleteDownload(
    String downloadId, {
    bool deleteFile = false,
  }) async {
    _requestHeaders.remove(downloadId);
    _ytDlpFormats.remove(downloadId);
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    if (_isYtDlpDownload(record)) {
      // Delete the record before the first await. A resume or retry
      // suspended while the tools resolve re-reads the store when it
      // continues: a row that is already gone stops it before it
      // deletes output or spawns a run. Leaving the delete for after
      // the await let that start slip through.
      //
      // The delete is also an intent of its own: a pause or cancel
      // suspended in an await re-reads the sequence when it continues
      // and must not announce a status for a row that is gone.
      _claimIntent(downloadId);
      _store.deleteDownload(downloadId);
      _ytDlpDeleting[downloadId] = deleteFile;
      try {
        // A stopped row needs no tool lookup. The instance that started
        // a live run is already available here.
        await _ytDlp?.cancel(downloadId);
        _finishYtDlpDelete(record);
      } on DownloadError catch (e) {
        if (e.code != 'yt-dlp-stop-timeout') {
          _ytDlpDeleting.remove(downloadId);
          rethrow;
        }
        // Deleting the row succeeded. Do not make the UI keep the row or
        // remove the staging directory while the process can still write.
        _log.warning(
          'Media cleanup for $downloadId is waiting for yt-dlp to exit',
          e,
        );
      }
    } else {
      // Stop the download if it is running or queued. The scheduler
      // keeps a stale cancelled entry for the id, which is harmless:
      // the engine lists downloads from the store, not the scheduler.
      _scheduler.cancel(downloadId);
      // Drop the partial file so it does not linger as an orphan. The
      // finished file (if any) is kept on disk unless deleteFile.
      _deleteOwnedPartial(record);
    }
    if (deleteFile && record.status == DownloadStatus.completed) {
      // A reserved path is not evidence that this download published a file.
      // Best-effort: a missing or undeletable file never blocks
      // deleting the record. For a completed playlist this is the
      // produced file (the record's fileName was updated on
      // completion); for an incomplete one the playlist-name path
      // never exists as a file.
      try {
        final finished = File(record.destinationPath);
        if (finished.existsSync()) {
          finished.deleteSync();
        }
      } catch (_) {
        // Ignore: the record is deleted below regardless.
      }
    }
    // The media branch deleted its record before waiting for the run.
    if (!_isYtDlpDownload(record)) {
      _discardPublicationWitness(downloadId);
      _store.deleteDownload(downloadId);
    }
  }

  void _finishYtDlpDelete(DownloadRecord record) {
    if (_ytDlpDeleting.remove(record.id) == null) return;
    _deleteYtDlpWorkDirectory(record);
    _pruneYtDlpSub(record.id);
  }

  @override
  Future<void> deleteFile(String downloadId) async {
    _rejectTorrentAction(downloadId);
    final record = _store.getDownload(downloadId);
    return record != null && _isYtDlpDownload(record)
        ? _withExternalOperation(() => _deleteFile(downloadId))
        : _deleteFile(downloadId);
  }

  Future<void> _deleteFile(String downloadId) async {
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    if (_isYtDlpDownload(record)) {
      if (!_ytDlpSubs.containsKey(downloadId)) {
        _deleteYtDlpWorkDirectory(record);
      }
    } else {
      // Drop the partial file so it does not linger as an orphan.
      _deleteOwnedPartial(record);
    }
    if (record.status != DownloadStatus.completed) {
      return;
    }
    // Best-effort: a missing or undeletable file is not an error.
    // For a completed playlist this is the produced file (the
    // record's fileName was updated on completion); for an
    // incomplete one the playlist-name path never exists as a file.
    try {
      final finished = File(record.destinationPath);
      if (finished.existsSync()) {
        finished.deleteSync();
      }
    } catch (_) {
      // Ignore: the record is kept regardless.
    }
  }

  @override
  Future<void> renameFile(String downloadId, String newFileName) async {
    _rejectTorrentAction(downloadId);
    if (newFileName.isEmpty || p.basename(newFileName) != newFileName) {
      throw const DownloadError(
        'invalid-name',
        'A file name cannot be empty or contain a path separator.',
      );
    }
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    final target = p.join(record.directory, newFileName);
    if (_isDestinationTaken(target)) {
      throw DownloadError('file-exists', 'Destination already exists: $target');
    }
    try {
      publishWithoutReplacing(File(record.destinationPath), target);
    } on FileSystemException catch (e) {
      throw DownloadError('rename-failed', e.message);
    }
    _store.upsertDownload(record.copyWith(fileName: newFileName));
  }

  @override
  Future<void> moveFile(String downloadId, String directory) async {
    _rejectTorrentAction(downloadId);
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    if (!Directory(directory).existsSync()) {
      throw DownloadError(
        'invalid-directory',
        'The directory does not exist: $directory',
      );
    }
    final target = p.join(directory, record.fileName);
    if (_isDestinationTaken(target)) {
      throw DownloadError('file-exists', 'Destination already exists: $target');
    }
    final source = File(record.destinationPath);
    try {
      publishWithoutReplacing(source, target);
    } on FileSystemException catch (e) {
      final crossDevice =
          e.osError?.errorCode == (Platform.isWindows ? 17 : 18);
      if (!crossDevice) throw DownloadError('move-failed', e.message);
      // Never copy to the final name: an external process might claim it
      // during the copy. Only our private staging directory is disposable.
      Directory? staging;
      try {
        staging = await Directory(directory).createTemp('.pdm-move-');
        final copy = await source.copy(p.join(staging.path, 'file'));
        final current = _liveRecord(downloadId);
        if (current == null ||
            current.destinationPath != source.path ||
            current.status != record.status) {
          throw const DownloadError(
            'move-failed',
            'The download changed during the move',
          );
        }
        if (_isDestinationTaken(target)) {
          throw DownloadError(
            'file-exists',
            'Destination already exists: $target',
          );
        }
        publishWithoutReplacing(copy, target);
        source.deleteSync();
        _store.upsertDownload(current.copyWith(directory: directory));
        return;
      } on FileSystemException catch (e) {
        throw DownloadError('move-failed', e.message);
      } finally {
        try {
          await staging?.delete(recursive: true);
        } on FileSystemException catch (e) {
          _log.warning('Could not remove move staging directory', e);
        }
      }
    }
    _store.upsertDownload(record.copyWith(directory: directory));
  }

  @override
  Future<void> changeUrl(String downloadId, String url) async {
    _rejectTorrentAction(downloadId);
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const DownloadError(
        'invalid-url',
        'URL must start with http:// or https:// and include a host',
      );
    }
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return;
    }
    // A fresh record clears the stale validators: the old eTag /
    // lastModified belong to the old URL and would send a wrong
    // If-Range on Retry. Status, bytes and size are kept.
    _store.upsertDownload(
      DownloadRecord(
        id: record.id,
        url: url,
        fileName: record.fileName,
        directory: record.directory,
        status: record.status,
        downloadedBytes: record.downloadedBytes,
        totalBytes: record.totalBytes,
        partialPath: record.hasOwnedPartialPath ? record.partialPath : null,
        overwrite: record.overwrite,
        renameDestination: record.renameDestination,
        priority: record.priority,
        maxConnections: record.maxConnections,
        streamKind: record.streamKind,
        streamHeight: record.streamHeight,
        mirrors: record.mirrors,
        tags: record.tags,
        createdAt: record.createdAt,
      ),
    );
  }

  @override
  Future<void> addMirror(String downloadId, String url) async {
    _rejectTorrentAction(downloadId);
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const DownloadError(
        'invalid-url',
        'URL must start with http:// or https:// and include a host',
      );
    }
    final record = _store.getDownload(downloadId);
    if (record == null) return;
    if (record.mirrors.contains(url)) return;
    _store.upsertDownload(record.copyWith(mirrors: [...record.mirrors, url]));
  }

  @override
  Future<void> addTag(String downloadId, String tag) async {
    _rejectTorrentAction(downloadId);
    final trimmed = tag.trim();
    if (trimmed.isEmpty) {
      throw const DownloadError('invalid-tag', 'A tag cannot be empty.');
    }
    final record = _store.getDownload(downloadId);
    if (record == null) return;
    if (record.tags.contains(trimmed)) return;
    _store.upsertDownload(record.copyWith(tags: [...record.tags, trimmed]));
  }

  @override
  Future<void> removeTag(String downloadId, String tag) async {
    _rejectTorrentAction(downloadId);
    final trimmed = tag.trim();
    if (trimmed.isEmpty) {
      throw const DownloadError('invalid-tag', 'A tag cannot be empty.');
    }
    final record = _store.getDownload(downloadId);
    if (record == null) return;
    if (!record.tags.contains(trimmed)) return;
    _store.upsertDownload(
      record.copyWith(tags: record.tags.where((t) => t != trimmed).toList()),
    );
  }

  @override
  Future<UpdateCheckResult> checkForUpdate(String downloadId) async {
    _rejectTorrentAction(downloadId);
    final record = _store.getDownload(downloadId);
    if (record == null) {
      throw const DownloadError('not-found', 'Download not found');
    }
    if (_isYtDlpDownload(record)) {
      // yt-dlp decides the size at download time; probing the
      // playlist file itself would report the playlist's own size.
      return const UpdateCheckResult(
        hasUpdate: false,
        inconclusive: true,
        newTotalBytes: -1,
      );
    }
    final headers = _headersFor(record.id, record.url);
    final info = await _transport.probe(
      Uri.parse(record.url),
      headers: {'Cookie': ?headers?.cookie, 'Referer': ?headers?.referrer},
    );
    final newSize = info.contentLength;
    final oldTag = record.eTag?.trim();
    final newTag = info.eTag?.trim();
    final strongTag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$');
    final comparableTags =
        record.status == DownloadStatus.completed &&
        record.finalUrl == info.finalUrl.toString() &&
        oldTag != null &&
        newTag != null &&
        strongTag.hasMatch(oldTag) &&
        strongTag.hasMatch(newTag);
    final sizeChanged =
        newSize != null &&
        record.totalBytes >= 0 &&
        newSize != record.totalBytes;
    return UpdateCheckResult(
      hasUpdate: sizeChanged || (comparableTags && oldTag != newTag),
      inconclusive: !sizeChanged && !comparableTags,
      newTotalBytes: newSize ?? -1,
    );
  }

  @override
  Future<IntegrityResult> verifyFile(String downloadId) async {
    _rejectTorrentAction(downloadId);
    final record = _store.getDownload(downloadId);
    if (record == null) {
      throw const DownloadError('not-found', 'Download not found');
    }
    return const IntegrityVerifier().verify(
      path: record.destinationPath,
      expectedBytes: record.totalBytes,
    );
  }

  @override
  Future<void> setPriority(String downloadId, int priority) async {
    _rejectTorrentAction(downloadId);
    _scheduler.setPriority(downloadId, priority);
    final record = _store.getDownload(downloadId);
    if (record != null) {
      _store.upsertDownload(record.copyWith(priority: priority));
    }
  }

  @override
  Future<void> setGlobalBandwidthLimit(int? bytesPerSecond) async {
    _limiter.setGlobalLimit(bytesPerSecond);
  }

  @override
  Future<void> setDownloadBandwidthLimit(
    String downloadId,
    int? bytesPerSecond,
  ) async {
    _rejectTorrentAction(downloadId);
    _limiter.setDownloadLimit(downloadId, bytesPerSecond);
  }

  @override
  Future<List<DownloadInfo>> listDownloads() async {
    return _store.listDownloads().map(_infoFromRecord).toList();
  }

  @override
  Future<List<DownloadSegment>> getSegments(String downloadId) async {
    if (_isTorrent(downloadId)) return [];
    final record = _store.getDownload(downloadId);
    if (record == null) {
      return [];
    }
    if (_isYtDlpDownload(record)) {
      // yt-dlp downloads have no segments: report the whole file as
      // one segment so the PROGRESS tab still shows a bitmap.
      return [
        DownloadSegment(
          segmentId: 0,
          start: 0,
          end: record.totalBytes > 0 ? record.totalBytes - 1 : null,
          downloaded: record.downloadedBytes,
        ),
      ];
    }
    final live = _scheduler.liveSegments(downloadId);
    if (live != null) {
      return live
          .map(
            (s) => DownloadSegment(
              segmentId: s.segmentId,
              start: s.start,
              end: s.end,
              downloaded: s.downloaded,
            ),
          )
          .toList();
    }
    return _store
        .getSegments(downloadId)
        .map(
          (s) => DownloadSegment(
            segmentId: s.segmentId,
            start: s.start,
            end: s.end,
            downloaded: s.downloaded,
          ),
        )
        .toList();
  }

  Future<void>? _disposing;

  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _writer.beginShutdown();
    await _torrents?.shutdown();
    await _ytDlp?.shutdown();
    // Cancel ordinary subscriptions. A pending delete already removed
    // its row, but still needs the terminal event or stream closure even
    // if the shutdown deadline passed. It will close on process exit.
    final subs = [
      for (final entry in _ytDlpSubs.entries)
        if (!_ytDlpDeleting.containsKey(entry.key)) entry.value,
    ];
    _ytDlpSubs.clear();
    for (final sub in subs) {
      await sub.cancel();
    }
    // Signal cancellation before shutting down connections, including
    // requests whose headers have not arrived yet. Keep listening until
    // the scheduler settles any publication that had already started.
    final schedulerShutdown = _scheduler.dispose();
    _transport.close();
    await schedulerShutdown;
    await _schedulerSub?.cancel();
    _requestHeaders.clear();
    _ytDlpFormats.clear();
    _intentSeq.clear();
    _probeCache.clear();
    await _writer.dispose();
    await _events.close();
    await _toolsBusyEvents.close();
    _limiter.dispose();
    _storeClosed = true;
    try {
      _store.close();
    } finally {
      _databaseOwnership?.close();
    }
  }

  Future<ScheduledTask> _taskFactory(DownloadJob job) async {
    try {
      final sink = job.resumeExisting
          ? await FileChunkSink.openExisting(
              partialPath: job.partialPath!,
              filePath: p.join(job.directory, job.fileName),
              overwrite: job.overwrite,
            )
          : await FileChunkSink.create(
              directory: job.directory,
              fileName: job.fileName,
              partialPath: job.partialPath,
              overwrite: job.overwrite,
            );
      final task = DownloadTask(
        transport: _transport,
        sink: sink,
        url: Uri.parse(job.url),
        id: job.id,
        maxConnections: job.maxConnections,
        limiter: _limiter,
        priority: job.priority,
        resumeFrom: job.resumeFrom,
        resumeETag: job.resumeETag,
        resumeFinalUrl: job.resumeFinalUrl,
        cookie: job.cookie,
        referrer: job.referrer,
      );
      if (!_scheduler.isCurrentAttempt(job)) {
        // The sink creation awaited real IO, and the scheduler moved on
        // while it did: a retry replaced this attempt, or the engine is
        // shutting down. Registering the task now would take the row's
        // checkpoints away from the attempt that actually owns it (the
        // retry is already running and tracked), and _start is about to
        // throw this one away. Return it unregistered.
        //
        // Discard only the file created by this abandoned factory.
        // During Quit, or if the factory reopened a checkpoint, leave
        // it on disk for recovery instead.
        if (!_disposed && !job.resumeExisting) {
          await _discardSink(sink);
        }
        return ScheduledTask(task, sink);
      }
      _writer.track(
        task,
        directory: job.directory,
        fileName: job.fileName,
        priority: job.priority,
      );
      return ScheduledTask(
        task,
        sink,
        // The scheduler may throw this task away without running it (a
        // retry replaced the attempt, or the user cancelled while the
        // factory was building). Untrack it then: its snapshot says
        // queued with zero bytes, and every checkpoint tick would write
        // that over the row — a cancelled download came back as queued,
        // and the next startup downloaded it again.
        onAbandoned: () => _writer.untrack(job.id, task: task),
        publish:
            ({
              required expectedLength,
              required beforePublish,
              afterPublish,
            }) async {
              await sink.finish(
                expectedLength: expectedLength,
                beforePublish: beforePublish,
                afterPublish: afterPublish,
              );
            },
        beforePublish: (length) => _preparePublication(job.id, sink, length),
        afterPublish: () => _writer.complete(job.id),
      );
    } catch (e) {
      // The task never started, so no events will update the store.
      // Mark the record failed here so it does not stay queued forever
      // — unless the row is no longer ours to settle. The sink
      // creation awaited real IO, so in that window the user may have
      // cancelled the row (the scheduler announced cancelled for it, and
      // the failure of a start nobody waits for must not put Failed on
      // a row the user dismissed) or retried it (the retry owns the row
      // now and is running: writing failed here would settle it under
      // the retry).
      if (!_scheduler.isCurrentAttempt(job)) {
        rethrow;
      }
      final record = _store.getDownload(job.id);
      if (record != null && record.status != DownloadStatus.cancelled) {
        _store.upsertDownload(
          record.copyWith(
            status: DownloadStatus.failed,
            errorCode: e is DownloadError ? e.code : 'factory-failed',
            errorMessage: e is DownloadError ? e.message : e.toString(),
          ),
        );
      }
      rethrow;
    }
  }

  /// Closes the sink of a start that will never run, removing the file
  /// it opened. A created partial that nobody writes is an orphan: a
  /// retry creates its own exclusively and fails with `file-exists`.
  /// The close is not optional even if the delete throws — the sink
  /// holds an open handle.
  Future<void> _discardSink(ChunkSink sink) async {
    if (sink is FileChunkSink) {
      try {
        await sink.discard();
        return;
      } catch (e) {
        _log.warning('Could not discard an abandoned partial: $e');
      }
    }
    try {
      await sink.close();
    } catch (e) {
      _log.warning('Could not close an abandoned sink: $e');
    }
  }

  /// Resumes a yt-dlp record after a restart. If the tools are
  /// missing the record is marked failed with a clear error instead
  /// of staying queued forever. A pause, cancel or delete that landed
  /// while the tools were resolving wins: recovery started on its own,
  /// before the user could act, so their later action is the intent
  /// that must stick.
  Future<void> _resumeYtDlp(DownloadRecord record) async {
    if (_toolsMaintenance) return;
    return _withExternalOperation(() => _resumeYtDlpOperation(record));
  }

  Future<void> _resumeYtDlpOperation(DownloadRecord record) async {
    // Claim the recovery's intent synchronously, before its first
    // await. Recovery starts on its own at open, before the user can
    // act; any later pause, cancel, delete or start bumps the sequence
    // and wins.
    final seq = _claimIntent(record.id);
    final downloader = await _ytDlpDownloader();
    if (!_intentCurrent(record.id, seq)) {
      return;
    }
    final current = _liveRecord(record.id);
    if (current == null) {
      // Deleted while the tools were resolving.
      return;
    }
    if (current.status == DownloadStatus.paused ||
        _isTerminalStatus(current.status)) {
      // Paused, cancelled or finished in the meantime: leave it alone
      // rather than start a transfer the user already stopped.
      return;
    }
    if (downloader == null) {
      _store.upsertDownload(
        record.copyWith(
          status: DownloadStatus.failed,
          errorCode: 'external-tools-missing',
          errorMessage: 'ffmpeg and yt-dlp are required to download streams.',
        ),
      );
      // The UI learns state only from events, and the initial snapshot
      // showed this row queued: without this event it would sit there
      // as a download that never starts. A `failed` event (not just a
      // state change) is what carries the error message, so the row
      // does not show Failed with an empty reason.
      _events.add(
        DownloadEvent.failed(
          downloadId: record.id,
          code: 'external-tools-missing',
          message: 'ffmpeg and yt-dlp are required to download streams.',
        ),
      );
      return;
    }
    _startYtDlp(record, downloader);
  }

  void _recover() {
    _pruneHandoffs(DateTime.now().millisecondsSinceEpoch);
    _recoverPublications();
    // Seed the scheduler's id counter from every stored record, so a
    // generated id can never collide with a record recovery does not
    // re-enqueue. Recovery only re-enqueues non-terminal downloads;
    // with every download terminal the counter would restart at 0 and
    // the next retry (or new download) would overwrite dl-1, then
    // dl-2, and so on, with the retried file's data.
    for (final record in _store.listDownloads()) {
      _scheduler.reserveId(record.id);
      _reserveYtId(record.id);
    }
    // yt-dlp records are recovered separately: the segment-based
    // Recovery does not understand yt-dlp partials, so its decisions
    // for them would be wrong. A paused yt-dlp download stays paused;
    // a queued/downloading one is resumed through the downloader
    // (yt-dlp resumes from its partial when present). Terminal
    // records are left alone.
    final ytDlpRecords = _store.listNonTerminal().where(
      (record) => !_isTorrent(record.id) && _isYtDlpDownload(record),
    );
    final nativeDecisions = Recovery(_store).reconcile(
      include: (record) => !_isTorrent(record.id) && !_isYtDlpDownload(record),
    );
    for (final record in ytDlpRecords) {
      final paused = record.status == DownloadStatus.paused;
      if (record.status == DownloadStatus.completed ||
          record.status == DownloadStatus.failed ||
          record.status == DownloadStatus.cancelled) {
        continue;
      }
      _store.upsertDownload(
        record.copyWith(
          status: paused ? DownloadStatus.paused : DownloadStatus.queued,
        ),
      );
      if (!paused) {
        unawaited(_resumeYtDlp(record));
      }
    }
    for (final decision in nativeDecisions) {
      final record = decision.record;
      // A paused download is a deliberate user state, not a crash:
      // it is restored as a paused job so it does not start again on
      // restart. The resume/restart setup still applies, so resuming
      // it later resumes from the right place. Only queued and
      // downloading records resume automatically.
      final paused = record.status == DownloadStatus.paused;
      // Legacy destination-derived partials have no reliable ownership.
      // Leave those files untouched and start a new owned partial.
      final action =
          decision.action == RecoveryAction.resume &&
              !record.hasOwnedPartialPath
          ? RecoveryAction.restart
          : decision.action;
      switch (action) {
        case RecoveryAction.resume:
          _scheduler.enqueue(
            id: record.id,
            url: record.url,
            fileName: record.fileName,
            directory: record.directory,
            priority: record.priority,
            maxConnections: record.maxConnections,
            resumeFrom: decision.segments
                .map(
                  (s) => SegmentProgress(
                    segmentId: s.segmentId,
                    start: s.start,
                    end: s.end,
                    downloaded: s.downloaded,
                  ),
                )
                .toList(),
            resumeETag: record.eTag,
            resumeFinalUrl: switch (record.finalUrl) {
              final url? => Uri.tryParse(url),
              null => null,
            },
            partialPath: record.partialPath,
            overwrite: record.overwrite,
            resumeExisting: true,
            paused: paused,
          );
          if (!paused) {
            _store.upsertDownload(
              record.copyWith(status: DownloadStatus.queued),
            );
          }
        case RecoveryAction.restart:
          final partialPath = _newPartialPath(record.directory);
          // A blocking destination does not give us permission to
          // delete either file. Keep paused jobs parked; active jobs
          // report the conflict without starting a transfer.
          final blocked =
              !record.overwrite &&
              FileSystemEntity.typeSync(
                    record.destinationPath,
                    followLinks: false,
                  ) !=
                  FileSystemEntityType.notFound;
          if (blocked && !paused) {
            _store.upsertDownload(
              record.copyWith(
                status: DownloadStatus.failed,
                errorCode: 'file-exists',
                errorMessage:
                    'Destination already exists: ${record.destinationPath}',
              ),
            );
            break;
          }
          if (!blocked) _deleteOwnedPartial(record);
          _scheduler.enqueue(
            id: record.id,
            url: record.url,
            fileName: record.fileName,
            directory: record.directory,
            priority: record.priority,
            maxConnections: record.maxConnections,
            partialPath: partialPath,
            overwrite: record.overwrite,
            paused: paused,
          );
          _store.saveCheckpoint(
            record.copyWith(
              status: paused ? DownloadStatus.paused : DownloadStatus.queued,
              downloadedBytes: 0,
              totalBytes: -1,
              clearETag: true,
              partialPath: partialPath,
            ),
            const [],
          );
        case RecoveryAction.complete:
          break;
        case RecoveryAction.unrecoverable:
          _store.upsertDownload(
            record.copyWith(
              status: DownloadStatus.failed,
              errorCode: 'unrecoverable',
              errorMessage: decision.reason,
            ),
          );
      }
    }
  }

  void _updateStatus(String id, DownloadStatus status) {
    final record = _liveRecord(id);
    if (record != null) {
      _store.upsertDownload(record.copyWith(status: status));
    }
  }

  /// The stored record for [downloadId], or null once the engine has
  /// been disposed.
  ///
  /// Every action awaits at least once, and the app can quit during
  /// that await: [dispose] closes the store, so reading it afterwards
  /// throws out of a fire-and-forget UI action. A disposed engine has
  /// no row to act on, which is what null already means to the
  /// callers.
  DownloadRecord? _liveRecord(String downloadId) {
    if (_disposed) return null;
    return _store.getDownload(downloadId);
  }

  /// The stored record for [downloadId] while the store is still
  /// open, or null once [dispose] closed it.
  ///
  /// For event handlers only: they run after [_disposed] is set but
  /// before the store closes, and a terminal event of a finished run
  /// still has to settle its row (see [_onYtDlpEvent]). Unlike
  /// [_liveRecord], this does not pretend a disposing engine has no
  /// row — an action must not write one.
  DownloadRecord? _storedRecord(String downloadId) {
    if (_storeClosed) return null;
    return _store.getDownload(downloadId);
  }

  /// Records a new intent for [downloadId] and returns its sequence.
  ///
  /// Synchronous by design: every action calls this before its first
  /// await, so an action that is still resolving knows, the moment it
  /// resumes, whether a later action took the download over.
  int _claimIntent(String downloadId) {
    final next = (_intentSeq[downloadId] ?? 0) + 1;
    _intentSeq[downloadId] = next;
    return next;
  }

  /// True when [seq] is still the latest intent for [downloadId]: no
  /// pause, resume, cancel, retry, delete or recovery has been issued
  /// since. A finishing action that sees false must not touch the
  /// store, the output or the run: the newer action owns the outcome.
  bool _intentCurrent(String downloadId, int seq) =>
      _intentSeq[downloadId] == seq;

  void _throwIfDisposed() {
    if (_disposed) {
      throw StateError('PdmEngine disposed');
    }
  }

  bool _isTorrent(String id) => _store.torrentOutputIsDirectory(id) != null;

  void _rejectTorrentAction(String id) {
    _throwIfDisposed();
    if (_isTorrent(id)) {
      throw const DownloadError(
        'torrent-action-unavailable',
        'This action is not available for torrent downloads.',
      );
    }
  }

  DownloadInfo _infoFromRecord(DownloadRecord record) {
    final torrentDirectory = _store.torrentOutputIsDirectory(record.id);
    return DownloadInfo(
      id: record.id,
      url: torrentDirectory == null ? record.url : '',
      sourceKind: torrentDirectory == null
          ? DownloadSourceKind.http
          : DownloadSourceKind.torrent,
      outputIsDirectory: torrentDirectory ?? false,
      fileName: record.fileName,
      status: record.status,
      downloadedBytes: record.downloadedBytes,
      totalBytes: record.totalBytes,
      createdAt: record.createdAt,
      filePath: record.destinationPath,
      priority: record.priority,
      tags: record.tags,
      errorCode: record.errorCode,
      errorMessage: record.errorMessage,
    );
  }
}
