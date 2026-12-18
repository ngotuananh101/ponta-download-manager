import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdm/features/downloads/data/services/download_file_access.dart';
import 'package:pdm/features/downloads/presentation/torrent_dialog.dart';
import 'package:pdm/shared/theme/app_theme.dart';

const _magnet = 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _directory = '/tmp/downloads';

Future<void> _open(WidgetTester tester, _Engine engine, {
  String? magnet,
  String? file,
  void Function(String?)? onResult,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.dark,
    home: Builder(builder: (context) => TextButton(
      onPressed: () async {
        final directory = await showTorrentDialog(
          context: context, engine: engine, initialMagnet: magnet,
          initialFile: file, defaultDirectory: _directory,
          pickDirectory: () async => '/tmp/other',
          readFile: (_) async => Uint8List.fromList([1, 2, 3]),
        );
        onResult?.call(directory);
      },
      child: const Text('Open'),
    )),
  ));
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('prefilled magnet waits for explicit discovery consent', (tester) async {
    final engine = _Engine();
    await _open(tester, engine, magnet: _magnet);
    expect(engine.lookup, isNull);
    expect(find.textContaining('public DHT'), findsOneWidget);
    expect(find.textContaining('IP address'), findsOneWidget);
    expect(find.text('Start download'), findsNothing);
    await tester.tap(find.text('Get file list'));
    await tester.pump();
    expect(engine.lookup, _magnet);
    expect(find.text('Getting file list…'), findsOneWidget);
    engine.lookupResult.complete(_draft());
    await tester.pumpAndSettle();
    expect(find.text('keep.txt'), findsOneWidget);
    expect(find.text('Selected: 10 B'), findsOneWidget);
  });

  testWidgets('cancel abandons even a draft arriving after dismissal', (tester) async {
    final engine = _Engine();
    await _open(tester, engine, magnet: _magnet);
    await tester.tap(find.text('Get file list'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.lookupCancelled, isTrue);
    engine.lookupResult.complete(_draft());
    await tester.pumpAndSettle();
    expect(engine.discarded, ['draft']);
    expect(engine.created, isEmpty);
  });

  testWidgets('local file lists offline and submits a nonempty selection once', (tester) async {
    final engine = _Engine();
    String? result;
    await _open(tester, engine, file: '/tmp/sample.torrent', onResult: (value) => result = value);
    expect(engine.localBytes, [1, 2, 3]);
    expect(engine.lookup, isNull);
    expect(engine.created, isEmpty);
    expect(find.text('Selected: 10 B'), findsOneWidget);
    await tester.tap(find.text('keep.txt'));
    await tester.pump();
    expect(find.text('Selected: 3 B'), findsOneWidget);
    await tester.tap(find.text('skip.txt'));
    await tester.pump();
    expect(find.text('Selected: 0 B'), findsOneWidget);
    await tester.tap(find.text('Start download'));
    expect(engine.created, isEmpty);
    await tester.tap(find.text('keep.txt'));
    await tester.tap(find.text('Browse'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start download'));
    await tester.tap(find.text('Start download'));
    await tester.pump();
    final request = engine.created.single;
    expect(request.id, 'draft');
    expect(request.selected, [7]);
    expect(request.directory, '/tmp/other');
    expect(result, isNull);
    engine.createResult.complete(const DownloadInfo(id: 'new', url: '', fileName: 'bundle',
      status: DownloadStatus.queued, totalBytes: 7));
    await tester.pumpAndSettle();
    expect(result, '/tmp/other');
    expect(engine.discarded, isEmpty);
  });

  test('local metainfo reader enforces the byte limit', () async {
    final temp = Directory.systemTemp.createTempSync('pdm-torrent-dialog-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File('${temp.path}/sample.torrent')..writeAsBytesSync([1, 2, 3]);
    expect(await readLocalTorrent(file.path), [1, 2, 3]);
    final handle = file.openSync(mode: FileMode.append);
    try {
      handle.truncateSync(8 * 1024 * 1024 + 1);
    } finally {
      handle.closeSync();
    }
    await expectLater(readLocalTorrent(file.path), throwsA(isA<DownloadError>()
      .having((error) => error.code, 'code', 'torrent-file-too-large')));
  });

  testWidgets('lookup errors do not display backend detail', (tester) async {
    final engine = _Engine();
    await _open(tester, engine, magnet: _magnet);
    await tester.tap(find.text('Get file list'));
    await tester.pump();
    engine.lookupResult.completeError(const DownloadError('torrent-lookup-timeout', 'raw passkey'));
    await tester.pumpAndSettle();
    expect(find.text('Torrent metadata lookup timed out.'), findsOneWidget);
    expect(find.textContaining('raw passkey'), findsNothing);
  });
}

TorrentDraft _draft() => TorrentDraft(id: 'draft', name: 'bundle', isMultiFile: true, files: const [
  TorrentDraftFile(index: 1, path: 'skip.txt', length: 3),
  TorrentDraftFile(index: 7, path: 'keep.txt', length: 7),
]);

class _Engine implements TorrentEngine {
  final lookupResult = Completer<TorrentDraft>();
  final createResult = Completer<DownloadInfo>();
  final discarded = <String>[];
  final created = <({String id, List<int> selected, String directory})>[];
  String? lookup;
  Uint8List? localBytes;
  bool lookupCancelled = false;

  @override
  Future<TorrentDraft> prepareMagnet(String magnet, {required Future<void> cancelled}) {
    lookup = magnet;
    unawaited(cancelled.then((_) => lookupCancelled = true));
    return lookupResult.future;
  }

  @override
  Future<TorrentDraft> prepareTorrentFile(Uint8List bytes) async {
    localBytes = bytes;
    return _draft();
  }

  @override
  Future<void> discardTorrentDraft(String id) async => discarded.add(id);

  @override
  Future<DownloadInfo> createTorrent({required String draftId, required Set<int> selected,
    required String directory}) {
    created.add((id: draftId, selected: selected.toList(), directory: directory));
    return createResult.future;
  }

  @override
  Future<void> retryTorrentPublication(String id, {required String directory,
    required String name}) => throw UnsupportedError('not used');
}
