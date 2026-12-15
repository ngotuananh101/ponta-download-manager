import 'dart:async';

import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/domain/settings_repository.dart';
import 'package:pdm/features/settings/domain/use_cases/save_settings.dart';

void main() {
  const enabled = AppSettings(
    launchAtStartup: true,
    systemLoggingEnabled: true,
  );
  late _Repository repository;
  late bool autostart;
  late bool logging;
  late List<String> changes;

  setUp(() {
    repository = _Repository();
    autostart = false;
    logging = false;
    changes = [];
  });

  SaveSettings make({Future<void> Function(bool)? setAutostart}) =>
      SaveSettings(
        repository: repository,
        setAutostart:
            setAutostart ??
            (enabled) async {
              changes.add('autostart:$enabled');
              autostart = enabled;
            },
        isLoggingEnabled: () => logging,
        setLoggingEnabled: (enabled) {
          changes.add('logging:$enabled');
          logging = enabled;
        },
      );

  test(
    'failed startup registration does not touch logging or settings',
    () async {
      final save = make(
        setAutostart: (_) async => throw StateError('registration failed'),
      );
      final result = await save(enabled);
      expect(result.isLeft(), isTrue);
      expect(changes, isEmpty);
      expect(repository.value.launchAtStartup, isFalse);
      expect(repository.writes, 0);
    },
  );

  test('failed write rolls back logging before startup registration', () async {
    repository.writeError = StateError('disk unavailable');
    final result = await make()(enabled);
    expect(result.isLeft(), isTrue);
    expect(changes, [
      'autostart:true',
      'logging:true',
      'logging:false',
      'autostart:false',
    ]);
    expect(autostart, isFalse);
    expect(logging, isFalse);
    expect(repository.value.systemLoggingEnabled, isFalse);
  });

  test(
    'failed rollback reports both the write error and the rollback error',
    () async {
      repository.writeError = StateError('disk unavailable');
      final save = make(
        setAutostart: (value) async {
          if (!value) throw StateError('rollback failed');
          autostart = value;
        },
      );
      final result = await save(enabled);
      final message = result.match(
        (failure) => failure.message,
        (_) => fail('Expected failure'),
      );
      expect(message, contains('disk unavailable'));
      expect(message, contains('rollback failed'));
      expect(logging, isFalse);
      expect(autostart, isTrue);
    },
  );

  test('an overlapping save cannot produce a second side effect', () async {
    final release = Completer<void>();
    final save = make(
      setAutostart: (value) async {
        changes.add('autostart:$value');
        await release.future;
      },
    );
    final pending = save(enabled, recentDirectories: ['/recent']);
    try {
      final second = await save(const AppSettings(maxConcurrentDownloads: 7));
      expect(second.isLeft(), isTrue);
      expect(changes, ['autostart:true']);
      expect(repository.writes, 0);
    } finally {
      release.complete();
    }
    expect((await pending).isRight(), isTrue);
    expect(repository.writes, 1);
    expect(repository.value, same(enabled));
    expect(repository.loadRecentDirectories(), ['/recent']);
  });
}

class _Repository implements SettingsRepository {
  AppSettings value = const AppSettings();
  List<String> recents = [];
  Object? writeError;
  int writes = 0;

  @override
  AppSettings loadSettings() => value;

  @override
  AppSettings syncExclusions(Map<String, bool> edits) =>
      throw UnimplementedError();

  @override
  List<String> loadRecentDirectories() => recents;

  @override
  void saveSettings(AppSettings settings, {List<String>? recentDirectories}) {
    writes++;
    if (writeError case final error?) throw error;
    value = settings;
    if (recentDirectories != null) recents = recentDirectories;
  }

  @override
  void saveConflictPolicy(FileConflictPolicy? policy) =>
      throw UnimplementedError();

  @override
  void saveRecentDirectories(List<String> directories) =>
      throw UnimplementedError();

  @override
  String exportJson() => throw UnimplementedError();
}
