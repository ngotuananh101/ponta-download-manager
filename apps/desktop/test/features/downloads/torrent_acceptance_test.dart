import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdm/app/app.dart';
import 'package:pdm/app/providers/engine_runtime_providers.dart';
import 'package:pdm/app/providers/feature_bindings.dart';
import 'package:pdm/app/torrent_prompt_coordinator.dart';
import 'package:pdm/core/providers/file_dialog_providers.dart';
import 'package:pdm/features/settings/presentation/providers/external_tools_controller.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';
import 'package:pdm_engine/pdm_engine.dart';
// The engine's injected test boundary; this is not a desktop runtime import.
// ignore: implementation_imports
import 'package:pdm_engine/src/torrent/torrent_backend.dart';
// ignore: implementation_imports
import 'package:pdm_engine/src/torrent/torrent_input.dart';

void main() {
  testWidgets('torrent selection survives restart and completion follows publication', (tester) async {
    final root = Directory.systemTemp.createTempSync('pdm-torrent-acceptance-');
    final destination = Directory(p.join(root.path, 'downloads'))..createSync();
    final database = p.join(root.path, 'jobs.db');
    final output = Directory(p.join(destination.path, 'bundle'));
    final first = _Backend();
    final second = _Backend(holdDrain: true);
    final engines = <PdmEngine>[];
    addTearDown(() async {
      first.allowDrain();
      second.allowDrain();
      try {
        for (final engine in engines) {
          await engine.dispose().timeout(const Duration(seconds: 5));
        }
      } finally {
        root.deleteSync(recursive: true);
      }
    });
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Future<T> settle<T>(Future<T> pending, String operation) async {
      var done = false;
      final result = pending.whenComplete(() => done = true);
      // Pump the widget zone while the engine's real file I/O runs.
      final budget = Stopwatch()..start();
      while (!done && budget.elapsed < const Duration(seconds: 5)) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(done, isTrue, reason: operation);
      return result;
    }

    Future<ProviderContainer> mount(_Backend backend) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ...featureBindings(),
          settingsFilePathProvider.overrideWithValue(p.join(root.path, 'settings.json')),
          downloadDirectoryResolverProvider.overrideWithValue(() => destination.path),
          externalToolsStartupCheckProvider.overrideWith((ref) async {}),
          engineFactoryProvider.overrideWithValue((config) {
            final engine = PdmEngine.open(config: config, databasePath: database,
              torrentBackend: backend);
            engines.add(engine);
            return engine;
          }),
        ],
        child: const PdmApp(),
      ));
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(tester.element(find.byType(PdmApp)));
    }

    final container = await mount(first);
    final engine = engines.single;
    final id = 't1:${DateTime.now().millisecondsSinceEpoch}:0123456789abcdef0123456789abcdef';
    await container.read(torrentPromptCoordinatorProvider).offer(id, 'magnet:?xt=urn:btih:${_metadata.infoHash}');
    await tester.pumpAndSettle();
    expect(find.text('Add torrent'), findsOneWidget);
    expect(first.lookups, 0);
    expect(await engine.listDownloads(), isEmpty);
    expect(destination.listSync(), isEmpty);

    await tester.tap(find.text('Get file list'));
    await tester.pumpAndSettle();
    expect(first.lookups, 1);
    expect(find.text('skip.txt'), findsOneWidget);
    expect(find.text('keep.txt'), findsOneWidget);
    expect(await engine.listDownloads(), isEmpty);
    expect(first.started.isCompleted, isFalse);
    await tester.tap(find.text('skip.txt'));
    await tester.tap(find.text('Start download'));
    await settle(first.started.future, 'start selected transfer');
    await tester.pumpAndSettle();
    expect(first.selected, {1});
    expect(find.text('Add torrent'), findsNothing);
    expect(find.text('bundle'), findsOneWidget);
    final job = (await engine.listDownloads()).single;
    expect(job.status, DownloadStatus.downloading);
    expect(output.existsSync(), isFalse);

    final datasource = container.read(downloadDatasourceProvider);
    final shutdown = datasource.dispose();
    await settle(shutdown, 'close first engine');
    await tester.pumpWidget(const SizedBox.shrink());
    final restartedContainer = await mount(second);
    await settle(second.started.future, 'resume selected transfer');
    await tester.pumpAndSettle();
    final restarted = engines.last;
    final resumed = (await restarted.listDownloads()).single;
    expect(resumed.id, job.id);
    expect(resumed.status, DownloadStatus.downloading);
    expect(second.lookups, 0);
    expect(second.selected, {1});
    expect(find.text('bundle'), findsOneWidget);

    final completion = restarted.events.where((event) => event is DownloadCompleted).first;
    second.transfer.finish();
    await settle(second.transfer.draining.future, 'drain before publishing');
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('Downloading 100%'), findsOneWidget);
    expect(find.text('Completed'), findsNothing);
    expect(output.existsSync(), isFalse);

    final published = completion.then((event) => (
      event: event,
      completedAlreadyPainted: find.text('Completed').evaluate().isNotEmpty,
      selectedBytes: File(p.join(output.path, 'keep.txt')).readAsStringSync(),
    ));
    second.allowDrain();
    final observed = await settle(published, 'wait for the engine completion event');
    expect(observed.event, DownloadEvent.completed(downloadId: job.id, filePath: output.path));
    expect(observed.completedAlreadyPainted, isFalse);
    expect(observed.selectedBytes, 'yes');
    expect(output.listSync().map((entry) => p.basename(entry.path)), ['keep.txt']);
    await tester.pumpAndSettle();
    expect(find.text('Completed'), findsOneWidget);
    await settle(restartedContainer.read(downloadDatasourceProvider).dispose(), 'close restarted engine');
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !PdmEngine.supportsTorrents);
}

