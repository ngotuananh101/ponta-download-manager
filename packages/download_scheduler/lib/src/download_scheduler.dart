import 'dart:async';

import 'package:download_api/download_api.dart';
import 'package:download_core/download_core.dart';
import 'package:download_limiter/download_limiter.dart';
import 'package:logging/logging.dart';

import 'download_job.dart';

export 'download_job.dart';

final _log = Logger('DownloadScheduler');

/// Publishes a completed attempt. The adapter may yield before the fence,
/// then must call `beforePublish` exactly once immediately before publication
/// and `afterPublish` synchronously after success, without yielding in between.
/// If the fence throws, the adapter must not publish.
typedef PublishDownload =
    Future<void> Function({
      required int expectedLength,
      required void Function() beforePublish,
      void Function()? afterPublish,
    });

/// A started task, its sink, and an optional publication adapter.
class ScheduledTask {
  const ScheduledTask(
    this.task,
    this.sink, {
    this.onAbandoned,
    this.publish,
    this.beforePublish,
    this.afterPublish,
  });

  final PublishDownload? publish;

  /// Persists any recovery information immediately before publishing.
  final void Function(int length)? beforePublish;

  /// Records the outcome before a delete can observe a published file
  /// with a nonterminal row. No async work belongs in this callback.
  final void Function()? afterPublish;

  final DownloadTask task;
  final ChunkSink sink;

  /// Called when the scheduler throws this task away without running
  /// it: a retry replaced the attempt while its factory was building,
  /// or the job was cancelled in that window. The task never runs, so
  /// any owner that started tracking its state (the checkpoint writer)
  /// has to drop it — its snapshot says queued with zero bytes, and
  /// keeping it rewrites the row it no longer owns.
  final void Function()? onAbandoned;
}

/// Builds the task (and its sink) for a job. The scheduler owns the
/// returned task until it reaches a terminal state.
typedef DownloadTaskFactory = Future<ScheduledTask> Function(DownloadJob job);

class _QueuedJob {
  _QueuedJob(
    this.job, {
    this.started,
    this.subscription,
    this.runStarted = false,
  });

  final DownloadJob job;
  final ScheduledTask? started;
  final StreamSubscription<DownloadEvent>? subscription;
  final bool runStarted;
  bool paused = false;
}

class _RunningJob {
  _RunningJob(
    this.job,
    this.started,
    this.subscription, {
    required this.runStarted,
  });

  final DownloadJob job;
  final ScheduledTask started;
  final StreamSubscription<DownloadEvent> subscription;

  /// False when the task was paused before its run() was ever called.
  final bool runStarted;
}

/// Runs downloads with a priority queue and a limit on concurrent
/// downloads (docs/architecture.md §8.3, §21.5). In-memory only:
/// persistence lives in download_recovery. Bandwidth limiting is
/// enforced when the scheduler is constructed with a limiter.
class DownloadScheduler {
  DownloadScheduler({
    required DownloadTaskFactory taskFactory,
    int maxConcurrent = 3,
    this.limiter,
  }) : _taskFactory = taskFactory,
       _maxConcurrent = maxConcurrent;

  /// Optional limiter, owned by the caller and shared with its task factory.
  final BandwidthLimiter? limiter;

  int get maxConcurrent => _maxConcurrent;

  int _maxConcurrent;
  final DownloadTaskFactory _taskFactory;

  final _pending = <_QueuedJob>[];
  final _running = <String, _RunningJob>{};
  final _pausedRunning = <String, _RunningJob>{};
  // Keyed by job.sequence, not by id: a retry enqueues a new attempt
  // for the same id while the aborted one may still be inside its
  // factory. Keyed by id, whichever attempt finished first consumed
  // the other's intents and announced cancelled over the live one.
  final _starting = <int>{};
  final _cancelledWhileStarting = <int>{};
  final _pausedWhileStarting = <int>{};
  // Ids whose attempt is inside its task factory right now. A retry
  // enqueued in that window must not start: the factory opens the
  // destination's .partial exclusively, and the replaced attempt has
  // not released it yet — the retry would fail `file-exists` before
  // its first request, and it is the retry that owns the row.
  final _building = <String>{};
  final _inFlight = <Future<void>>{};
  final _finalizing = <int, ScheduledTask>{};
  final _jobs = <String, DownloadJob>{};
  final _infos = <String, DownloadInfo>{};
  final _events = StreamController<DownloadEvent>.broadcast();
  var _counter = 0;
  var _sequence = 0;
  var _disposed = false;

