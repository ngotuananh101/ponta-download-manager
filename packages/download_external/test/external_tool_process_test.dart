import 'dart:async';
import 'dart:io';

import 'package:download_external/src/external_tool_process.dart';
import 'package:test/test.dart';

void main() {
  test(
    'health check times out when an exited tool leaves its stdout open',
    () async {
      final process = _ProbeProcess();
      addTearDown(process.closeOutput);
      process.exit.complete(0);
      await expectLater(
        runExternalToolProcess(
          'fixture',
          ['--version'],
          timeout: const Duration(milliseconds: 40),
          startProcess: (_, _) async => process,
        ).timeout(const Duration(seconds: 1)),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'Tool health check timed out',
          ),
        ),
      );
      expect(process.outputCancelled, isTrue);
    },
  );

  test(
    'health check terminates a tool whose startup completes after timeout',
    () async {
      final process = _ProbeProcess();
      addTearDown(process.closeOutput);
      final starting = Completer<Process>();
      await expectLater(
        runExternalToolProcess(
          'fixture',
          ['--version'],
          timeout: const Duration(milliseconds: 40),
          startProcess: (_, _) => starting.future,
        ),
        throwsA(isA<TimeoutException>()),
      );
      starting.complete(process);
      await Future<void>.delayed(Duration.zero);
      expect(process.lastSignal, ProcessSignal.sigkill);
    },
  );
}

class _ProbeProcess implements Process {
  _ProbeProcess() {
    output = StreamController<List<int>>(
      onCancel: () => outputCancelled = true,
    );
  }

  final exit = Completer<int>();
  late final StreamController<List<int>> output;
  bool outputCancelled = false;
  ProcessSignal? lastSignal;

  void closeOutput() {
    unawaited(output.close());
  }

  @override
  int get pid => 1;

  @override
  Future<int> get exitCode => exit.future;

  @override
  Stream<List<int>> get stdout => output.stream;

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => throw UnsupportedError('No stdin in this fixture');

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    lastSignal = signal;
    if (!exit.isCompleted) exit.complete(-1);
    return true;
  }
}
