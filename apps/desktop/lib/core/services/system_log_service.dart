import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'system_log_state.dart';

/// Local, opt-in diagnostics. Never records response bodies or request headers.
///
/// The persisted preference (whether the user wants logging) and the runtime
/// state (whether records are actually being written) are separate: a write
/// failure stops logging for this session but never edits the preference.
class SystemLogService {
  SystemLogService({
    required this.directory,
    this.maxFileBytes = 2 * 1024 * 1024,
    this.maxRecordBytes = 8 * 1024,
  }) {
    if (maxRecordBytes < 64 || maxFileBytes < maxRecordBytes) {
      throw ArgumentError('Log limits must fit at least one record');
    }
  }

  final String directory;
  final int maxFileBytes;
  final int maxRecordBytes;
  String get filePath => p.join(directory, 'system.log');
  bool get enabled => _subscription != null;

  /// The last runtime failure, or null after a clean (re)enable.
  String? get lastError => _state.error;

  /// Assigning an error publishes it without touching the preference; the
  /// provider uses this when logging cannot be enabled at startup.
  set lastError(String? value) => _publish(active: _state.active, error: value);

  SystemLogState _state = const SystemLogState(active: false);

  /// The runtime state (active plus the last error), separate from the
  /// persisted preference.
  SystemLogState get state => _state;

  /// A listenable view for widgets; it never edits the Settings draft.
  late final SystemLogStatus _status = SystemLogStatus(() => _state);
  SystemLogStatus get status => _status;

  StreamSubscription<LogRecord>? _subscription;
  Level? _previousLevel;
  Future<void> _pending = Future.value();
  Future<void>? _disposeFuture;
  var _statusDisposed = false;
  var _queuedBytes = 0;

  void _publish({required bool active, String? error}) {
    final next = SystemLogState(active: active, error: error);
    if (next == _state) return;
    _state = next;
    // A queued write may fail while dispose is draining it. Updating the
    // state stays safe, but notifying a disposed ChangeNotifier asserts and
    // would reject the flush.
    if (!_statusDisposed) _status.refresh();
  }

  void setEnabled(bool value) {
    if (value == enabled) return;
    if (!value) {
      final subscription = _subscription;
      _subscription = null;
      if (subscription != null) unawaited(subscription.cancel());
      if (_previousLevel != null) Logger.root.level = _previousLevel!;
      _previousLevel = null;
      // Keep a runtime error visible: the user must still see why logging
      // stopped before a later Save re-enables it.
      _publish(active: false, error: _state.error);
      return;
    }
    // Fail synchronously so a settings save can roll back before publishing.
    Directory(directory).createSync(recursive: true);
    File(filePath).openSync(mode: FileMode.append).closeSync();
    _previousLevel = Logger.root.level;
    Logger.root.level = Level.FINE;
    _subscription = Logger.root.onRecord.listen(_record);
    // A successful (re)enable proves the destination works and clears the
    // previous session error.
    _publish(active: true, error: null);
    Logger('SystemLog').info('System logging enabled');
  }

  void _record(LogRecord record) {
    final details = [
      record.message,
      if (record.error != null) '${record.error}',
      if (record.stackTrace != null) '${record.stackTrace}',
    ].join('\n');
    final text =
        '${record.time.toUtc().toIso8601String()} '
        '[${record.level.name}] ${record.loggerName}: ${_redact(details)}\n';
    var bytes = utf8.encode(text);
    if (bytes.length > maxRecordBytes) {
      final prefix = utf8.decode(
        bytes.sublist(0, maxRecordBytes - 24),
        allowMalformed: true,
      );
      bytes = utf8.encode('$prefix [truncated]\n');
    }
    // Keep logging from building an unbounded queue on a slow disk.
    if (_queuedBytes + bytes.length > 512 * 1024) return;
    _queuedBytes += bytes.length;
    _pending = _pending
        .then((_) async {
          if (lastError != null) return;
          final file = File(filePath);
          final size = await file.exists() ? await file.length() : 0;
          if (size + bytes.length > maxFileBytes) await _rotate();
          await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
        })
        .catchError((Object error) {
          _publish(active: false, error: 'Could not write system log: $error');
          // Stop this session's writes; the persisted preference is untouched so
          // the next launch can retry it and the Settings UI can offer a Save.
          setEnabled(false);
        })
        .whenComplete(() => _queuedBytes -= bytes.length);
  }

  Future<void> _rotate() async {
    final oldest = File('$filePath.3');
    if (await oldest.exists()) await oldest.delete();
    for (var i = 2; i >= 0; i--) {
      final file = File(i == 0 ? filePath : '$filePath.$i');
      if (await file.exists()) await file.rename('$filePath.${i + 1}');
    }
  }

  /// Flush before quitting; disabling retains already queued diagnostics.
  Future<void> flush() => _pending;

  /// Stops logging, flushes queued records, and releases the status
  /// notifier. Safe to call twice; awaiting the returned future waits for the
  /// final writes.
  Future<void> dispose() {
    final existing = _disposeFuture;
    if (existing != null) return existing;
    setEnabled(false);
    // The notifier is released synchronously even if callers only await later.
    _statusDisposed = true;
    _status.dispose();
    return _disposeFuture = flush();
  }

  String _redact(String text) {
    var result = text.replaceAllMapped(
      RegExp(r'https?://[^\s<>"\x27]+', caseSensitive: false),
      (match) {
        final uri = Uri.tryParse(match[0]!);
        if (uri == null || !uri.hasAuthority) return '[redacted-url]';
        // All query values can contain signed credentials, not just named tokens.
        final query = uri.hasQuery ? '?[redacted-query]' : '';
        return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}${uri.path}$query';
      },
    );
    result = result.replaceAllMapped(
      RegExp(
        r'(cookie|set-cookie|authorization|proxy-authorization)\s*[:=][^\r\n]*',
        caseSensitive: false,
      ),
      (match) => '${match[1]}: [redacted]',
    );
    return result;
  }
}