  /// All task events plus scheduler lifecycle events, in order.
  Stream<DownloadEvent> get events => _events.stream;

  /// Latest known info for every download, in enqueue order.
  List<DownloadInfo> get downloads => List.of(_infos.values);

  /// Live per-segment progress for a download the scheduler currently
  /// holds (running or paused). Null when the download is not held
  /// (queued but not started, or finished), so the caller falls back
  /// to the checkpointed segments in the store.
  List<SegmentProgress>? liveSegments(String downloadId) {
    final running = _running[downloadId];
    if (running != null) {
      return running.started.task.segments;
    }
    final paused = _pausedRunning[downloadId];
    if (paused != null) {
      return paused.started.task.segments;
    }
    return null;
  }

  /// Advances the id counter past [id] (e.g. 'dl-7'), so a later
  /// generated id never collides with an id that already exists.
  /// Recovery only re-enqueues non-terminal downloads, so on engine
  /// open the counter must also be seeded from the terminal records
  /// in the store, or the next generated id would overwrite one.
  void reserveId(String id) {
    final match = RegExp(r'^dl-(\d+)$').firstMatch(id);
    if (match != null) {
      final n = int.parse(match.group(1)!);
      if (n >= _counter) {
        _counter = n + 1;
      }
    }
  }

  /// Allocates an ID before enqueueing, so the owner can persist the job.
  String nextDownloadId() => 'dl-${++_counter}';

  /// Enqueues a download and returns its id. Starts it right away when
  /// a slot is free.
  String enqueue({
    required String url,
    required String fileName,
    String directory = '.',
    int priority = 0,
    int maxConnections = 4,
    String? id,
    List<SegmentProgress> resumeFrom = const [],
    String? resumeETag,
    Uri? resumeFinalUrl,
    String? partialPath,
    bool resumeExisting = false,
    bool overwrite = false,
    String? cookie,
    String? referrer,
    // Starts the job paused: it sits in the pending queue and _pump()
    // skips it until resume(id) un-pauses it. Used by startup recovery
    // for downloads the user had paused.
    bool paused = false,
  }) {
    _throwIfDisposed();
    final jobId = id ?? nextDownloadId();
    if (id != null) reserveId(id);
    final job = DownloadJob(
      id: jobId,
      url: url,
      fileName: fileName,
      directory: directory,
      priority: priority,
      maxConnections: maxConnections,
      sequence: ++_sequence,
      resumeFrom: resumeFrom,
      resumeETag: resumeETag,
      resumeFinalUrl: resumeFinalUrl,
      partialPath: partialPath,
      resumeExisting: resumeExisting,
      overwrite: overwrite,
      cookie: cookie,
      referrer: referrer,
    );
    // A new attempt for an id means the user (or a failover) replaced
    // whatever that id was doing. Two shapes survive that replacement
    // otherwise. A paused attempt waits for a resume: parked in
    // _pausedRunning with its task and sink alive, or in _pending with
    // its paused flag — a download created paused never leaves the
    // queue, and neither does one paused while it waited for a slot —
    // and a later resume() runs it over the file the retry owns. An
    // unpaused one can still be in _pending instead: its slot is taken
    // (or its id is being built), so it waits behind the retry, and
    // when the slot frees it starts a second transfer of the same
    // file.
    final replaced = _pausedRunning.remove(jobId);
    if (replaced != null) {
      // Stop listening before cancelling the task. task.cancel() only
      // raises a flag; the cancelled event it produces is delivered in
      // a later microtask, and the UI learns state only from events —
      // one delivered here would put the row on Cancelled while the
      // new attempt is already transferring.
      unawaited(replaced.subscription.cancel());
      // Either way the task no longer owns the id, so its owner must
      // stop tracking it: a task that ran keeps checkpointing until it
      // is told otherwise, and cancelling it makes it emit cancelled —
      // which the owner would write to the row the new attempt now
      // owns.
      replaced.started.onAbandoned?.call();
      if (replaced.runStarted) {
        // run() is live: cancelling it stops the transfer.
        replaced.started.task.cancel();
      } else {
        // run() was never called, so the task emits nothing: close the
        // sink it opened.
        unawaited(replaced.started.sink.close());
      }
    }
    for (final queued in _pending.where((q) => q.job.id == jobId).toList()) {
      _pending.remove(queued);
      _discardQueued(queued);
    }
    _jobs[job.id] = job;
    _infos[job.id] = DownloadInfo(
      id: job.id,
      url: url,
      fileName: fileName,
      status: paused ? DownloadStatus.paused : DownloadStatus.queued,
      totalBytes: -1,
    );
    final queued = _QueuedJob(job)..paused = paused;
    _pending.add(queued);
    _emit(
      DownloadEvent.stateChanged(
        downloadId: job.id,
        status: paused ? DownloadStatus.paused : DownloadStatus.queued,
      ),
    );
    _pump();
    return job.id;
  }

