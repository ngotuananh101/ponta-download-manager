import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:pdm/core/services/system_log_service.dart';
import 'package:pdm/core/services/system_log_state.dart';

void main() {
  late Directory temp;
  late SystemLogService service;
  final log = Logger('SystemLogStateTest');

  setUp(() {
    temp = Directory.systemTemp.createTempSync('pdm-log-state-');
    service = SystemLogService(directory: temp.path);
  });
  tearDown(() async {
    await service.dispose();
    temp.deleteSync(recursive: true);
  });

  /// Makes the next append fail by putting a directory where the file goes.
  void blockWrites() {
    File(service.filePath).deleteSync();
    Directory(service.filePath).createSync();
  }

  test('state is inactive without an error before logging is enabled', () {
    expect(service.state, const SystemLogState(active: false));
    expect(service.status.state.active, isFalse);
  });

  test('enabling then disabling publishes active state changes', () {
    var notifications = 0;
    service.status.addListener(() => notifications++);
    service.setEnabled(true);
    expect(
      service.status.state,
      const SystemLogState(active: true, error: null),
    );
    service.setEnabled(false);
    expect(
      service.status.state,
      const SystemLogState(active: false, error: null),
    );
    expect(notifications, 2);
  });

  test('a write failure publishes inactive state with the error', () async {
    service.setEnabled(true);
    blockWrites();
    var notifications = 0;
    service.status.addListener(() => notifications++);
    log.info('write this');
    await service.flush();
    final state = service.status.state;
    expect(state.active, isFalse);
    expect(state.error, contains('Could not write system log'));
    expect(service.enabled, isFalse);
    expect(notifications, greaterThanOrEqualTo(1));
  });

  test('a successful re-enable clears the previous error', () async {
    service.setEnabled(true);
    blockWrites();
    log.info('write this');
    await service.flush();
    expect(service.status.state.error, isNotNull);
    Directory(service.filePath).deleteSync();
    service.setEnabled(false);
    service.setEnabled(true);
    expect(
      service.status.state,
      const SystemLogState(active: true, error: null),
    );
  });

  test(
    'dispose with a queued failing write does not notify a disposed status',
    () async {
      service.setEnabled(true);
      blockWrites();
      // Queue the failing write, then dispose before the queue drains.
      log.info('write this');
      await expectLater(service.dispose(), completes);
      // The failure still updates the service state for later reads.
      expect(service.state.active, isFalse);
      expect(service.state.error, contains('Could not write system log'));
      // Disposing again is safe and does not touch the released notifier.
      await service.dispose();
    },
  );
}
