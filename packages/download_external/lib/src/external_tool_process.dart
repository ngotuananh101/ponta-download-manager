import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef ToolProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

/// Starts an external tool for a bounded health check.
typedef ExternalToolProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

/// Bounds startup, process exit and output collection. Output pipes may stay
/// open after exit if a child inherited them, so never drain them on timeout.
Future<ProcessResult> runExternalToolProcess(
  String executable,
  List<String> arguments, {
  Duration timeout = const Duration(seconds: 10),
  ExternalToolProcessStarter? startProcess,
  Encoding stdoutEncoding = systemEncoding,
  Encoding stderrEncoding = systemEncoding,
}) async {
  final starter = startProcess ?? Process.start;
  final stopwatch = Stopwatch()..start();
  var startExpired = false;
  final process = await starter(executable, arguments)
      .then((process) {
        if (startExpired) {
          process.kill(ProcessSignal.sigkill);
          unawaited(
            _bestEffort(() async {
              await Future.wait([
                process.stdout.listen(null).cancel(),
                process.stderr.listen(null).cancel(),
              ]);
            }),
          );
        }
        return process;
      })
      .timeout(
        timeout,
        onTimeout: () {
          startExpired = true;
          throw TimeoutException('Tool health check timed out', timeout);
        },
      );

  final stdout = StreamIterator(
    process.stdout.transform(stdoutEncoding.decoder),
  );
  final stderr = StreamIterator(
    process.stderr.transform(stderrEncoding.decoder),
  );
  var exited = false;
  final exit = process.exitCode.then((code) {
    exited = true;
    return code;
  });
  try {
    final result = await Future.wait<Object>([
      exit,
      _collect(stdout),
      _collect(stderr),
    ], eagerError: true).timeout(timeout - stopwatch.elapsed);
    return ProcessResult(process.pid, result[0] as int, result[1], result[2]);
  } catch (error) {
    // Cancelling the streams also releases any pending reads. Bound process
    // cleanup separately so even a failed kill cannot block the caller.
    unawaited(_bestEffort(stdout.cancel));
    unawaited(_bestEffort(stderr.cancel));
    if (!exited) {
      process.kill();
      try {
        await exit.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        await _bestEffort(() async {
          await exit.timeout(const Duration(seconds: 2));
        });
      }
    }
    if (error is TimeoutException) {
      throw TimeoutException('Tool health check timed out', timeout);
    }
    rethrow;
  }
}

Future<String> _collect(StreamIterator<String> chunks) async {
  final output = StringBuffer();
  while (await chunks.moveNext()) {
    output.write(chunks.current);
  }
  return output.toString();
}

Future<void> _bestEffort(Future<void> Function() cleanup) async {
  try {
    await cleanup();
  } catch (_) {
    // Preserve the original health-check failure.
  }
}