  /// The attempt for [id] whose factory is still building, or null.
  ///
  /// A retry replaces [_jobs] with a new attempt and starts it right
  /// away; while the aborted attempt is still inside its factory both
  /// are in [_starting], and the one the user is acting on is the
  /// newest — the one [_jobs] points at.
  DownloadJob? _startingAttempt(String id) {
    final job = _jobs[id];
    if (job == null || !_starting.contains(job.sequence)) {
      return null;
    }
    return job;
  }

  /// True when a newer attempt replaced [job] for the same id (a retry
  /// enqueued while this attempt was still building). The aborted
  /// attempt must then touch nothing the retry owns.
  bool _superseded(DownloadJob job) => _jobs[job.id]?.sequence != job.sequence;

  /// True while [job] is still the attempt the scheduler will act on.
  ///
  /// A task factory awaits real work (the engine opens a file), so the
  /// job it was handed can be replaced by a retry before the factory
  /// returns. The engine registers the task with its checkpoint writer
  /// inside that window; registering an already-superseded attempt
  /// would take the row over from the retry that owns it. The factory
  /// asks this after its await, before it touches any shared state.
  ///
  /// A cancelled start is not current either: the scheduler will throw
  /// the built task away, and registering it would rewrite the row the
  /// cancel settled — or, after a delete, put the deleted row back.
  bool isCurrentAttempt(DownloadJob job) =>
      !_disposed &&
      !_superseded(job) &&
      !_cancelledWhileStarting.contains(job.sequence);

  /// Pauses a running download (freeing its slot) or a queued one.
  void pause(String id) {
    _throwIfDisposed();
    final running = _running.remove(id);
    if (running != null) {
      running.started.task.pause();
      _pausedRunning[id] = running;
      _pump();
      return;
    }
    if (_pausedRunning.containsKey(id)) {
      return;
    }
    final starting = _startingAttempt(id);
    if (starting != null) {
      // The factory is still building the task, so the job cannot be
      // parked in _pausedRunning yet. Record the intent and tell the
      // consumer now: _start parks the job without emitting (no other
      // event would follow until a resume), so a silent intent would
      // leave the row showing Queued for a download that will not run.
      _pausedWhileStarting.add(starting.sequence);
      final info = _infos[id];
      if (info != null) {
        _infos[id] = info.copyWith(status: DownloadStatus.paused);
      }
      _emit(
        DownloadEvent.stateChanged(
          downloadId: id,
          status: DownloadStatus.paused,
        ),
      );
      return;
    }
    final queued = _findPending(id);
    if (queued != null && !queued.paused) {
      queued.paused = true;
      final info = _infos[id];
      if (info != null) {
        _infos[id] = info.copyWith(status: DownloadStatus.paused);
      }
      _emit(
        DownloadEvent.stateChanged(
          downloadId: id,
          status: DownloadStatus.paused,
        ),
      );
    }
  }

  /// Changes the priority of a queued or paused download. A running
  /// download keeps the priority it started with.
  void setPriority(String id, int priority) {
    _throwIfDisposed();
    final queuedIndex = _pending.indexWhere((q) => q.job.id == id);
    if (queuedIndex != -1) {
      final queued = _pending[queuedIndex];
      _pending[queuedIndex] = _QueuedJob(
        _withPriority(queued.job, priority),
        started: queued.started,
        subscription: queued.subscription,
        runStarted: queued.runStarted,
      )..paused = queued.paused;
      _jobs[id] = _pending[queuedIndex].job;
      _pump();
      return;
    }
    final paused = _pausedRunning[id];
    if (paused != null) {
      _pausedRunning[id] = _RunningJob(
        _withPriority(paused.job, priority),
        paused.started,
        paused.subscription,
        runStarted: paused.runStarted,
      );
      _jobs[id] = _pausedRunning[id]!.job;
    }
  }