final _metadata = parseMetainfo(Uint8List.fromList(ascii.encode(
  'd4:infod5:filesl'
  'd6:lengthi1e4:pathl8:skip.txtee'
  'd6:lengthi3e4:pathl8:keep.txtee'
  'e4:name6:bundle12:piece lengthi4e6:pieces20:${'x' * 20}ee',
)));

final class _Backend implements TorrentBackend {
  _Backend({bool holdDrain = false}) {
    if (!holdDrain) allowDrain();
  }

  final started = Completer<void>();
  final _drain = Completer<void>();
  int lookups = 0;
  Set<int>? selected;
  late _Transfer transfer;

  void allowDrain() {
    if (!_drain.isCompleted) _drain.complete();
  }

  @override
  Future<TorrentMetadata> resolveMagnet(MagnetInput input, {required Future<void> cancelled}) async {
    lookups++;
    expect(input.infoHash, _metadata.infoHash);
    return _metadata;
  }

  @override
  TorrentTransfer prepareTransfer(TorrentMetadata metadata, {
    required Directory workspace, required String workspaceIdentity, required Set<int> selected,
  }) {
    this.selected = Set.of(selected);
    return transfer = _Transfer(workspace, started, _drain.future);
  }
}

final class _Transfer implements TorrentTransfer {
  _Transfer(this.workspace, this._started, this._drain);

  final Directory workspace;
  final Completer<void> _started;
  final Future<void> _drain;
  final draining = Completer<void>();
  final _progress = StreamController<TorrentProgress>.broadcast(sync: true);
  final _completed = Completer<void>();
  Future<void>? _stop;

  @override
  Stream<TorrentProgress> get progress => _progress.stream;

  @override
  Future<void> get selectedComplete => _completed.future;

  @override
  Future<void> start() async => _started.complete();

  @override
  Future<void> stop({required bool checkpoint}) => _stop ??= _finishStop();

  Future<void> _finishStop() async {
    draining.complete();
    await _drain;
    await _progress.close();
  }

  void finish() {
    final file = File(p.join(workspace.path, 'payload', 'bundle', 'keep.txt'));
    file.createSync(recursive: true);
    file.writeAsStringSync('yes', flush: true);
    _progress.add(const TorrentProgress(verifiedSelectedBytes: 3, bytesPerSecond: 1));
    _completed.complete();
  }
}
