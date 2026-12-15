import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:pdm/core/error/failures.dart';
import 'package:pdm/features/downloads/domain/entities/download.dart';
import 'package:pdm/features/downloads/domain/repositories/download_preferences.dart';
import 'package:pdm/features/downloads/domain/repositories/download_repository.dart';
import 'package:pdm/features/downloads/domain/services/url_list.dart';
import 'package:pdm/features/downloads/domain/use_cases/add_download_batch.dart';
import 'package:pdm/features/downloads/domain/use_cases/create_download.dart';
import 'package:pdm/features/downloads/domain/use_cases/remember_download_directory.dart';

void main() {
  test(
    'a conflict is returned without retry or remembering a choice',
    () async {
      final repository = _Repository();
      final preferences = _Preferences();
      final result = await CreateDownload(repository, preferences)(
        'https://example.test/a',
      );
      expect(
        result.match((failure) => failure, (_) => null),
        isA<FileExistsFailure>(),
      );
      expect(repository.policies, [null]);
      expect(preferences.policy, isNull);
    },
  );

  test('explicit conflict decisions override the default and are only saved on request', () async {
    final repository = _Repository();
    final preferences = _Preferences()..policy = FileConflictPolicy.rename;
    final create = CreateDownload(repository, preferences);
    const url = 'https://example.test/a';
    expect(
      (await create(
        url,
        conflictPolicy: FileConflictPolicy.overwrite,
      )).isRight(),
      isTrue,
    );
    expect(preferences.policy, FileConflictPolicy.rename);
    expect((await create(url)).isRight(), isTrue);
    expect(
      (await create(
        url,
        conflictPolicy: FileConflictPolicy.overwrite,
        rememberPolicy: true,
      )).isRight(),
      isTrue,
    );
    expect(preferences.policy, FileConflictPolicy.overwrite);
    expect(repository.policies, [
      FileConflictPolicy.overwrite,
      FileConflictPolicy.rename,
      FileConflictPolicy.overwrite,
    ]);
  });

  test('a batch skips invalid and repeated URLs, preserves order and counts failures', () async {
    final repository = _Repository();
    final preferences = _Preferences();
    final add = AddDownloadBatch(repository, preferences);
    final urls = parseUrlList(
      'https://example.test/a\nnot a url\nhttps://example.test/a\n'
      'https://example.test/fail\nhttps://example.test/b',
    );
    expect(await add([]), (added: 0, failed: 0));
    expect(repository.urls, isEmpty);
    expect(await add(urls), (added: 2, failed: 1));
    expect(repository.urls, [
      'https://example.test/a',
      'https://example.test/fail',
      'https://example.test/b',
    ]);
    expect(repository.policies, List.filled(3, FileConflictPolicy.rename));
    preferences.policy = FileConflictPolicy.overwrite;
    expect(await add(urls.take(1).toList()), (added: 1, failed: 0));
    expect(repository.policies.last, FileConflictPolicy.overwrite);
  });

  test(
    'recents skip the default and move a repeated directory to the front',
    () {
      final preferences = _Preferences()
        ..recents = ['/a', '/b', '/c', '/d', '/e'];
      final remember = RememberDownloadDirectory(preferences);
      final original = preferences.recents;
      remember('/default', defaultDirectory: '/default');
      expect(preferences.recents, same(original));
      remember('/c', defaultDirectory: '/default');
      expect(preferences.recents, ['/c', '/a', '/b', '/d', '/e']);
      remember('/new', defaultDirectory: '/default');
      expect(preferences.recents, ['/new', '/c', '/a', '/b', '/d']);
    },
  );
}

class _Repository implements DownloadRepository {
  final urls = <String>[];
  final policies = <FileConflictPolicy?>[];

  @override
  Future<Either<Failure, Download>> addDownload(
    String url, {
    String? directory,
    String? fileName,
    FileConflictPolicy? conflictPolicy,
    bool paused = false,
  }) async {
    urls.add(url);
    policies.add(conflictPolicy);
    if (url.endsWith('/fail')) return left(const UnexpectedFailure('failed'));
    if (conflictPolicy == null) {
      return left(const FileExistsFailure('/downloads/a'));
    }
    return right(
      Download(
        id: 'download',
        url: url,
        fileName: 'a',
        state: DownloadState.queued,
        downloadedBytes: 0,
        totalBytes: 1,
        bytesPerSecond: 0,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Preferences implements DownloadPreferences {
  FileConflictPolicy? policy;
  List<String> recents = [];

  @override
  FileConflictPolicy? loadConflictPolicy() => policy;

  @override
  void saveConflictPolicy(FileConflictPolicy? policy) => this.policy = policy;

  @override
  List<String> loadRecentDirectories() => recents;

  @override
  void saveRecentDirectories(List<String> directories) => recents = directories;
}