  DownloadJob _withPriority(DownloadJob job, int priority) {
    return DownloadJob(
      id: job.id,
      url: job.url,
      fileName: job.fileName,
      directory: job.directory,
      priority: priority,
      maxConnections: job.maxConnections,
      sequence: job.sequence,
      resumeFrom: job.resumeFrom,
      resumeETag: job.resumeETag,
      resumeFinalUrl: job.resumeFinalUrl,
      partialPath: job.partialPath,
      resumeExisting: job.resumeExisting,
      overwrite: job.overwrite,
      cookie: job.cookie,
      referrer: job.referrer,
    );
  }

  /// Resumes a paused download. It re-enters the queue and starts when
  /// a slot is free.
  void resume(String id) {
    _throwIfDisposed();
    // A pause that landed while the task was still being built is
    // recorded as an intent, not as a job in _pausedRunning, so the
    // branches below cannot see it. Dropping it here is what makes the
    // resume effective: _start parks the job when the flag is still
    // set, and nothing else would ever start it again.
    final starting = _startingAttempt(id);
    if (starting != null && _pausedWhileStarting.remove(starting.sequence)) {
      final info = _infos[id];
      if (info != null) {
        _infos[id] = info.copyWith(status: DownloadStatus.queued);
      }
      _emit(
        DownloadEvent.stateChanged(
          downloadId: id,
          status: DownloadStatus.queued,
        ),
      );
      return;
    }
    final paused = _pausedRunning.remove(id);
    if (paused != null) {
      _pending.add(
        _QueuedJob(
          paused.job,
          started: paused.started,
          subscription: paused.subscription,
          runStarted: paused.runStarted,
        ),
      );
      // Announce the move back to the queue. A consumer sees the state
      // only from these events, so without it a row stayed Paused until
      // the job actually started: never when the slots were full, and
      // late even with a free slot (the task's own queued status is a
      // no-op). The _pending branch below emits for the same reason.
      final info = _infos[id];
      if (info != null) {
        _infos[id] = info.copyWith(status: DownloadStatus.queued);
      }
      _emit(
        DownloadEvent.stateChanged(
          downloadId: id,
          status: DownloadStatus.queued,
        ),
      );
      _pump();
      return;
    }
    final queued = _findPending(id);
    if (queued != null && queued.paused) {
      queued.paused = false;
      final info = _infos[id];
      if (info != null) {
        _infos[id] = info.copyWith(status: DownloadStatus.queued);
      }
      _emit(
        DownloadEvent.stateChanged(
          downloadId: id,
          status: DownloadStatus.queued,
        ),
      );
      _pump();
    }
  }

  /// Cancels a download in any state. A running task is cancelled
  /// through the task itself; its completion handler settles the rest.
  void cancel(String id) {
    _throwIfDisposed();
    final job = _jobs[id];
    final finalizing = job == null ? null : _finalizing.remove(job.sequence);
    if (job != null && finalizing != null) {
      finalizing.onAbandoned?.call();
      _markCancelled(job);
      return;
    }
    final running = _running[id] ?? _pausedRunning[id];
    if (running != null) {
      if (running.runStarted) {
        running.started.task.cancel();
      } else {
        _pausedRunning.remove(id);
        unawaited(running.subscription.cancel());
        unawaited(running.started.sink.close());
        // The task was built but run() was never called: it is
        // discarded exactly like an abandoned start, so its owner has
        // to stop tracking it.
        running.started.onAbandoned?.call();
        _markCancelled(running.job);
        _pump();
      }
      return;
    }
    final starting = _startingAttempt(id);
    if (starting != null) {
      _cancelledWhileStarting.add(starting.sequence);
      _markCancelled(starting);
      return;
    }
    final queued = _findPending(id);
    if (queued != null) {
      _pending.remove(queued);
      _discardQueued(queued);
      _markCancelled(queued.job);
    }
  }

