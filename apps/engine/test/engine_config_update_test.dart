import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:pdm_engine/pdm_engine.dart';
import 'package:test/test.dart';

void main() {
  test('only one engine can own a database until shutdown', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-owner-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final database = '${temp.path}/engine.db';
    final engine = PdmEngine.open(databasePath: database);
    addTearDown(engine.dispose);
    expect(
      () => PdmEngine.open(databasePath: '${temp.path}/./engine.db'),
      throwsA(
        isA<DownloadError>().having(
          (error) => error.code,
          'code',
          'database-in-use',
        ),
      ),
    );
    final output = StringBuffer();
    final exitCode = await runDownload(
      CliResult(
        command: 'download',
        url: 'https://example.invalid/file',
        databasePath: database,
      ),
      out: output,
    );
    expect(exitCode, 1);
    expect(output.toString(), contains('database-in-use'));
    expect(output.toString(), contains('--db'));

    final independent = PdmEngine.open(databasePath: '${temp.path}/other.db');
    await independent.dispose();
    await engine.dispose();
    final reopened = PdmEngine.open(databasePath: database);
    await reopened.dispose();
  });

  test('database ownership follows symlinks before parent traversal', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-owner-alias-');
    addTearDown(() => temp.deleteSync(recursive: true));
    Directory('${temp.path}/actual/child').createSync(recursive: true);
    Link('${temp.path}/alias').createSync('${temp.path}/actual/child');
    final owner = PdmEngine.open(
      databasePath: '${temp.path}/alias/../engine.db',
    );
    addTearDown(owner.dispose);
    expect(File('${temp.path}/actual/engine.db').existsSync(), isTrue);
    expect(File('${temp.path}/engine.db').existsSync(), isFalse);
    expect(
      () => PdmEngine.open(databasePath: '${temp.path}/actual/engine.db'),
      throwsA(
        isA<DownloadError>().having(
          (error) => error.code,
          'code',
          'database-in-use',
        ),
      ),
    );
  }, skip: Platform.isWindows ? 'POSIX symlink resolution' : false);

  test(
    'live defaults affect new downloads but retain existing records',
    () async {
      final temp = Directory.systemTemp.createTempSync('pdm-config-');
      final database = '${temp.path}/engine.db';
      final engine = PdmEngine.open(
        databasePath: database,
        config: EngineConfig(downloadDirectory: '${temp.path}/old'),
      );
      addTearDown(() async {
        await engine.dispose();
        temp.deleteSync(recursive: true);
      });
      final old = await engine.createDownload(
        const CreateDownloadRequest(
          url: 'https://example.invalid/old',
          destination: 'old.bin',
          paused: true,
        ),
      );
      engine.updateConfig(
        EngineConfig(
          downloadDirectory: '${temp.path}/new',
          maxConcurrentDownloads: 5,
          maxConnectionsPerDownload: 12,
        ),
      );
      final next = await engine.createDownload(
        const CreateDownloadRequest(
          url: 'https://example.invalid/new',
          destination: 'new.bin',
          paused: true,
        ),
      );
      final store = DownloadStore.open(database);
      addTearDown(store.close);
      expect(store.getDownload(old.id)!.directory, '${temp.path}/old');
      expect(store.getDownload(old.id)!.maxConnections, 8);
      expect(store.getDownload(next.id)!.directory, '${temp.path}/new');
      expect(store.getDownload(next.id)!.maxConnections, 12);
      expect(engine.config.maxConcurrentDownloads, 5);
    },
  );

  test('invalid updates cannot partially mutate configuration', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-config-');
    final engine = PdmEngine.open(databasePath: '${temp.path}/engine.db');
    addTearDown(() async {
      await engine.dispose();
      temp.deleteSync(recursive: true);
    });
    expect(
      () => engine.updateConfig(const EngineConfig(maxConcurrentDownloads: 0)),
      throwsArgumentError,
    );
    expect(
      () =>
          engine.updateConfig(const EngineConfig(maxConnectionsPerDownload: 0)),
      throwsArgumentError,
    );
    expect(engine.config.maxConcurrentDownloads, 3);
    expect(engine.config.maxConnectionsPerDownload, 8);
  });
}
