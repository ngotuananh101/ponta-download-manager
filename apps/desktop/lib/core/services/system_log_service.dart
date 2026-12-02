import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

/// Local, opt-in diagnostics. Never records response bodies or request headers.
class SystemLogService {
  SystemLogService({required this.directory,
      this.maxFileBytes = 2 * 1024 * 1024, this.maxRecordBytes = 8 * 1024}) {
    if (maxRecordBytes < 64 || maxFileBytes < maxRecordBytes) {
      throw ArgumentError('Log limits must fit at least one record');
    }
  }

  final String directory;
  final int maxFileBytes;
  final int maxRecordBytes;
  String get filePath => p.join(directory, 'system.log');
  bool get enabled => _subscription != null;
  String? lastError;
  StreamSubscription<LogRecord>? _subscription;
  Level? _previousLevel;
  Future<void> _pending = Future.value();
  var _queuedBytes = 0;

  void setEnabled(bool value) {
    if (value == enabled) return;
    if (!value) {
      final subscription = _subscription;
      _subscription = null;
      if (subscription != null) unawaited(subscription.cancel());
      if (_previousLevel != null) Logger.root.level = _previousLevel!;
      _previousLevel = null;
      return;
    }
    // Fail synchronously so a settings save can roll back before publishing.
    Directory(directory).createSync(recursive: true);
    File(filePath).openSync(mode: FileMode.append).closeSync();
    lastError = null;
    _previousLevel = Logger.root.level;
    Logger.root.level = Level.FINE;
    _subscription = Logger.root.onRecord.listen(_record);
    Logger('SystemLog').info('System logging enabled');
  }

  void _record(LogRecord record) {
    final details = [record.message, if (record.error != null) '${record.error}',
      if (record.stackTrace != null) '${record.stackTrace}'].join('\n');
    final text = '${record.time.toUtc().toIso8601String()} '
        '[${record.level.name}] ${record.loggerName}: ${_redact(details)}\n';
    var bytes = utf8.encode(text);
    if (bytes.length > maxRecordBytes) {
      final prefix = utf8.decode(bytes.sublist(0, maxRecordBytes - 24), allowMalformed: true);
      bytes = utf8.encode('$prefix [truncated]\n');
    }
    // Keep logging from building an unbounded queue on a slow disk.
    if (_queuedBytes + bytes.length > 512 * 1024) return;
    _queuedBytes += bytes.length;
    _pending = _pending.then((_) async {
      if (lastError != null) return;
      final file = File(filePath);
      final size = await file.exists() ? await file.length() : 0;
      if (size + bytes.length > maxFileBytes) await _rotate();
      await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    }).catchError((Object error) {
      lastError = 'Could not write system log: $error';
      setEnabled(false);
    }).whenComplete(() => _queuedBytes -= bytes.length);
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

  Future<void> dispose() async {
    setEnabled(false);
    await flush();
  }

  String _redact(String text) {
    var result = text.replaceAllMapped(RegExp(r'https?://[^\s<>"\x27]+', caseSensitive: false), (match) {
      final uri = Uri.tryParse(match[0]!);
      if (uri == null || !uri.hasAuthority) return '[redacted-url]';
      // All query values can contain signed credentials, not just named tokens.
      final query = uri.hasQuery ? '?[redacted-query]' : '';
      return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}${uri.path}$query';
    });
    result = result.replaceAllMapped(RegExp(
      r'(cookie|set-cookie|authorization|proxy-authorization)\s*[:=][^\r\n]*',
      caseSensitive: false), (match) => '${match[1]}: [redacted]');
    return result;
  }
}