  /// Pauses every running and queued download.
  void pauseAll() {
    _throwIfDisposed();
    for (final queued in _pending) {
      if (!queued.paused) {
        queued.paused = true;
        final info = _infos[queued.job.id];
        if (info != null) {
          _infos[queued.job.id] = info.copyWith(status: DownloadStatus.paused);
        }
        _emit(
          DownloadEvent.stateChanged(
            downloadId: queued.job.id,
            status: DownloadStatus.paused,
          ),
        );
      }
    }
    for (final id in _running.keys.toList()) {
      pause(id);
    }
  }

  /// Resumes every paused download.
  void resumeAll() {
    _throwIfDisposed();
    for (final id in _pausedRunning.keys.toList()) {
      resume(id);
    }
    for (final queued in _pending.where((q) => q.paused).toList()) {
      resume(queued.job.id);
    }
  }

  /// Changes the global bandwidth limit at runtime. No-op without
  /// a limiter.
  void setGlobalBandwidthLimit(int? bytesPerSecond) {
    limiter?.setGlobalLimit(bytesPerSecond);
  }

  /// Changes the per-download bandwidth limit at runtime. No-op
  /// without a limiter.
  void setPerDownloadBandwidthLimit(int? bytesPerSecond) {
    limiter?.setPerDownloadLimit(bytesPerSecond);
  }

  /// Changes the concurrent-download limit and starts queued jobs when
  /// the limit grows.
  void setMaxConcurrent(int value) {
    _throwIfDisposed();
    if (value < 1) {
      throw ArgumentError.value(value, 'maxConcurrent', 'must be >= 1');
    }
    _maxConcurrent = value;
    _pump();
  }

  void _trackWork(Future<void> work) {
    _inFlight.add(work);
    unawaited(
      work.then<void>(
        (_) => _inFlight.remove(work),
        onError: (Object error, StackTrace stack) {
          _inFlight.remove(work);
          _log.warning('Scheduler work did not settle cleanly', error, stack);
        },
      ),
    );
  }

