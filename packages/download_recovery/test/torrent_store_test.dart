import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _hash = '0123456789abcdef0123456789abcdef01234567';

DownloadRecord _download(String id, {DownloadStatus status = DownloadStatus.queued}) =>
    DownloadRecord(id: id, url: '', fileName: 'files', directory: '/downloads', status: status);

TorrentRecord _torrent(String id, {TorrentPublication? publication}) => TorrentRecord(
  downloadId: id,
  infoHash: _hash,
  metainfo: Uint8List.fromList([100, 101]),
  selectedIndices: {0, 3},
  workspacePath: '/downloads/.pdm-$id',
  workspaceIdentity: 'volume:object-$id',
  outputIsDirectory: true,
  publication: publication,
);

void main() {
  late String path;
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('pdm-torrent-db-');
    addTearDown(() => dir.deleteSync(recursive: true));
    path = p.join(dir.path, 'downloads.db');
  });

  test('v6 migration preserves HTTP and HLS on both opens', () {
    final http = _download('http').copyWith(url: 'https://example.test/file', downloadedBytes: 17);
    final hls = _download('hls').copyWith(
      url: 'https://example.test/playlist',
      streamKind: StreamKind.hls,
      streamHeight: 720,
    );
    final old = DownloadStore.open(path);
    old.upsertDownload(http);
    old.upsertDownload(hls);
    old.close();
    final db = sqlite3.open(path);
    db.execute('DROP TABLE IF EXISTS torrent_jobs');
    db.userVersion = 6;
    db.close();

    for (var i = 0; i < 2; i++) {
      final store = DownloadStore.open(path);
      try {
        expect(store.getDownload(http.id), http);
        expect(store.getDownload(hls.id), hls);
        expect(store.getTorrent(http.id), isNull);
        expect(store.getTorrent(hls.id), isNull);
      } finally {
        store.close();
      }
    }
  });

  test('torrent metadata, selection and journal survive reopening and cascade on delete', () {
    const journal = TorrentPublication(
      preparedIdentity: 'volume:prepared',
      destination: '/downloads/files',
    );
    final record = _torrent('job', publication: journal);
    final writer = DownloadStore.open(path);
    writer.saveTorrent(_download('job'), record);
    writer.close();

    final reader = DownloadStore.open(path);
    addTearDown(reader.close);
    final restored = reader.getTorrent('job')!;
    expect(restored.downloadId, 'job');
    expect(restored.infoHash, _hash);
    expect(restored.metainfo, [100, 101]);
    expect(restored.selectedIndices, {0, 3});
    expect(restored.workspacePath, '/downloads/.pdm-job');
    expect(restored.workspaceIdentity, 'volume:object-job');
    expect(restored.outputIsDirectory, isTrue);
    expect(restored.publication!.preparedIdentity, 'volume:prepared');
    expect(restored.publication!.destination, '/downloads/files');
    reader.deleteDownload('job');
    expect(reader.getTorrent('job'), isNull);
  });

  test('journal can be updated and cleared without changing job status', () {
    final writer = DownloadStore.open(path);
    addTearDown(writer.close);
    writer.saveTorrent(_download('job'), _torrent('job'));
    writer.setTorrentPublication('job', const TorrentPublication(
      preparedIdentity: 'volume:prepared',
      destination: '/other/alternate',
      stagingPath: '/other/.pdm-output',
      stagingIdentity: 'other-volume:staging',
    ));
    final reader = DownloadStore.open(path);
    addTearDown(reader.close);
    final saved = reader.getTorrent('job')!.publication!;
    expect(saved.destination, '/other/alternate');
    expect(saved.stagingPath, '/other/.pdm-output');
    expect(saved.stagingIdentity, 'other-volume:staging');
    expect(reader.getDownload('job')!.status, DownloadStatus.queued);
    writer.setTorrentPublication('job', null);
    expect(reader.getTorrent('job')!.publication, isNull);
  });

  test('creating a torrent cannot replace an existing HTTP row', () {
    final store = DownloadStore.open(path);
    addTearDown(store.close);
    final http = _download('existing').copyWith(url: 'https://example.test/file');
    store.upsertDownload(http);
    expect(() => store.saveTorrent(_download('existing'), _torrent('existing')), throwsStateError);
    expect(store.getDownload('existing'), http);
    expect(store.getTorrent('existing'), isNull);
  });

  test('child write failure rolls back the download row', () {
    final store = DownloadStore.open(path);
    addTearDown(store.close);
    final db = sqlite3.open(path);
    db.execute('''
      CREATE TRIGGER reject_test_write BEFORE INSERT ON torrent_jobs
      BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
    ''');
    db.close();
    expect(() => store.saveTorrent(_download('job'), _torrent('job')), throwsA(isA<SqliteException>()));
    expect(store.getDownload('job'), isNull);
    expect(store.getTorrent('job'), isNull);
  });

  test('a paused job reserves its hash and failed enqueue leaves no orphan', () {
    final store = DownloadStore.open(path);
    addTearDown(store.close);
    store.saveTorrent(_download('first', status: DownloadStatus.paused), _torrent('first'));
    expect(
      () => store.saveTorrent(_download('second'), _torrent('second')),
      throwsA(isA<DuplicateLiveTorrent>()),
    );
    expect(store.getDownload('second'), isNull);
    expect(store.getTorrent('second'), isNull);
  });

  test('terminal hash can be reused but retry cannot conflict with another live job', () {
    final store = DownloadStore.open(path);
    addTearDown(store.close);
    final failed = _download('old', status: DownloadStatus.failed);
    store.saveTorrent(failed, _torrent('old'));
    store.saveTorrent(_download('new'), _torrent('new'));
    expect(
      () => store.upsertDownload(failed.copyWith(status: DownloadStatus.queued)),
      throwsA(isA<DuplicateLiveTorrent>()),
    );
    expect(store.getDownload('old')!.status, DownloadStatus.failed);
    store.upsertDownload(_download('new', status: DownloadStatus.completed));
    store.upsertDownload(failed.copyWith(status: DownloadStatus.queued));
    expect(store.getDownload('old')!.status, DownloadStatus.queued);
  });
}
