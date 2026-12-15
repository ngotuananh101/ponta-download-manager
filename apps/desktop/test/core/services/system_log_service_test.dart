import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:pdm/core/services/system_log_service.dart';

void main() {
  late Directory temp;
  late SystemLogService service;
  final log = Logger('SystemLogTest');

  setUp(() {
    temp = Directory.systemTemp.createTempSync('pdm-log-test-');
    service = SystemLogService(directory: temp.path);
  });
  tearDown(() async {
    await service.dispose();
    temp.deleteSync(recursive: true);
  });

  test(
    'disabled logging creates no file and enabling captures diagnostic records',
    () async {
      log.info('disabled');
      expect(File(service.filePath).existsSync(), isFalse);
      service.setEnabled(true);
      log.fine('probe contentType=text/html status=200');
      await service.flush();
      final text = File(service.filePath).readAsStringSync();
      expect(
        text,
        contains(
          '[FINE] SystemLogTest: probe contentType=text/html status=200',
        ),
      );
      expect(text, isNot(contains('disabled')));
      service.setEnabled(false);
      log.severe('after disabling');
      await service.flush();
      expect(
        File(service.filePath).readAsStringSync(),
        isNot(contains('after disabling')),
      );
    },
  );

  test(
    'repeated enable does not duplicate records and restores the root level',
    () async {
      final previous = Logger.root.level;
      service.setEnabled(true);
      service.setEnabled(true);
      log.fine('one record');
      await service.flush();
      expect(
        'one record'.allMatches(File(service.filePath).readAsStringSync()),
        hasLength(1),
      );
      service.setEnabled(false);
      expect(Logger.root.level, previous);
      service.setEnabled(true);
      log.info('new session');
      await service.flush();
      expect(
        File(service.filePath).readAsStringSync(),
        contains('new session'),
      );
    },
  );

  test(
    'redacts URL credentials, query values, fragments, and sensitive headers',
    () async {
      service.setEnabled(true);
      log.warning(
        'GET https://alice:password@example.test/file?token=secret&name=private#fragment '
        'Cookie: session=secret-cookie\nAuthorization: Bearer secret-auth\n'
        'Set-Cookie: session=response-secret',
      );
      log.severe(
        'request failed',
        StateError('https://example.test/?key=error-secret'),
        StackTrace.fromString('https://example.test/?key=stack-secret'),
      );
      await service.flush();
      final text = File(service.filePath).readAsStringSync();
      expect(text, contains('example.test/file'));
      for (final secret in [
        'alice',
        'password',
        'secret',
        'private',
        'fragment',
      ]) {
        expect(text, isNot(contains(secret)));
      }
    },
  );

  test('rotates bounded files and truncates oversized records', () async {
    await service.dispose();
    service = SystemLogService(
      directory: temp.path,
      maxFileBytes: 700,
      maxRecordBytes: 300,
    );
    service.setEnabled(true);
    for (var i = 0; i < 20; i++) {
      log.info('record $i ${'x' * 500}');
      await service.flush();
    }
    final files = temp.listSync().whereType<File>().toList();
    expect(files.length, inInclusiveRange(2, 4));
    for (final file in files) {
      expect(file.lengthSync(), lessThanOrEqualTo(700));
    }
    expect(File(service.filePath).readAsStringSync(), contains('record 19'));
  });

  test(
    'an unwritable destination is reported without installing a listener',
    () {
      final blocked = File('${temp.path}/blocked')
        ..writeAsStringSync('not a directory');
      final broken = SystemLogService(directory: blocked.path);
      final previous = Logger.root.level;
      expect(
        () => broken.setEnabled(true),
        throwsA(isA<FileSystemException>()),
      );
      expect(broken.enabled, isFalse);
      expect(Logger.root.level, previous);
    },
  );
}