  /// Cancels work and waits for file operations to settle before closing.
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    final jobs = <_RunningJob>[..._running.values, ..._pausedRunning.values];
    final pendingStarted = _pending.where((q) => q.started != null).toList();
    _running.clear();
    _pausedRunning.clear();
    _pending.clear();
    _starting.clear();
    _building.clear();
    for (final running in jobs) {
      unawaited(running.subscription.cancel());
      if (running.runStarted) {
        running.started.task.cancel();
      } else {
        _trackWork(running.started.sink.close());
        // Never ran: discarding it is the same as an abandoned start,
        // so its owner must stop tracking it.
        running.started.onAbandoned?.call();
      }
    }
    for (final queued in pendingStarted) {
      unawaited(queued.subscription!.cancel());
      if (queued.runStarted) {
        queued.started!.task.cancel();
      } else {
        _trackWork(queued.started!.sink.close());
        queued.started!.onAbandoned?.call();
      }
    }
    // _trackWork has already attached error reporting to each future.
    await Future.wait(
      _inFlight.toList().map(
        (work) => work.catchError((Object _, StackTrace _) {}),
      ),
    );
    await _events.close();
  }

  void _pump() {
    if (_disposed) {
      return;
    }
    _pending.sort((a, b) {
      final byPriority = b.job.priority.compareTo(a.job.priority);
      if (byPriority != 0) {
        return byPriority;
      }
      return a.job.sequence.compareTo(b.job.sequence);
    });
    while (_running.length + _starting.length < _maxConcurrent) {
      final next = _nextStartableIndex();
      if (next == -1) {
        return;
      }
      final queued = _pending.removeAt(next);
      _trackWork(_start(queued));
    }
  }

  /// Index of the first pending job that may start, or -1. A paused
  /// job waits for a resume, and one whose id has an attempt inside its
  /// factory waits for that attempt to leave it: starting both at once
  /// races them for the same partial file. That waiting job is always
  /// the newer attempt — enqueue() drops every older one — so the
  /// attempt it waits on is superseded, and _start's superseded branch
  /// pumps once the gate clears. The only limit on starting jobs is
  /// maxConcurrent (see _pump): there is no total connection cap.
  int _nextStartableIndex() {
    for (var i = 0; i < _pending.length; i++) {
      final job = _pending[i].job;
      if (!_pending[i].paused && !_building.contains(job.id)) {
        return i;
      }
    }
    return -1;
  }

  Future<void> _start(_QueuedJob queued) async {
    final job = queued.job;
    _starting.add(job.sequence);
    try {
      final started = queued.started;
      if (started == null) {
        final ScheduledTask built;
        _building.add(job.id);
        try {
          built = await _taskFactory(job);
        } finally {
          _building.remove(job.id);
        }
        if (_disposed) {
          _starting.remove(job.sequence);
          built.onAbandoned?.call();
          await built.sink.close();
          return;
        }
        if (_superseded(job)) {
          // A retry replaced this attempt while its factory was
          // building: the retry is the only run for this id, and this
          // task must never start. Running it would download the same
          // file a second time and register itself over the retry's
          // run.
          _starting.remove(job.sequence);
          _pausedWhileStarting.remove(job.sequence);
          _cancelledWhileStarting.remove(job.sequence);
          built.onAbandoned?.call();
          await built.sink.close();
          // This attempt held a slot until the factory resolved it. The
          // retry that replaced it is usually still in _pending (a full
          // maxConcurrent means it could not start while this attempt
          // was building), and nothing else will come along to start
          // it: without _pump() it waits forever with no task and no
          // event.
          _pump();
          return;
        }
        if (_cancelledWhileStarting.remove(job.sequence)) {
          _starting.remove(job.sequence);
          // The job was settled as cancelled; a pause intent that
          // arrived before the cancel belongs to a job that will never
          // be parked. Leaving it set parks the next attempt for the
          // same id (a retry) as paused, with no start and no event.
          _pausedWhileStarting.remove(job.sequence);
          built.onAbandoned?.call();
          await built.sink.close();
          // A retry issued while this attempt was building already
          // replaced it: its queued (and possibly downloading) events
          // came after the cancel, so announcing cancelled now would
          // put the row on Cancelled under the retry's live download.
          if (!_superseded(job)) {
            _markCancelled(job);
          }
          _pump();
          return;
        }
        final subscription = built.task.events.listen(_onTaskEvent);
        if (_pausedWhileStarting.remove(job.sequence)) {
          _pausedRunning[job.id] = _RunningJob(
            job,
            built,
            subscription,
            runStarted: false,
          );
          _starting.remove(job.sequence);
          _pump();
          return;
        }
        _running[job.id] = _RunningJob(
          job,
          built,
          subscription,
          runStarted: true,
        );
        _starting.remove(job.sequence);
        _trackWork(
          built.task.run().then(
            (info) => _onTaskDone(job, info),
            onError: (Object e) => _onTaskError(job, e),
          ),
        );
      } else {
        // run() is called right below, so the entry must say so: a job
        // parked before its run is resumed with runStarted false, and
        // keeping that value would make cancel() treat a live task as
        // never-started — it would close the sink underneath it and
        // never call task.cancel().
        final running = _RunningJob(
          job,
          started,
          queued.subscription!,
          runStarted: true,
        );
        _running[job.id] = running;
        _starting.remove(job.sequence);
        if (queued.runStarted) {
          started.task.resume();
        } else {
          _trackWork(
            started.task.run().then(
              (info) => _onTaskDone(job, info),
              onError: (Object e) => _onTaskError(job, e),
            ),
          );
        }
      }
    } catch (e) {
      _starting.remove(job.sequence);
      // A pause that landed while the task was being built must not
      // survive the failed start: the flag is consumed here, or the
      // next attempt for the same id would be parked as paused even
      // though nobody paused it.
      _pausedWhileStarting.remove(job.sequence);
      if (_cancelledWhileStarting.remove(job.sequence)) {
        // The retry that replaced this attempt owns the row now: its
        // queued event came after the cancel, so a cancelled event
        // here would leave the UI on Cancelled mid-download.
        if (!_superseded(job)) {
          _markCancelled(job);
        }
      } else if (!_superseded(job)) {
        _failJob(job, e);
      }
      _pump();
    }
  }

  void _onTaskEvent(DownloadEvent event) {
    if (_disposed) {
      return;
    }
    // The task reports completion before the scheduler finished the
    // sink (renamed the partial file to its final path): it emits both
    // stateChanged(completed) and the completed event. Hold both back;
    // _onTaskDone emits them once the file is final, so a consumer
    // acting on either can rely on the file existing.
    final forward = event.when(
      progress: (downloadId, downloadedBytes, totalBytes, bytesPerSecond) {
        final info = _infos[downloadId];
        if (info != null) {
          _infos[downloadId] = info.copyWith(
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond,
          );
        }
        return true;
      },
      stateChanged: (downloadId, status) {
        // The task sets its status to completed (and emits the
        // completed event) before the scheduler finished the sink.
        // Hold the completed state change back entirely — including
        // the downloads snapshot — so nothing ever reports a download
        // as completed before its file is final.
        if (status == DownloadStatus.completed) {
          return false;
        }
        final info = _infos[downloadId];
        if (info != null) {
          _infos[downloadId] = info.copyWith(status: status);
        }
        return true;
      },
      completed: (downloadId, filePath) {
        // Held back until _onTaskDone finishes the sink; the snapshot
        // must not claim completed before the file is final either.
        return false;
      },
      failed: (downloadId, code, message) {
        final info = _infos[downloadId];
        if (info != null) {
          _infos[downloadId] = info.copyWith(status: DownloadStatus.failed);
        }
        return true;
      },
    );
    if (forward) {
      _emit(event);
    }
  }

  Future<void> _onTaskDone(DownloadJob job, DownloadInfo info) async {
    // As in _onTaskError: only this attempt's entry is ours to settle.
    // The task reports completion before its run() future resolves, so
    // a consumer acting on that event (a retry, the engine's failover)
    // may already have enqueued — and started — an attempt in its
    // place. Removing and reporting by id alone settled the running
    // replacement, and its own sink was never finished.
    final entry = _running[job.id] ?? _pausedRunning[job.id];
    // The entry in _running can still be ours while the id is not: a
    // replacement enqueued with every slot taken waits in _pending, and
    // _jobs (which _superseded reads) already points at it. Reporting
    // completed here would finish a job that has not started.
    final superseded = _superseded(job);
    final ownsEntry =
        !superseded && entry != null && entry.job.sequence == job.sequence;
    if (ownsEntry) {
      (_running.containsKey(job.id) ? _running : _pausedRunning).remove(job.id);
      unawaited(
        Future<void>.delayed(Duration.zero, () => entry.subscription.cancel()),
      );
    } else if (entry != null && entry.job.sequence == job.sequence) {
      // Superseded, but the entry is still this attempt's own: drop it
      // so the replacement's start can take the slot, without settling
      // the row.
      (_running.containsKey(job.id) ? _running : _pausedRunning).remove(job.id);
      unawaited(
        Future<void>.delayed(Duration.zero, () => entry.subscription.cancel()),
      );
    }
    if (!ownsEntry) {
      // A newer attempt owns the id and its own terminal event. The
      // slot is free again, so pump.
      _pump();
      return;
    }
    if (info.status == DownloadStatus.completed) {
      final sink = entry.started.sink;
      final publish = entry.started.publish;
      if (publish != null) {
        _finalizing[job.sequence] = entry.started;
        var publicationStarted = false;
        try {
          await publish(
            expectedLength: info.downloadedBytes,
            beforePublish: () {
              // Filesystem work above this fence can yield to cancel or
              // retry. From here to publication the sink is synchronous.
              if (_superseded(job) ||
                  _finalizing.remove(job.sequence) == null) {
                throw const DownloadError(
                  'finish-superseded',
                  'Download was stopped or replaced',
                );
              }
              publicationStarted = true;
              entry.started.beforePublish?.call(info.downloadedBytes);
            },
            afterPublish: entry.started.afterPublish,
          );
        } catch (e) {
          if (_superseded(job) ||
              (!publicationStarted && !_finalizing.containsKey(job.sequence))) {
            _pump();
            return;
          }
          _infos[job.id] = info.copyWith(
            status: DownloadStatus.failed,
            fileName: job.fileName,
          );
          _emit(
            DownloadEvent.failed(
              downloadId: job.id,
              code: e is DownloadError ? e.code : 'finish-failed',
              message: e is DownloadError ? e.message : e.toString(),
            ),
          );
          _pump();
          return;
        } finally {
          _finalizing.remove(job.sequence);
        }
      }
      // A replacement can take the row while the publisher awaits I/O.
      // The old result must not complete its replacement or its checkpoint.
      if (_superseded(job)) {
        _pump();
        return;
      }
      // Only now is the file final: report completed in the snapshot
      // and emit the terminal events together.
      _infos[job.id] = info.copyWith(fileName: job.fileName);
      // Publication may have begun just before Quit. The event stream
      // stays open until in-flight work settles, so its owner can persist
      // this result instead of treating the published file as unrelated.
      _events.add(
        DownloadEvent.stateChanged(
          downloadId: job.id,
          status: DownloadStatus.completed,
        ),
      );
      _events.add(
        DownloadEvent.completed(
          downloadId: job.id,
          filePath: sink.filePath ?? '',
        ),
      );
    } else {
      _infos[job.id] = info.copyWith(fileName: job.fileName);
    }
    _pump();
  }

  void _onTaskError(DownloadJob job, Object error) {
    // Remove only this attempt's entry, wherever it is parked. A
    // consumer of the failed event (the engine's mirror failover, or a
    // retry) may already have enqueued a replacement for the same id —
    // and that replacement can be running by now, because a task
    // reports its failure before its run() future completes. Removing
    // by id alone threw the live attempt away, so its sink was never
    // finished and the row was marked failed while the new task kept
    // transferring.
    //
    // The entry may also be in _pausedRunning: pausing moves it there
    // while the task is still unwinding its in-flight request, and the
    // failure lands afterwards. Leaving that entry means a dead task
    // stays parked as resumable, and resume() re-enters it in the queue
    // to run() a task whose stream has already closed.
    final entry = _running[job.id] ?? _pausedRunning[job.id];
    final ownsEntry = entry != null && entry.job.sequence == job.sequence;
    if (ownsEntry) {
      (_running.containsKey(job.id) ? _running : _pausedRunning).remove(job.id);
      unawaited(
        Future<void>.delayed(Duration.zero, () => entry.subscription.cancel()),
      );
    }
    if (!_superseded(job)) {
      // The row is still this attempt's to settle. When a newer attempt
      // replaced it (it may still be building, so not visible in
      // _running yet), that attempt owns the status and announces its
      // own outcome.
      final info = _infos[job.id];
      if (info != null) {
        _infos[job.id] = info.copyWith(status: DownloadStatus.failed);
      }
    }
    _log.warning('Download ${job.id} failed: $error');
    _pump();
  }

  void _failJob(DownloadJob job, Object error) {
    final downloadError = error is DownloadError
        ? error
        : DownloadError('internal', error.toString());
    final info = _infos[job.id];
    if (info != null) {
      _infos[job.id] = info.copyWith(status: DownloadStatus.failed);
    }
    _emit(
      DownloadEvent.failed(
        downloadId: job.id,
        code: downloadError.code,
        message: downloadError.message,
      ),
    );
  }

  void _markCancelled(DownloadJob job) {
    final info = _infos[job.id];
    if (info != null) {
      _infos[job.id] = info.copyWith(status: DownloadStatus.cancelled);
    }
    _emit(
      DownloadEvent.stateChanged(
        downloadId: job.id,
        status: DownloadStatus.cancelled,
      ),
    );
  }

  void _emit(DownloadEvent event) {
    if (_disposed) {
      return;
    }
    _events.add(event);
  }

  void _throwIfDisposed() {
    if (_disposed) {
      throw StateError('DownloadScheduler is disposed');
    }
  }

  _QueuedJob? _findPending(String id) {
    for (final queued in _pending) {
      if (queued.job.id == id) {
        return queued;
      }
    }
    return null;
  }

  /// Drops a queued attempt that will never start. One whose task was
  /// already built (paused after its start was cancelled, then retried)
  /// still holds a subscription and a sink; a never-built one holds
  /// nothing.
  void _discardQueued(_QueuedJob queued) {
    final started = queued.started;
    if (started == null) {
      return;
    }
    unawaited(queued.subscription?.cancel());
    started.task.cancel();
    if (queued.runStarted) {
      // A built task that already ran owns its own terminal event.
      return;
    }
    // task.cancel() emits nothing before run(), and this task will
    // never run: it is discarded, so its owner must stop tracking it.
    unawaited(started.sink.close());
    started.onAbandoned?.call();
  }
}
