import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:download_api/download_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nativeapi/nativeapi.dart' as native;
import 'package:path/path.dart' as p;
import 'package:pdm/features/settings/providers/settings_dependencies.dart';
import 'package:pdm/app/app.dart';
import 'package:pdm/app/providers/feature_bindings.dart';
import 'package:pdm/app/torrent_prompt_coordinator.dart';
import 'package:pdm/app/window_service.dart';
import 'package:pdm/core/services/window_api.dart';
import 'package:pdm/app/snail_icon.dart';
import 'package:pdm/core/error/failures.dart';
import 'package:pdm/features/settings/data/json_settings_repository.dart';
import 'package:pdm/features/downloads/data/datasources/engine_download_datasource.dart';
import 'package:pdm/features/downloads/data/services/file_opener.dart';
import 'package:pdm/features/downloads/domain/entities/download.dart';
import 'package:pdm/features/downloads/domain/repositories/download_repository.dart';
import 'package:pdm/features/downloads/presentation/download_details_panel.dart';
import 'package:pdm/features/downloads/presentation/downloads_filtering.dart';
import 'package:pdm/features/downloads/presentation/providers/download_state.dart';
import 'package:pdm/core/providers/file_dialog_providers.dart';
import 'package:pdm/core/providers/download_prompt_provider.dart';
import 'package:pdm/features/downloads/providers/download_providers.dart';
import 'package:pdm/features/settings/presentation/providers/external_tools_controller.dart';
import 'package:pdm/features/settings/domain/browser_integration_snapshot.dart';
import 'package:pdm/features/settings/presentation/providers/browser_integration_status.dart';
import 'package:pdm/features/settings/presentation/settings_screen.dart';
import 'package:pdm/shared/widgets/pdm_dialog.dart';
import 'package:pdm_engine/pdm_engine.dart';

class MockDownloadRepository extends Mock implements DownloadRepository {}

class MockTorrentEngine extends Mock implements TorrentEngine {}

class MockPdmEngine extends Mock implements PdmEngine {}

class _Window extends Mock implements native.Window {}

class _TraylessWindowService extends WindowService {
  @override
  Future<void> build() async {}
}

const _download = Download(
  id: 'dl-1',
  url: 'http://127.0.0.1:9/f.bin',
  fileName: 'f.bin',
  state: DownloadState.downloading,
  downloadedBytes: 500,
  totalBytes: 1000,
  bytesPerSecond: 250,
);

const _queuedDownload = Download(
  id: 'dl-1',
  url: 'http://127.0.0.1:9/f.bin',
  fileName: 'f.bin',
  state: DownloadState.queued,
  downloadedBytes: 0,
  totalBytes: 1000,
);

Widget app({
  List<Download> downloads = const [_download],
  Stream<List<Download>>? downloadEvents,
  MockDownloadRepository? actions,
  TorrentEngine? torrentEngine,
  String? settingsPath,
  FileOpener? fileOpener,
  Future<String?> Function()? directoryPicker,
  SaveTextFile? saveFile,
  Future<String?> Function()? pickFile,
  Future<String> Function(String)? readText,
  Future<void> Function()? quitApp,
  BrowserIntegrationSnapshot? browserIntegration,
}) {
  return ProviderScope(
    overrides: [
      ...featureBindings(
        downloadRepository: actions ?? MockDownloadRepository(),
        quitApp: quitApp,
      ),
      if (torrentEngine != null) torrentEngineProvider.overrideWithValue(torrentEngine),
      windowServiceProvider.overrideWith(_TraylessWindowService.new),
      externalToolsStartupCheckProvider.overrideWith((ref) async {}),
      downloadsProvider.overrideWith((ref) => downloadEvents ?? Stream.value(downloads)),
      if (settingsPath != null)
        settingsFilePathProvider.overrideWithValue(settingsPath),
      if (fileOpener != null)
        fileOpenerProvider.overrideWithValue((
          openFile: fileOpener.openFile,
          showInFolder: fileOpener.showInFolder,
        )),
      if (directoryPicker != null)
        directoryPickerProvider.overrideWithValue(directoryPicker),
      if (saveFile != null) saveFileProvider.overrideWithValue(saveFile),
      if (pickFile != null) pickFileProvider.overrideWithValue(pickFile),
      if (readText != null)
        readDownloadTextProvider.overrideWithValue(readText),
      if (browserIntegration != null)
        browserIntegrationStatusProvider.overrideWith(
          (ref) async => browserIntegration,
        ),
    ],
    child: const PdmApp(),
  );
}

/// Pumps the app at the minimum window size (950x650). The toolbar
/// needs that width: its search box is a fixed 200px, so below 950px
/// the toolbar would overflow.
Future<void> pumpApp(
  WidgetTester tester, {
  List<Download> downloads = const [_download],
  Stream<List<Download>>? downloadEvents,
  MockDownloadRepository? actions,
  TorrentEngine? torrentEngine,
  String? settingsPath,
  FileOpener? fileOpener,
  Future<String?> Function()? directoryPicker,
  SaveTextFile? saveFile,
  Future<String?> Function()? pickFile,
  Future<String> Function(String)? readText,
  Future<void> Function()? quitApp,
  BrowserIntegrationSnapshot? browserIntegration,
  Size size = const Size(950, 650),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    app(
      downloads: downloads,
      downloadEvents: downloadEvents,
      actions: actions,
      torrentEngine: torrentEngine,
      settingsPath: settingsPath,
      fileOpener: fileOpener,
      directoryPicker: directoryPicker,
      saveFile: saveFile,
      pickFile: pickFile,
      readText: readText,
      quitApp: quitApp,
      browserIntegration: browserIntegration,
    ),
  );
  await tester.pumpAndSettle();
}

/// A completed row backed by a real temp file, for menu items that
/// need a file on disk (Open, Show in folder, Delete file).
Download completedWithFile(String filePath) {
  return Download(
    id: 'dl-1',
    url: 'http://127.0.0.1:9/f.bin',
    fileName: 'f.bin',
    state: DownloadState.completed,
    downloadedBytes: 1000,
    totalBytes: 1000,
    filePath: filePath,
  );
}

/// A FileOpener that records every launch instead of running one.
({FileOpener opener, List<List<String>> calls}) recordingOpener() {
  final calls = <List<String>>[];
  final opener = FileOpener(
    run: (executable, args) async {
      calls.add([executable, ...args]);
      return ProcessResult(0, 0, '', '');
    },
  );
  return (opener: opener, calls: calls);
}

/// Drives the toolbar Add download dialog for [url] through both
/// steps: the URL, OK (the probe is stubbed by the test), then
/// DOWNLOAD in the New download dialog.
Future<void> addDownloadViaDialog(WidgetTester tester, String url) async {
  mockClipboard(tester, null);
  await tester.tap(find.text('Add download'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField).last, url);
  // The OK button enables only once the field is non-empty; pump so
  // the dialog rebuilds before tapping it.
  await tester.pump();
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('DOWNLOAD'));
  await tester.pumpAndSettle();
}

/// Mocks the platform clipboard to hold [text] (null = empty).
void mockClipboard(WidgetTester tester, String? text) {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, Object?>{'text': text};
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
}

/// Records the texts passed to `Clipboard.setData` during the test.
List<String> captureClipboardSet(WidgetTester tester) {
  final texts = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        texts.add(args?['text'] as String? ?? '');
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return texts;
}

/// Stubs a successful probe for the 100MB test URL.
void stubProbe(MockDownloadRepository actions) {
  when(() => actions.probeUrl(any())).thenAnswer(
    (_) async => const Right(
      ProbeResult(
        url: 'http://127.0.0.1:9/f.bin',
        fileName: 'f.bin',
        totalBytes: 1000,
      ),
    ),
  );
}

/// A temp dir with a settings file path and an existing f.bin, so the
/// conflict dialog's rename preview is `f (1).bin`. File I/O is sync:
/// awaiting real dart:io work in a testWidgets body deadlocks.
({Directory dir, String settingsPath}) conflictFixture() {
  final dir = Directory.systemTemp.createTempSync('pdm-conflict-test-');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  File(p.join(dir.path, 'f.bin')).createSync();
  return (dir: dir, settingsPath: p.join(dir.path, 'settings.json'));
}

void main() {
  testWidgets('browser offer opens one prompt without requesting metadata', (tester) async {
    final engine = MockTorrentEngine();
    await pumpApp(tester, torrentEngine: engine);
    final container = ProviderScope.containerOf(tester.element(find.byType(PdmApp)));
    final coordinator = container.read(torrentPromptCoordinatorProvider);
    final id = 't1:${DateTime.now().millisecondsSinceEpoch}:0123456789abcdef0123456789abcdef';
    const magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567';
    await coordinator.offer(id, magnet);
    await coordinator.offer(id, magnet);
    await tester.pumpAndSettle();
    expect(find.text('Get file list'), findsOneWidget);
    expect(find.text(magnet), findsOneWidget);
    expect(container.read(downloadPromptSlotProvider).tryReserve(), isNull);
    verifyZeroInteractions(engine);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    container.read(downloadPromptSlotProvider).tryReserve()!();
  });

  testWidgets('browser offer restores the adopted window, not the foreground window', (tester) async {
    final owned = _Window();
    final foreground = _Window();
    for (final window in [owned, foreground]) {
      when(() => window.isMaximized).thenReturn(true);
      when(() => window.isMinimized).thenReturn(true);
      when(() => window.addListener(any())).thenReturn(1);
      when(() => window.removeListener(any())).thenReturn(true);
    }
    final previous = debugSetCurrentWindowResolver(() => foreground);
    addTearDown(() => debugSetCurrentWindowResolver(previous));
    await initializeRunnerWindow(readHandle: () async => 1, wrapHandle: (_) => owned);
    await pumpApp(tester, torrentEngine: MockTorrentEngine());
    final container = ProviderScope.containerOf(tester.element(find.byType(PdmApp)));
    final coordinator = container.read(torrentPromptCoordinatorProvider);
    final id = 't1:${DateTime.now().millisecondsSinceEpoch}:0123456789abcdef0123456789abcdef';
    const magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567';
    await coordinator.offer(id, magnet);
    await coordinator.offer(id, magnet);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Get file list'), findsOneWidget);
    verifyInOrder([() => owned.restore(), () => owned.show(), () => owned.focus()]);
    verifyNever(() => owned.show());
    verifyZeroInteractions(foreground);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Add download routes pasted magnets before the HTTP probe', (tester) async {
    final actions = MockDownloadRepository();
    final torrents = MockTorrentEngine();
    const magnet = 'MAGNET:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    mockClipboard(tester, null);
    await pumpApp(tester, actions: actions, torrentEngine: torrents);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, magnet);
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Add torrent'), findsOneWidget);
    expect(find.text('Get file list'), findsOneWidget);
    verifyNever(() => actions.probeUrl(any()));
    verifyZeroInteractions(torrents);
  });

  testWidgets('Add download waits for an existing foreground prompt to close', (tester) async {
    mockClipboard(tester, null);
    await pumpApp(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(PdmApp)));
    final release = container.read(downloadPromptSlotProvider).tryReserve()!;
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsNothing);
    release();
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('Open .torrent in Add uses local metadata without probing a URL', (tester) async {
    final actions = MockDownloadRepository();
    final torrents = MockTorrentEngine();
    final bytes = Uint8List.fromList([1, 2, 3]);
    final paths = <String>[];
    when(() => torrents.prepareTorrentFile(bytes)).thenAnswer((_) async =>
      TorrentDraft(id: 'draft', name: 'collection', isMultiFile: false,
        files: const [TorrentDraftFile(index: 0, path: 'file.bin', length: 3)]));
    when(() => torrents.discardTorrentDraft('draft')).thenAnswer((_) async {});
    mockClipboard(tester, null);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        pickTorrentFileProvider.overrideWithValue(() async => '/fixture/test.torrent'),
        readTorrentFileProvider.overrideWithValue((path) async {
          paths.add(path);
          return bytes;
        }),
      ],
      child: app(actions: actions, torrentEngine: torrents),
    ));
    tester.view.physicalSize = const Size(950, 650);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open .torrent'));
    await tester.pump();
    expect(paths, ['/fixture/test.torrent']);
    await tester.pumpAndSettle();
    expect(find.text('file.bin'), findsOneWidget);
    expect(find.text('Start download'), findsOneWidget);
    verify(() => torrents.prepareTorrentFile(bytes)).called(1);
    verifyNever(() => torrents.prepareMagnet(any(), cancelled: any(named: 'cancelled')));
    verifyNever(() => torrents.createTorrent(draftId: any(named: 'draftId'),
      selected: any(named: 'selected'), directory: any(named: 'directory')));
    verifyNever(() => actions.probeUrl(any()));
  });

  setUpAll(() {
    registerFallbackValue(Future<void>.value());
    registerFallbackValue(<int>{});
  });

  testWidgets('torrent rows follow engine events, not the create response', (tester) async {
    final engine = MockPdmEngine();
    final events = StreamController<DownloadEvent>();
    const created = DownloadInfo(id: 'torrent-1', url: '', fileName: 'collection',
      status: DownloadStatus.queued, downloadedBytes: 0, totalBytes: 1,
      sourceKind: DownloadSourceKind.torrent, outputIsDirectory: true);
    List<DownloadInfo> snapshot = [];
    when(() => engine.events).thenAnswer((_) => events.stream);
    when(() => engine.listDownloads()).thenAnswer((_) async => snapshot);
    when(() => engine.dispose()).thenAnswer((_) async {});
    when(() => engine.prepareMagnet(any(), cancelled: any(named: 'cancelled')))
        .thenAnswer((_) async => TorrentDraft(id: 'draft', name: 'collection',
          isMultiFile: true, files: const [TorrentDraftFile(index: 0, path: 'piece.bin', length: 1)]));
    when(() => engine.createTorrent(draftId: 'draft', selected: any(named: 'selected'),
      directory: any(named: 'directory'))).thenAnswer((_) async => created);
    final source = EngineDownloadDatasource(engine: engine, downloadDirectory: '/fixture');
    addTearDown(() async {
      await source.dispose();
      await events.close();
    });
    mockClipboard(tester, 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
    await pumpApp(tester, actions: MockDownloadRepository(), torrentEngine: engine,
      downloadEvents: source.watchDownloads());
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Get file list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start download'));
    await tester.pumpAndSettle();
    expect(find.text('Add torrent'), findsNothing);
    expect(find.text('collection'), findsNothing);

    snapshot = [created];
    events.add(const DownloadEvent.stateChanged(downloadId: 'torrent-1', status: DownloadStatus.queued));
    await tester.pumpAndSettle();
    expect(find.text('collection'), findsOneWidget);
    expect(find.text('Queued'), findsOneWidget);
    events.add(const DownloadEvent.completed(downloadId: 'torrent-1', filePath: '/fixture/new-name'));
    await tester.pumpAndSettle();
    expect(find.text('new-name'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
  });

  testWidgets('Snail Mode explains the separate torrent limit', (tester) async {
    await pumpApp(tester, actions: MockDownloadRepository(), torrentEngine: MockTorrentEngine());
    expect(find.byTooltip('Snail Mode limits HTTP and stream downloads only. '
      'Torrents use a separate queue with one active download.'), findsOneWidget);
  });

  testWidgets('shows the download table with the FDM columns', (tester) async {
    await pumpApp(tester);
    expect(find.text('Ponta Download Manager'), findsOneWidget);
    expect(find.text('Add download'), findsOneWidget);
    // Table headers.
    for (final header in [
      '#',
      'Name',
      'Size',
      'Status',
      'Download',
      'Upload',
      'Added',
    ]) {
      expect(find.text(header), findsOneWidget);
    }
    // The one downloading row. The file name shows in the status bar
    // only when the row is selected, and each speed shows in the
    // table and the status bar.
    expect(find.text('f.bin'), findsOneWidget);
    expect(find.text('1000 B'), findsOneWidget);
    expect(find.text('Downloading 50%'), findsOneWidget);
    expect(find.text('250 B/s'), findsNWidgets(2));
    expect(find.text('0 B/s'), findsNWidgets(2));
  });

  testWidgets('the download table rows use xs semibold text', (tester) async {
    await pumpApp(tester);
    // 'f.bin' also shows in the status bar; the first match is the
    // table row's name cell.
    final nameStyle = tester.widget<Text>(find.text('f.bin').first).style;
    expect(nameStyle?.fontSize, 12);
    expect(nameStyle?.fontWeight, FontWeight.w600);
    final statusStyle = tester.widget<Text>(find.text('Downloading 50%')).style;
    expect(statusStyle?.fontSize, 12);
    expect(statusStyle?.fontWeight, FontWeight.w600);
  });

  testWidgets('the toolbar right group is flush to the right edge', (
    tester,
  ) async {
    await pumpApp(tester);
    // The menu button is the last toolbar item; it should sit at the
    // right edge, inset only by the toolbar's 8px side padding plus
    // the button's own few px. (A Flexible search used to share the
    // free space with the Spacer, leaving the leftover past its 200px
    // cap empty after the menu.)
    final menuRect = tester.getRect(find.byTooltip('Menu'));
    expect(menuRect.right, greaterThan(930));
  });

  testWidgets('the toolbar button texts use the theme colour', (tester) async {
    await pumpApp(tester);
    // The sort/filter pill labels use the theme's onSurface, not a
    // hardcoded near-white; the Add button's dark text comes from the
    // theme's onPrimary (covered by the AppTheme palette test).
    final onSurface = Theme.of(tester.element(find.text('Newest')))
        .colorScheme
        .onSurface;
    expect(tester.widget<Text>(find.text('Newest')).style?.color, onSurface);
    expect(tester.widget<Text>(find.text('All files')).style?.color, onSurface);
  });

  testWidgets('all toolbar items share one vertical center line', (
    tester,
  ) async {
    await pumpApp(tester);
    // The search pill is a Container(36) holding a borderless
    // TextField; measure the pill, not the TextField (which sizes to
    // its 32px content and is centered inside the pill).
    final searchBox = tester.getRect(
      find
          .ancestor(
            of: find.byType(TextField),
            matching: find.byType(Container),
          )
          .first,
    );
    final addButton = tester.getRect(find.byType(FilledButton));
    // Every visible item is 36px tall.
    expect(searchBox.height, 36);
    expect(addButton.height, 36);
    // And they all share one vertical center line. (The menu button
    // itself has no visible background, so only its icon's center
    // matters, not the button's height.)
    final centerY = searchBox.center.dy;
    expect(addButton.center.dy, centerY);
    expect(tester.getRect(find.byIcon(Icons.menu)).center.dy, centerY);
    expect(tester.getRect(find.byIcon(Icons.sort)).center.dy, centerY);
    expect(tester.getRect(find.byIcon(Icons.filter_list)).center.dy, centerY);
    expect(tester.getRect(find.byType(Checkbox).first).center.dy, centerY);
  });

  testWidgets('the toolbar input and buttons use small text', (tester) async {
    await pumpApp(tester);
    final searchField = tester.widget<TextField>(find.byType(TextField));
    expect(searchField.style?.fontSize, 12);
    expect(tester.widget<Text>(find.text('Newest')).style?.fontSize, 12);
    expect(tester.widget<Text>(find.text('All files')).style?.fontSize, 12);
    // The Add button label is xs semibold, like the table rows.
    expect(tester.widget<Text>(find.text('Add download')).style?.fontSize, 12);
  });

  testWidgets('the row menu pauses a download', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.pauseDownload(any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pause'));
    await tester.pumpAndSettle();
    verify(() => actions.pauseDownload('dl-1')).called(1);
  });

  testWidgets(
    'a pending pause does not change the row without an engine event',
    (tester) async {
      final pause = Completer<Either<Failure, Unit>>();
      final actions = MockDownloadRepository();
      when(() => actions.pauseDownload('dl-1')).thenAnswer((_) => pause.future);
      await pumpApp(tester, actions: actions);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pause'));
      await tester.pumpAndSettle();
      expect(find.text('250 B/s'), findsNWidgets(2));
      pause.complete(const Right(unit));
      await tester.pumpAndSettle();
      expect(find.text('250 B/s'), findsNWidgets(2));
    },
  );

  testWidgets('toolbar and status bar show the FDM layout', (tester) async {
    await pumpApp(tester);
    expect(find.text('Newest'), findsOneWidget);
    expect(find.text('All files'), findsOneWidget);
    expect(find.text('Search in downloads...'), findsOneWidget);
    expect(find.text('250 B/s'), findsNWidgets(2));
    expect(find.text('0 B/s'), findsNWidgets(2));
    // Snail mode is OFF by default (unlimited speed).
    expect(find.text('OFF'), findsOneWidget);
  });

  testWidgets('the status bar toggle shows a snail icon', (tester) async {
    await pumpApp(tester);
    expect(find.byType(SnailIcon), findsOneWidget);
  });

  testWidgets('the status bar toggle switches snail mode on and off', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.setGlobalBandwidthLimit(any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions);
    expect(find.text('OFF'), findsOneWidget);
    await tester.tap(find.text('OFF'));
    await tester.pumpAndSettle();
    verify(() => actions.setGlobalBandwidthLimit(8192)).called(1);
    expect(find.text('ON'), findsOneWidget);
    await tester.tap(find.text('ON'));
    await tester.pumpAndSettle();
    verify(() => actions.setGlobalBandwidthLimit(null)).called(1);
    expect(find.text('OFF'), findsOneWidget);
  });

  testWidgets('shows the file table even when there are no downloads', (
    tester,
  ) async {
    await pumpApp(tester, downloads: const []);
    expect(find.text('Name'), findsOneWidget);
    expect(find.text('Status'), findsOneWidget);
    expect(find.text('Added'), findsOneWidget);
    expect(find.text('Drag-and-drop URL or torrent file'), findsNothing);
  });

  testWidgets('keeps the file table when search has no matches', (tester) async {
    await pumpApp(tester);
    await tester.enterText(find.byType(TextField), 'missing-file');
    await tester.pumpAndSettle();
    expect(find.text('Name'), findsOneWidget);
    expect(find.text('f.bin'), findsNothing);
    expect(find.text('No downloads match.'), findsOneWidget);
  });

  testWidgets('uses the available table height for file rows', (tester) async {
    await pumpApp(
      tester,
      downloads: [
        for (var i = 1; i <= 8; i++)
          Download(
            id: 'dl-$i',
            url: 'https://example.com/file-$i.bin',
            fileName: 'file-$i.bin',
            state: DownloadState.completed,
            downloadedBytes: 1000,
            totalBytes: 1000,
            createdAt: DateTime.utc(2026, 1, 9 - i),
          ),
      ],
      size: const Size(950, 346),
    );
    expect(find.text('Name'), findsOneWidget);
    expect(find.text('file-4.bin').hitTestable(), findsOneWidget);
    expect(find.text('Drag-and-drop URL or torrent file'), findsNothing);
  });

  testWidgets('an unknown total shows the downloaded size, not -1 B', (
    tester,
  ) async {
    const unknownTotal = Download(
      id: 'dl-2',
      url: 'https://examplefile.com/file-download/203',
      fileName: '203',
      state: DownloadState.completed,
      downloadedBytes: 159641,
      totalBytes: -1,
    );
    await pumpApp(tester, downloads: const [unknownTotal]);
    expect(find.textContaining('155.9 KiB'), findsOneWidget);
    expect(find.textContaining('-1 B'), findsNothing);
    expect(find.text('Completed'), findsOneWidget);
  });

  testWidgets('a downloading unknown total shows no percent', (tester) async {
    const downloading = Download(
      id: 'dl-3',
      url: 'https://examplefile.com/file-download/203',
      fileName: '203',
      state: DownloadState.downloading,
      downloadedBytes: 1024,
      totalBytes: -1,
    );
    await pumpApp(tester, downloads: const [downloading]);
    expect(find.text('Downloading'), findsOneWidget);
    expect(find.text('1.0 KiB'), findsOneWidget);
  });

  testWidgets('a failed probe shows the error in xs text', (tester) async {
    mockClipboard(tester, null);
    final actions = MockDownloadRepository();
    when(() => actions.probeUrl(any())).thenAnswer(
      (_) async => const Left(
        ValidationFailure('URL must start with http:// or https://'),
      ),
    );
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'not-a-url');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    const message = 'URL must start with http:// or https://';
    expect(find.text(message), findsOneWidget);
    // The inline error carries the xs style itself, and the New
    // download dialog never opens for a failed probe.
    final error = tester.widget<Text>(find.text(message));
    expect(error.style?.fontSize, 12);
    expect(find.text('New download'), findsNothing);
    verifyNever(() => actions.addDownload(any()));
  });

  testWidgets('the add dialog prefills the URL from the clipboard', (
    tester,
  ) async {
    mockClipboard(tester, 'https://127.0.0.1:9/f.bin');
    await pumpApp(tester);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.byType(TextField),
      ),
    );
    expect(field.controller?.text, 'https://127.0.0.1:9/f.bin');
  });

  testWidgets('the add dialog stays empty for a non-URL clipboard', (
    tester,
  ) async {
    mockClipboard(tester, 'just some words');
    await pumpApp(tester);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.byType(TextField),
      ),
    );
    expect(field.controller?.text, '');
  });

  testWidgets('the add dialog URL field stays compact', (tester) async {
    mockClipboard(tester, null);
    await pumpApp(tester);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    // The rendered height depends on the test font's line metrics
    // (Ahem inflates it to 48px, Roboto renders ~34px), so lock the
    // design inputs that make it compact instead: xs text and tight
    // 12/8 padding.
    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.byType(TextField),
      ),
    );
    expect(field.style?.fontSize, 12);
    expect(
      field.decoration?.contentPadding,
      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    );
  });

  testWidgets('the add flow probes the URL then confirms the new download', (
    tester,
  ) async {
    mockClipboard(tester, null);
    final actions = MockDownloadRepository();
    stubProbe(actions);
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((_) async => Right(_download));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).last,
      'http://127.0.0.1:9/f.bin',
    );
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('New download'), findsOneWidget);
    await tester.tap(find.text('DOWNLOAD'));
    await tester.pumpAndSettle();
    verify(
      () => actions.addDownload(
        'http://127.0.0.1:9/f.bin',
        directory: any(named: 'directory'),
        fileName: 'f.bin',
        paused: false,
      ),
    ).called(1);
  });

  testWidgets('Download later adds the download paused', (tester) async {
    mockClipboard(tester, null);
    final actions = MockDownloadRepository();
    stubProbe(actions);
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((_) async => Right(_download));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).last,
      'http://127.0.0.1:9/f.bin',
    );
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download later'));
    await tester.pumpAndSettle();
    verify(
      () => actions.addDownload(
        'http://127.0.0.1:9/f.bin',
        directory: any(named: 'directory'),
        fileName: 'f.bin',
        paused: true,
      ),
    ).called(1);
  });

  testWidgets('the add dialog uses xs text', (tester) async {
    mockClipboard(tester, null);
    await pumpApp(tester);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    final titleStyle = tester
        .widget<Text>(
          find.descendant(
            of: find.byType(PdmDialog),
            matching: find.text('Add download'),
          ),
        )
        .style;
    expect(titleStyle?.fontSize, 12);
    final field = tester.widget<TextField>(find.byType(TextField).last);
    expect(field.style?.fontSize, 12);
  });

  testWidgets('the add dialog closes with the X button', (tester) async {
    mockClipboard(tester, null);
    final actions = MockDownloadRepository();
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    expect(find.byType(PdmDialog), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.byTooltip('Close'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PdmDialog), findsNothing);
    verifyNever(() => actions.addDownload(any()));
  });

  testWidgets('only a selected row has a background fill', (tester) async {
    await pumpApp(tester);
    // The innermost Container ancestor of the row's file name is the
    // row itself (the name also shows in the status bar, so .first
    // picks the table row's text).
    final rowFinder = find
        .ancestor(
          of: find.text('f.bin').first,
          matching: find.byType(Container),
        )
        .last;
    BoxDecoration? decoration() =>
        tester.widget<Container>(rowFinder).decoration as BoxDecoration?;
    expect(decoration()?.color, Colors.transparent);
    await tester.tap(
      find.descendant(of: rowFinder, matching: find.byType(Checkbox)),
    );
    await tester.pumpAndSettle();
    final scheme = Theme.of(tester.element(find.text('f.bin').first))
        .colorScheme;
    expect(decoration()?.color, scheme.surfaceContainerHigh);
  });

  testWidgets('tapping a row selects it', (tester) async {
    await pumpApp(tester);
    // The innermost Container ancestor of the row's file name is the
    // row itself (the name also shows in the status bar, so .first
    // picks the table row's text).
    final rowFinder = find
        .ancestor(
          of: find.text('f.bin').first,
          matching: find.byType(Container),
        )
        .last;
    BoxDecoration? decoration() =>
        tester.widget<Container>(rowFinder).decoration as BoxDecoration?;
    expect(decoration()?.color, Colors.transparent);
    // Tap the row's file name (not the checkbox, not the menu).
    await tester.tap(find.text('f.bin').first);
    await tester.pumpAndSettle();
    final scheme = Theme.of(tester.element(find.text('f.bin').first))
        .colorScheme;
    expect(decoration()?.color, scheme.surfaceContainerHigh);
    expect(find.text('1 selected'), findsOneWidget);
    // Tapping the same row again deselects it.
    await tester.tap(find.text('f.bin').first);
    await tester.pumpAndSettle();
    expect(decoration()?.color, Colors.transparent);
    expect(find.text('1 selected'), findsNothing);
  });

  testWidgets('tapping the row menu does not select the row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    // The menu opens (Pause is a downloading row's action).
    expect(find.text('Pause'), findsOneWidget);
    // And the row is still unselected: no bulk bar.
    expect(find.text('1 selected'), findsNothing);
  });

  testWidgets('a completed row has a Delete action', (tester) async {
    const completed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: const [completed]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Delete'), findsOneWidget);
  });

  testWidgets('a missing row shows Missing and offers Retry and Delete', (
    tester,
  ) async {
    const missing = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.missing,
      downloadedBytes: 1000,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: const [missing]);
    expect(find.text('Missing'), findsOneWidget);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Pause'), findsNothing);
  });

  testWidgets('Copy link copies the download URL to the clipboard', (
    tester,
  ) async {
    final texts = captureClipboardSet(tester);
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy link'));
    await tester.pumpAndSettle();
    expect(texts, ['http://127.0.0.1:9/f.bin']);
    expect(find.text('Link copied to clipboard'), findsOneWidget);
  });

  testWidgets('Open opens the completed file with the default app', (
    tester,
  ) async {
    final (:opener, :calls) = recordingOpener();
    final dir = Directory.systemTemp.createTempSync('pdm-open-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      fileOpener: opener,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(calls, [
      ['xdg-open', filePath],
    ]);
  });

  testWidgets('a completed multi-file torrent opens its published folder', (tester) async {
    final (:opener, :calls) = recordingOpener();
    final dir = Directory.systemTemp.createTempSync('pdm-open-torrent-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final output = Directory(p.join(dir.path, 'collection'))..createSync();
    await pumpApp(tester, fileOpener: opener, downloads: [
      Download(id: 'torrent-1', url: '', fileName: 'collection',
        state: DownloadState.completed, totalBytes: 1, downloadedBytes: 1,
        filePath: output.path, isTorrent: true, outputIsDirectory: true),
    ]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open folder'));
    await tester.pumpAndSettle();
    expect(calls, [['xdg-open', output.path]]);
  });

  testWidgets('torrent details show verified progress without HTTP fields', (tester) async {
    const torrent = Download(id: 'torrent-1', url: '', fileName: 'collection',
      state: DownloadState.downloading, totalBytes: 2, downloadedBytes: 1,
      isTorrent: true);
    await pumpApp(tester, downloads: const [torrent]);
    await tester.tap(find.text('collection').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('collection').last);
    await tester.pumpAndSettle();
    final panel = find.byType(DownloadDetailsPanel);
    expect(find.descendant(of: panel, matching: find.text('50%')), findsOneWidget);
    for (final label in ['Priority', 'Tags', 'File', 'PROGRESS', 'CONNECTIONS']) {
      expect(find.descendant(of: panel, matching: find.text(label)), findsNothing);
    }
  });

  testWidgets('a published torrent file has no HTTP or file mutation actions', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pdm-torrent-actions-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final output = File(p.join(dir.path, 'fixture.bin'))..writeAsStringSync('a');
    await pumpApp(tester, downloads: [
      Download(id: 'torrent-1', url: '', fileName: 'fixture.bin',
        state: DownloadState.completed, totalBytes: 1, downloadedBytes: 1,
        filePath: output.path, isTorrent: true),
    ]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    for (final label in ['Rename file', 'Move to...', 'Delete file', 'Copy link',
      'File integrity', 'Check for update', 'Add mirror', 'Add tag',
      'Export selected downloads']) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text('Open file'), findsOneWidget);
    expect(find.text('Remove torrent'), findsOneWidget);
  });

  testWidgets('bulk delete removes torrent rows without deleting published files', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pdm-bulk-torrent-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final torrentFile = File(p.join(dir.path, 'torrent.bin'))..writeAsStringSync('a');
    final httpFile = File(p.join(dir.path, 'f.bin'))..writeAsStringSync('b');
    final actions = MockDownloadRepository();
    when(() => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')))
      .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions, downloads: [
      completedWithFile(httpFile.path),
      Download(id: 'torrent-1', url: '', fileName: 'torrent.bin',
        state: DownloadState.completed, totalBytes: 1, downloadedBytes: 1,
        filePath: torrentFile.path, isTorrent: true),
    ]);
    await tester.tap(find.text('f.bin').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('torrent.bin').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Also delete the files from disk'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    verify(() => actions.deleteDownload('dl-1', deleteFile: true)).called(1);
    verify(() => actions.deleteDownload('torrent-1', deleteFile: false)).called(1);
  });

  testWidgets('torrent publication conflict retries the same job at a corrected destination', (tester) async {
    final engine = MockTorrentEngine();
    final submitted = <(String, String, String)>[];
    when(() => engine.retryTorrentPublication(any(), directory: any(named: 'directory'),
      name: any(named: 'name'))).thenAnswer((invocation) async {
        submitted.add((invocation.positionalArguments.single as String,
          invocation.namedArguments[#directory] as String,
          invocation.namedArguments[#name] as String));
    });
    await pumpApp(tester, actions: MockDownloadRepository(), torrentEngine: engine,
      directoryPicker: () async => '/other', downloads: const [
      Download(id: 'torrent-1', url: '', fileName: 'collection',
        state: DownloadState.failed, totalBytes: 1, downloadedBytes: 1,
        filePath: '/first/collection', isTorrent: true, outputIsDirectory: true,
        errorCode: 'torrent-destination-taken'),
    ]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry publication…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Browse'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'collection-2');
    await tester.tap(find.text('Retry publication'));
    await tester.pumpAndSettle();
    expect(submitted, [('torrent-1', '/other', 'collection-2')]);
    expect(find.text('Failed'), findsOneWidget);
    expect(find.text('collection-2'), findsNothing);
  });

  testWidgets('Show in folder opens the download folder', (tester) async {
    final (:opener, :calls) = recordingOpener();
    final dir = Directory.systemTemp.createTempSync('pdm-open-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      fileOpener: opener,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show in folder'));
    await tester.pumpAndSettle();
    expect(calls, [
      ['xdg-open', dir.path],
    ]);
  });

  testWidgets('Open and Show in folder are hidden for a downloading row', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsNothing);
    expect(find.text('Show in folder'), findsNothing);
  });

  testWidgets('Set priority submenu sets the chosen priority', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.setPriority(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions, downloads: const [_queuedDownload]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set priority'));
    await tester.pumpAndSettle();
    expect(find.text('High'), findsOneWidget);
    expect(find.text('Normal'), findsOneWidget);
    expect(find.text('Low'), findsOneWidget);
    await tester.tap(find.text('High'));
    await tester.pumpAndSettle();
    verify(() => actions.setPriority('dl-1', 1)).called(1);
    // The whole menu closes after the choice.
    expect(find.text('Copy link'), findsNothing);
  });

  testWidgets('Set priority submenu marks the current priority', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.setPriority(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions, downloads: const [_queuedDownload]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set priority'));
    await tester.pumpAndSettle();
    // The default row is normal priority (0).
    final normal = find.ancestor(
      of: find.text('Normal'),
      matching: find.byType(MenuItemButton),
    );
    expect(
      find.descendant(of: normal, matching: find.byIcon(Icons.check)),
      findsOneWidget,
    );
    final high = find.ancestor(
      of: find.text('High'),
      matching: find.byType(MenuItemButton),
    );
    expect(
      find.descendant(of: high, matching: find.byIcon(Icons.check)),
      findsNothing,
    );
  });

  testWidgets('Set priority is hidden for a completed row', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pdm-prio-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(tester, downloads: [completedWithFile(filePath)]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Set priority'), findsNothing);
  });

  testWidgets('Set priority is hidden for a downloading row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Set priority'), findsNothing);
  });

  testWidgets('Submenu entries open on tap, not on hover, and show a chevron', (
    tester,
  ) async {
    await pumpApp(tester, downloads: const [_queuedDownload]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    // Hovering a submenu row does not open it.
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('Set priority')));
    await tester.pumpAndSettle();
    expect(find.text('High'), findsNothing);
    // Both submenu rows carry a trailing chevron.
    for (final label in ['Set priority', 'Add tag']) {
      final row = find.ancestor(
        of: find.text(label),
        matching: find.byType(MenuItemButton),
      );
      expect(
        find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
        findsOneWidget,
      );
    }
    // A tap opens it; a second tap closes it.
    await tester.tap(find.text('Set priority'));
    await tester.pumpAndSettle();
    expect(find.text('High'), findsOneWidget);
    await tester.tap(find.text('Set priority'));
    await tester.pumpAndSettle();
    expect(find.text('High'), findsNothing);
    // The Add tag submenu behaves the same way.
    await mouse.moveTo(tester.getCenter(find.text('Add tag')));
    await tester.pumpAndSettle();
    expect(find.text('New tag...'), findsNothing);
    await tester.tap(find.text('Add tag'));
    await tester.pumpAndSettle();
    expect(find.text('New tag...'), findsOneWidget);
  });

  testWidgets('Add tag submenu lists known tags with checks', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.addTag(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    when(() => actions.removeTag(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    const first = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 250,
      tags: ['iso'],
    );
    const second = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 250,
      tags: ['iso', 'music'],
    );
    await pumpApp(tester, downloads: const [first, second], actions: actions);
    // The list shows newest first, so target the a.bin row by name.
    final rowFinder = find
        .ancestor(
          of: find.text('a.bin').first,
          matching: find.byType(Container),
        )
        .last;
    await tester.tap(
      find.descendant(of: rowFinder, matching: find.byTooltip('Actions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add tag'));
    await tester.pumpAndSettle();
    expect(find.text('iso'), findsOneWidget);
    expect(find.text('music'), findsOneWidget);
    expect(find.text('New tag...'), findsOneWidget);
    // a.bin has iso, but not music.
    final iso = find.ancestor(
      of: find.text('iso'),
      matching: find.byType(MenuItemButton),
    );
    expect(
      find.descendant(of: iso, matching: find.byIcon(Icons.check)),
      findsOneWidget,
    );
    final music = find.ancestor(
      of: find.text('music'),
      matching: find.byType(MenuItemButton),
    );
    expect(
      find.descendant(of: music, matching: find.byIcon(Icons.check)),
      findsNothing,
    );
    // Tapping music adds it to a.bin and closes the menu.
    await tester.tap(find.text('music'));
    await tester.pumpAndSettle();
    verify(() => actions.addTag('dl-1', 'music')).called(1);
    expect(find.text('Copy link'), findsNothing);
  });

  testWidgets('Add tag submenu toggles a tag off', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.addTag(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    when(() => actions.removeTag(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    const first = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 250,
      tags: ['iso'],
    );
    await pumpApp(tester, downloads: const [first], actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add tag'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('iso'));
    await tester.pumpAndSettle();
    verify(() => actions.removeTag('dl-1', 'iso')).called(1);
  });

  testWidgets('New tag... opens a dialog and adds the tag', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.addTag(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add tag'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New tag...'));
    await tester.pumpAndSettle();
    expect(find.text('New tag'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'docs');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    verify(() => actions.addTag('dl-1', 'docs')).called(1);
  });

  testWidgets('Delete file deletes only the file and keeps the row', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.deleteFile(any()))
        .thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-delete-file-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete file'));
    await tester.pumpAndSettle();
    verify(() => actions.deleteFile('dl-1')).called(1);
  });

  testWidgets('Delete file is hidden for a downloading row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Delete file'), findsNothing);
  });

  testWidgets('Rename file renames the completed download', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.renameFile(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-rename-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename file'));
    await tester.pumpAndSettle();
    // The rename dialog is prefilled with the current name.
    expect(find.text('Rename file'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'g.bin');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    verify(() => actions.renameFile('dl-1', 'g.bin')).called(1);
  });

  testWidgets('Rename file is hidden for a downloading row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Rename file'), findsNothing);
  });

  testWidgets('Move to moves the completed download', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.moveFile(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-move-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    final target = Directory(p.join(dir.path, 'other'))..createSync();
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
      directoryPicker: () async => target.path,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to...'));
    await tester.pumpAndSettle();
    verify(() => actions.moveFile('dl-1', target.path)).called(1);
  });

  testWidgets('Move to does nothing when the picker is cancelled', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.moveFile(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-move-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
      directoryPicker: () async => null,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to...'));
    await tester.pumpAndSettle();
    verifyNever(() => actions.moveFile(any(), any()));
  });

  testWidgets('Move to is hidden for a downloading row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Move to...'), findsNothing);
  });

  testWidgets('Change URL changes the failed download link', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.changeUrl(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    const failed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.failed,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: [failed], actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change URL'));
    await tester.pumpAndSettle();
    // The dialog opens with the current URL prefilled.
    expect(find.text('Change URL'), findsOneWidget);
    await tester.enterText(
      find.byType(TextField).last,
      'http://127.0.0.1:9/g.bin',
    );
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    verify(() => actions.changeUrl('dl-1', 'http://127.0.0.1:9/g.bin'))
        .called(1);
  });

  testWidgets('Change URL is hidden for a completed row', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pdm-change-url-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(tester, downloads: [completedWithFile(filePath)]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Change URL'), findsNothing);
  });

  testWidgets('Check for update reports an unchanged remote file', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.checkForUpdate(any())).thenAnswer(
      (_) async => const Right(
        UpdateCheckResult(
          hasUpdate: false,
          inconclusive: false,
          newTotalBytes: 1000,
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('pdm-update-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check for update'));
    await tester.pumpAndSettle();
    expect(find.text('The remote file has not changed'), findsOneWidget);
    verify(() => actions.checkForUpdate('dl-1')).called(1);
  });

  testWidgets('Check for update offers to download the newer version', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.checkForUpdate(any())).thenAnswer(
      (_) async => const Right(
        UpdateCheckResult(
          hasUpdate: true,
          inconclusive: false,
          newTotalBytes: 2048,
        ),
      ),
    );
    when(() => actions.retryDownload(any()))
        .thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-update-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check for update'));
    await tester.pumpAndSettle();
    expect(find.text('A newer version is available (2.0 KiB)'), findsOneWidget);
    // 'Download' also matches the table's Download column header,
    // so scope the tap to the snackbar's action.
    await tester.tap(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('Download'),
      ),
    );
    await tester.pumpAndSettle();
    verify(() => actions.retryDownload('dl-1')).called(1);
  });

  testWidgets('Check for update reports when it cannot tell', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.checkForUpdate(any())).thenAnswer(
      (_) async => const Right(
        UpdateCheckResult(
          hasUpdate: false,
          inconclusive: true,
          newTotalBytes: -1,
        ),
      ),
    );
    final dir = Directory.systemTemp.createTempSync('pdm-update-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check for update'));
    await tester.pumpAndSettle();
    expect(
      find.text('Could not determine whether an update is available'),
      findsOneWidget,
    );
  });

  testWidgets('File integrity reports only that the file size matches', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.verifyFile(any()))
        .thenAnswer((_) async => const Right(IntegrityResult.ok(bytes: 2048)));
    final dir = Directory.systemTemp.createTempSync('pdm-integrity-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    await pumpApp(
      tester,
      downloads: [completedWithFile(filePath)],
      actions: actions,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File integrity'));
    await tester.pumpAndSettle();
    expect(
      find.text('File size matches (2.0 KiB); contents not verified'),
      findsOneWidget,
    );
    verify(() => actions.verifyFile('dl-1')).called(1);
  });

  testWidgets('File integrity is hidden for a downloading row', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('File integrity'), findsNothing);
  });

  testWidgets('Add mirror asks for a URL and adds it', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.addMirror(any(), any()))
        .thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add mirror'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).last,
      'http://127.0.0.1:9/m.bin',
    );
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    verify(() => actions.addMirror('dl-1', 'http://127.0.0.1:9/m.bin'))
        .called(1);
  });

  testWidgets('Add mirror does nothing when the dialog is cancelled', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add mirror'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    verifyNever(() => actions.addMirror(any(), any()));
  });

  testWidgets('Check for update is hidden for a failed row', (tester) async {
    const failed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.failed,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: [failed]);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Check for update'), findsNothing);
  });

  testWidgets('Export selected downloads writes their URLs to a file', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('pdm-export-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final target = p.join(dir.path, 'downloads.txt');
    const first = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.completed,
      totalBytes: 100,
    );
    const second = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.downloading,
      totalBytes: 200,
    );
    await pumpApp(
      tester,
      downloads: const [first, second],
      saveFile: (_, contents) async {
        File(target).writeAsStringSync(contents);
        return true;
      },
    );
    // Select both rows by tapping their file names.
    await tester.tap(find.text('a.bin').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.bin').first);
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.tap(find.byTooltip('Actions').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export selected downloads'));
    await tester.pumpAndSettle();
    expect(
      File(target).readAsStringSync(),
      'http://127.0.0.1:9/a.bin\nhttp://127.0.0.1:9/b.bin\n',
    );
    expect(find.text('Exported 2 downloads'), findsOneWidget);
  });

  testWidgets('Export with no selection exports only the row', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pdm-export-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final target = p.join(dir.path, 'downloads.txt');
    const first = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.completed,
      totalBytes: 100,
    );
    const second = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.downloading,
      totalBytes: 200,
    );
    await pumpApp(
      tester,
      downloads: const [first, second],
      saveFile: (_, contents) async {
        File(target).writeAsStringSync(contents);
        return true;
      },
    );
    // The list shows newest first, so the first Actions button in
    // the tree is the b.bin row's; target the a.bin row instead.
    final rowFinder = find
        .ancestor(
          of: find.text('a.bin').first,
          matching: find.byType(Container),
        )
        .last;
    await tester.tap(
      find.descendant(of: rowFinder, matching: find.byTooltip('Actions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export selected downloads'));
    await tester.pumpAndSettle();
    expect(File(target).readAsStringSync(), 'http://127.0.0.1:9/a.bin\n');
    expect(find.text('Exported 1 download'), findsOneWidget);
  });

  testWidgets('Export does nothing when the save dialog is cancelled', (
    tester,
  ) async {
    await pumpApp(tester, saveFile: (_, _) async => false);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export selected downloads'));
    await tester.pumpAndSettle();
    expect(find.text('Exported 1 download'), findsNothing);
  });

  testWidgets('deleting a row calls deleteDownload', (tester) async {
    final actions = MockDownloadRepository();
    when(
      () =>
          actions.deleteDownload('dl-1', deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    verify(() => actions.deleteDownload('dl-1', deleteFile: false)).called(1);
  });

  testWidgets('deleting a completed row asks whether to delete the file', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    // A real file on disk: the dialog only shows when one exists.
    final dir = Directory.systemTemp.createTempSync('pdm-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    final completed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
      filePath: filePath,
    );
    await pumpApp(tester, downloads: [completed], actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    // The dialog asks; nothing is deleted yet.
    expect(find.text('Delete download'), findsOneWidget);
    verifyNever(() => actions.deleteDownload(any()));
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.text('Delete'),
      ),
    );
    await tester.pumpAndSettle();
    verify(() => actions.deleteDownload('dl-1', deleteFile: false)).called(1);
  });

  testWidgets('checking the delete-file box deletes the file too', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    final completed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
      filePath: filePath,
    );
    await pumpApp(tester, downloads: [completed], actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete download'), findsOneWidget);
    await tester.tap(find.text('Also delete the file from disk'));
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.text('Delete'),
      ),
    );
    await tester.pumpAndSettle();
    verify(() => actions.deleteDownload('dl-1', deleteFile: true)).called(1);
  });

  testWidgets('cancelling the delete dialog deletes nothing', (tester) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    final completed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
      filePath: filePath,
    );
    await pumpApp(tester, downloads: [completed], actions: actions);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete download'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.text('Cancel'),
      ),
    );
    await tester.pumpAndSettle();
    verifyNever(() => actions.deleteDownload(any()));
  });

  /// A real file on disk, so the delete dialog would otherwise ask whether
  /// to delete it.
  ({Download download, Directory dir}) deleteFixture() {
    final dir = Directory.systemTemp.createTempSync('pdm-delete-');
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    return (download: completedWithFile(filePath), dir: dir);
  }

  testWidgets('the delete action can remove the row without asking', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    final fixture = deleteFixture();
    addTearDown(() => fixture.dir.deleteSync(recursive: true));
    final settingsPath = p.join(fixture.dir.path, 'settings.json');
    File(settingsPath).writeAsStringSync('{"deleteAction":"removeOnly"}');
    await pumpApp(
      tester,
      downloads: [fixture.download],
      actions: actions,
      settingsPath: settingsPath,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete download'), findsNothing);
    verify(() => actions.deleteDownload('dl-1', deleteFile: false)).called(1);
  });

  testWidgets('the delete action can delete the file without asking', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    final fixture = deleteFixture();
    addTearDown(() => fixture.dir.deleteSync(recursive: true));
    final settingsPath = p.join(fixture.dir.path, 'settings.json');
    File(settingsPath).writeAsStringSync('{"deleteAction":"deleteFile"}');
    await pumpApp(
      tester,
      downloads: [fixture.download],
      actions: actions,
      settingsPath: settingsPath,
    );
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete download'), findsNothing);
    verify(() => actions.deleteDownload('dl-1', deleteFile: true)).called(1);
  });

  testWidgets('bulk delete asks once for the whole selection', (tester) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.deleteDownload(any(), deleteFile: any(named: 'deleteFile')),
    ).thenAnswer((_) async => const Right(unit));
    final dir = Directory.systemTemp.createTempSync('pdm-delete-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final filePath = p.join(dir.path, 'f.bin');
    File(filePath).writeAsStringSync('x');
    final completed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
      filePath: filePath,
    );
    const downloading = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/g.bin',
      fileName: 'g.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    await pumpApp(
      tester,
      downloads: [completed, downloading],
      actions: actions,
    );
    await tester.tap(find.text('f.bin').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('g.bin').first);
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete 2 downloads'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.text('Delete'),
      ),
    );
    await tester.pumpAndSettle();
    verify(() => actions.deleteDownload('dl-1', deleteFile: false)).called(1);
    verify(() => actions.deleteDownload('dl-2', deleteFile: false)).called(1);
  });

  testWidgets('the row icon follows the download state', (tester) async {
    const downloading = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const paused = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.paused,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const completed = Download(
      id: 'dl-3',
      url: 'http://127.0.0.1:9/c.bin',
      fileName: 'c.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
    );
    const failed = Download(
      id: 'dl-4',
      url: 'http://127.0.0.1:9/d.bin',
      fileName: 'd.bin',
      state: DownloadState.failed,
      downloadedBytes: 100,
      totalBytes: 1000,
    );
    await pumpApp(
      tester,
      downloads: const [downloading, paused, completed, failed],
    );
    // The icon sits in the name cell's Row, right before the name.
    IconData iconBefore(String name) {
      final nameRow = find
          .ancestor(of: find.text(name).first, matching: find.byType(Row))
          .last;
      final icon = tester.widget<Icon>(
        find.descendant(of: nameRow, matching: find.byType(Icon)).first,
      );
      return icon.icon!;
    }

    expect(iconBefore('a.bin'), Icons.arrow_downward);
    expect(iconBefore('b.bin'), Icons.play_arrow);
    expect(iconBefore('c.bin'), Icons.folder);
    expect(iconBefore('d.bin'), Icons.insert_drive_file);
  });

  testWidgets('the select dropdown offers the FDM options', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    for (final option in [
      'All',
      'Downloads only',
      'Uploads only',
      'Completed',
      'Stopped',
    ]) {
      expect(find.text(option), findsWidgets);
    }
  });

  testWidgets('selecting Completed selects only the completed rows', (
    tester,
  ) async {
    const downloading = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const paused = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.paused,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const completed = Download(
      id: 'dl-3',
      url: 'http://127.0.0.1:9/c.bin',
      fileName: 'c.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: const [downloading, paused, completed]);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    // 'Completed' also shows as the completed row's status text; the
    // menu item is the last match (the popup lives in the Overlay).
    await tester.tap(find.text('Completed').last);
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
  });

  testWidgets('selecting Stopped selects only the stopped rows', (
    tester,
  ) async {
    const downloading = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const paused = Download(
      id: 'dl-2',
      url: 'http://127.0.0.1:9/b.bin',
      fileName: 'b.bin',
      state: DownloadState.paused,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const failed = Download(
      id: 'dl-3',
      url: 'http://127.0.0.1:9/c.bin',
      fileName: 'c.bin',
      state: DownloadState.failed,
      downloadedBytes: 100,
      totalBytes: 1000,
    );
    await pumpApp(tester, downloads: const [downloading, paused, failed]);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stopped'));
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
  });

  testWidgets('selecting Uploads only selects nothing', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Uploads only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('selected'), findsNothing);
  });

  testWidgets('the toolbar select menus use xs text in compact rows', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.text('Newest'));
    await tester.pumpAndSettle();
    for (final option in [
      'Newest',
      'Old',
      'A-Z',
      'Z-A',
      'By size: large',
      'By size: small',
      'By status: ascending',
      'By status: descending',
    ]) {
      expect(find.text(option), findsWidgets);
    }
    // The menu item text is xs (12px) like the table rows.
    final menuText = tester.widget<Text>(find.text('By size: large').last);
    expect(menuText.style?.fontSize, 12);
    // The menu rows are compact (32px, not the 48px default).
    final items = tester.widgetList<PopupMenuItem<DownloadSort>>(
      find.byType(PopupMenuItem<DownloadSort>),
    );
    expect(items.length, 8);
    expect(items.every((item) => item.height == 32), isTrue);
  });

  testWidgets('a probe that throws resets the add dialog', (tester) async {
    mockClipboard(tester, null);
    final actions = MockDownloadRepository();
    when(() => actions.probeUrl(any()))
        .thenThrow(StateError('PdmEngine disposed'));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('Add download'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).last,
      'http://127.0.0.1:9/f.bin',
    );
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    // The spinner must stop even when the probe threw: otherwise the
    // dialog is stuck in "Checking link…" with OK disabled.
    expect(find.text('Checking link…'), findsNothing);
    expect(find.textContaining('PdmEngine disposed'), findsOneWidget);
    // OK is enabled again: a second tap probes again instead of the
    // dialog sitting there with a dead button.
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    verify(() => actions.probeUrl(any())).called(2);
    expect(find.textContaining('PdmEngine disposed'), findsOneWidget);
    expect(find.text('New download'), findsNothing);
    verifyNever(() => actions.addDownload(any()));
  });

  testWidgets('Pause all includes queued and active torrent jobs', (tester) async {
    const active = Download(id: 'active', url: '', fileName: 'collection',
      state: DownloadState.downloading, totalBytes: 3, isTorrent: true);
    final queued = active.copyWith(id: 'queued', state: DownloadState.queued);
    final actions = MockDownloadRepository();
    when(() => actions.pauseDownload(any())).thenAnswer((_) async => const Right(unit));
    await pumpApp(tester, actions: actions, downloads: [active, queued]);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pause all'));
    await tester.pumpAndSettle();
    verify(() => actions.pauseDownload('active')).called(1);
    verify(() => actions.pauseDownload('queued')).called(1);
  });

  testWidgets('Pause all reports failed pauses', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.pauseDownload(any()))
        .thenAnswer((_) async => const Left(UnexpectedFailure('Pause failed')));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pause all'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Pause failed'), findsOneWidget);
  });

  testWidgets('Resume all reports failed resumes', (tester) async {
    const paused = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.paused,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    final actions = MockDownloadRepository();
    when(
      () => actions.resumeDownload(any()),
    ).thenAnswer((_) async => const Left(UnexpectedFailure('Resume failed')));
    await pumpApp(tester, downloads: const [paused], actions: actions);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Resume all'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Resume failed'), findsOneWidget);
  });

  testWidgets('bulk Pause reports failures for the selection', (tester) async {
    final actions = MockDownloadRepository();
    when(() => actions.pauseDownload(any()))
        .thenAnswer((_) async => const Left(UnexpectedFailure('Pause failed')));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('f.bin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pause'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Pause failed'), findsOneWidget);
    // The failed rows stay selected so the user can retry.
    expect(find.text('1 selected'), findsOneWidget);
  });

  testWidgets('bulk Cancel reports failures for the selection', (tester) async {
    final actions = MockDownloadRepository();
    when(
      () => actions.cancelDownload(any()),
    ).thenAnswer((_) async => const Left(UnexpectedFailure('Cancel failed')));
    await pumpApp(tester, actions: actions);
    await tester.tap(find.text('f.bin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Cancel failed'), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
  });

  testWidgets('the right-side menu uses xs text in compact rows', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text('Pause all'), findsOneWidget);
    expect(find.text('Resume all'), findsOneWidget);
    expect(find.text('Paste urls from clipboard'), findsOneWidget);
    expect(find.text('Paste urls from file'), findsOneWidget);
    expect(find.text('Export/Import'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('About'), findsOneWidget);
    expect(find.text('Quit'), findsOneWidget);
    final menuText = tester.widget<Text>(find.text('Pause all'));
    expect(menuText.style?.fontSize, 12);
    final items = tester.widgetList<PopupMenuItem<String>>(
      find.byType(PopupMenuItem<String>),
    );
    expect(items.length, 8);
    expect(items.every((item) => item.height == 32), isTrue);
    // Pause/Resume | paste actions | Export/Import | Settings, About, Quit.
    final dividers = find.byType(PopupMenuDivider);
    expect(dividers, findsNWidgets(2));
    expect(
      tester.getCenter(dividers.at(0)).dy,
      greaterThan(tester.getCenter(find.text('Resume all')).dy),
    );
    expect(
      tester.getCenter(dividers.at(0)).dy,
      lessThan(tester.getCenter(find.text('Paste urls from clipboard')).dy),
    );
    expect(
      tester.getCenter(dividers.at(1)).dy,
      greaterThan(tester.getCenter(find.text('Export/Import')).dy),
    );
    expect(
      tester.getCenter(dividers.at(1)).dy,
      lessThan(tester.getCenter(find.text('About')).dy),
    );
  });

  testWidgets(
    'Paste urls from clipboard adds every URL and reports the count',
    (tester) async {
      mockClipboard(
        tester,
        'https://example.com/a.bin\n'
        'not a url\n'
        'https://example.com/b.bin\n',
      );
      final actions = MockDownloadRepository();
      when(
        () => actions.addDownload(
          any(),
          conflictPolicy: any(named: 'conflictPolicy'),
        ),
      ).thenAnswer((_) async => const Right(_download));
      final tempDir = Directory.systemTemp.createTempSync();
      addTearDown(() => tempDir.deleteSync(recursive: true));
      await pumpApp(
        tester,
        actions: actions,
        settingsPath: p.join(tempDir.path, 'settings.json'),
      );
      await tester.tap(find.byTooltip('Menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Paste urls from clipboard'));
      await tester.pumpAndSettle();
      verify(
        () => actions.addDownload(
          'https://example.com/a.bin',
          conflictPolicy: FileConflictPolicy.rename,
        ),
      ).called(1);
      verify(
        () => actions.addDownload(
          'https://example.com/b.bin',
          conflictPolicy: FileConflictPolicy.rename,
        ),
      ).called(1);
      expect(find.text('Added 2 download(s)'), findsOneWidget);
    },
  );

  testWidgets('Paste urls from clipboard with no URLs adds nothing', (
    tester,
  ) async {
    mockClipboard(tester, 'just some text\nno urls here');
    final actions = MockDownloadRepository();
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    await pumpApp(
      tester,
      actions: actions,
      settingsPath: p.join(tempDir.path, 'settings.json'),
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste urls from clipboard'));
    await tester.pumpAndSettle();
    verifyNever(() => actions.addDownload(any()));
    expect(find.text('No valid URLs found'), findsOneWidget);
  });

  testWidgets('Paste urls from file adds the URLs from the picked file', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final urlsFile = File(p.join(tempDir.path, 'urls.txt'))
      ..writeAsStringSync(
        'https://example.com/a.bin\n'
        'https://example.com/b.bin\n',
      );
    final actions = MockDownloadRepository();
    when(
      () => actions.addDownload(
        any(),
        conflictPolicy: any(named: 'conflictPolicy'),
      ),
    ).thenAnswer((_) async => const Right(_download));
    await pumpApp(
      tester,
      actions: actions,
      settingsPath: p.join(tempDir.path, 'settings.json'),
      pickFile: () async => urlsFile.path,
      readText: (path) async => File(path).readAsStringSync(),
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste urls from file'));
    await tester.pumpAndSettle();
    verify(
      () => actions.addDownload(
        'https://example.com/a.bin',
        conflictPolicy: FileConflictPolicy.rename,
      ),
    ).called(1);
    verify(
      () => actions.addDownload(
        'https://example.com/b.bin',
        conflictPolicy: FileConflictPolicy.rename,
      ),
    ).called(1);
    expect(find.text('Added 2 download(s)'), findsOneWidget);
  });

  testWidgets('Paste urls from file with a cancelled picker does nothing', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    await pumpApp(tester, actions: actions, pickFile: () async => null);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste urls from file'));
    await tester.pumpAndSettle();
    verifyNever(() => actions.addDownload(any()));
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Export all downloads writes every URL to the picked file', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final outFile = File(p.join(tempDir.path, 'downloads.txt'));
    const a = Download(
      id: 'dl-1',
      url: 'https://example.com/a.bin',
      fileName: 'a.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
    );
    const b = Download(
      id: 'dl-2',
      url: 'https://example.com/b.bin',
      fileName: 'b.bin',
      state: DownloadState.completed,
      downloadedBytes: 1000,
      totalBytes: 1000,
    );
    await pumpApp(
      tester,
      downloads: const [a, b],
      saveFile: (_, contents) async {
        outFile.writeAsStringSync(contents);
        return true;
      },
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export all downloads'));
    await tester.pumpAndSettle();
    expect(
      outFile.readAsStringSync(),
      'https://example.com/a.bin\nhttps://example.com/b.bin\n',
    );
    expect(find.text('Exported 2 download(s)'), findsOneWidget);
  });

  testWidgets(
    'Export/Import submenu opens on tap, not on hover, and shows a chevron',
    (tester) async {
      await pumpApp(tester);
      await tester.tap(find.byTooltip('Menu'));
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text('Export/Import')));
      await tester.pumpAndSettle();
      expect(find.text('Export all downloads'), findsNothing);
      final row = find.ancestor(
        of: find.text('Export/Import'),
        matching: find.byType(MenuItemButton),
      );
      expect(
        find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
        findsOneWidget,
      );
      await tester.tap(find.text('Export/Import'));
      await tester.pumpAndSettle();
      expect(find.text('Export all downloads'), findsOneWidget);
      await tester.tap(find.text('Export/Import'));
      await tester.pumpAndSettle();
      expect(find.text('Export all downloads'), findsNothing);
    },
  );

  Future<void> selectImportDownloads(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import downloads'));
    await tester.pumpAndSettle();
  }

  testWidgets('cancelling the import picker does not read a file', (
    tester,
  ) async {
    var reads = 0;
    await pumpApp(
      tester,
      pickFile: () async => null,
      readText: (_) async {
        reads++;
        return '';
      },
    );
    await selectImportDownloads(tester);
    expect(reads, 0);
  });

  testWidgets('an unreadable import reports the existing file error', (
    tester,
  ) async {
    await pumpApp(
      tester,
      pickFile: () async => '/unreadable',
      readText: (_) async =>
          throw const FileSystemException('permission denied'),
    );
    await selectImportDownloads(tester);
    expect(find.textContaining('Could not read the file:'), findsOneWidget);
  });

  testWidgets('an import that finishes after unmount does not add downloads', (
    tester,
  ) async {
    final read = Completer<String>();
    final actions = MockDownloadRepository();
    await pumpApp(
      tester,
      actions: actions,
      pickFile: () async => '/pending',
      readText: (_) => read.future,
    );
    await selectImportDownloads(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    read.complete('https://example.test/file');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    verifyZeroInteractions(actions);
  });

  testWidgets('Import downloads adds the URLs from the picked file', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final inFile = File(p.join(tempDir.path, 'in.txt'))
      ..writeAsStringSync(
        'https://example.com/a.bin\nhttps://example.com/b.bin\n',
      );
    final actions = MockDownloadRepository();
    when(
      () => actions.addDownload(
        any(),
        conflictPolicy: any(named: 'conflictPolicy'),
      ),
    ).thenAnswer((_) async => const Right(_download));
    await pumpApp(
      tester,
      actions: actions,
      settingsPath: p.join(tempDir.path, 'settings.json'),
      pickFile: () async => inFile.path,
      readText: (path) async => File(path).readAsStringSync(),
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import downloads'));
    await tester.pumpAndSettle();
    verify(
      () => actions.addDownload(
        'https://example.com/a.bin',
        conflictPolicy: FileConflictPolicy.rename,
      ),
    ).called(1);
    verify(
      () => actions.addDownload(
        'https://example.com/b.bin',
        conflictPolicy: FileConflictPolicy.rename,
      ),
    ).called(1);
    expect(find.text('Added 2 download(s)'), findsOneWidget);
  });

  testWidgets('Export settings writes the current settings as JSON', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final settingsPath = p.join(tempDir.path, 'settings.json');
    File(settingsPath).writeAsStringSync(
      jsonEncode({
        'fileConflictPolicy': 'rename',
        'recentSaveDirectories': ['/tmp/a', '/tmp/b'],
      }),
    );
    final outFile = File(p.join(tempDir.path, 'out.json'));
    await pumpApp(
      tester,
      settingsPath: settingsPath,
      saveFile: (_, contents) async {
        outFile.writeAsStringSync(contents);
        return true;
      },
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export settings'));
    await tester.pumpAndSettle();
    final exported =
        jsonDecode(outFile.readAsStringSync()) as Map<String, Object?>;
    expect(exported['fileConflictPolicy'], 'rename');
    expect(exported['recentSaveDirectories'], ['/tmp/a', '/tmp/b']);
    expect(find.text('Settings exported'), findsOneWidget);
  });

  testWidgets('Import settings with a valid file persists the settings', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final settingsPath = p.join(tempDir.path, 'settings.json');
    final inFile = File(p.join(tempDir.path, 'in.json'))
      ..writeAsStringSync(
        jsonEncode({
          'fileConflictPolicy': 'overwrite',
          'recentSaveDirectories': ['/tmp/x'],
        }),
      );
    await pumpApp(
      tester,
      settingsPath: settingsPath,
      pickFile: () async => inFile.path,
      readText: (path) async => File(path).readAsStringSync(),
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import settings'));
    await tester.pumpAndSettle();
    final imported = jsonDecode(
      File(settingsPath).readAsStringSync(),
    ) as Map<String, Object?>;
    expect(imported['fileConflictPolicy'], 'overwrite');
    expect(imported['recentSaveDirectories'], ['/tmp/x']);
    expect(find.text('Settings imported'), findsOneWidget);
  });

  testWidgets('Import settings with an invalid file shows an error', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final settingsPath = p.join(tempDir.path, 'settings.json');
    final inFile = File(p.join(tempDir.path, 'in.json'))
      ..writeAsStringSync('not json at all');
    await pumpApp(
      tester,
      settingsPath: settingsPath,
      pickFile: () async => inFile.path,
      readText: (path) async => File(path).readAsStringSync(),
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export/Import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import settings'));
    await tester.pumpAndSettle();
    expect(find.text('Could not import settings'), findsOneWidget);
    expect(File(settingsPath).existsSync(), isFalse);
  });

  testWidgets('About opens a dialog with the app name and version', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('About'));
    await tester.pumpAndSettle();
    // The title bar already shows the app name, so scope the dialog
    // assertions to the dialog itself.
    final dialog = find.byType(PdmDialog);
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(
        of: dialog,
        matching: find.text('Ponta Download Manager'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('Version 0.1.0')),
      findsOneWidget,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(PdmDialog), findsNothing);
  });

  testWidgets('Quit calls the quit action', (tester) async {
    var quitCalls = 0;
    await pumpApp(
      tester,
      quitApp: () async {
        quitCalls++;
      },
    );
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Quit'));
    await tester.pumpAndSettle();
    expect(quitCalls, 1);
  });

  testWidgets('the row menu uses xs text in compact rows', (tester) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.text('Add mirror'), findsOneWidget);
    expect(find.text('Perform virus check'), findsOneWidget);
    expect(find.text('Add tag'), findsOneWidget);
    expect(find.text('Export selected downloads'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    // The menu item text is xs (12px) like the table rows.
    final menuText = tester.widget<Text>(find.text('Pause'));
    expect(menuText.style?.fontSize, 12);
    // The menu rows are compact (32px, not the 48px default).
    final items = tester.widgetList<PopupMenuItem<String>>(
      find.byType(PopupMenuItem<String>),
    );
    expect(items.length, 8);
    expect(items.every((item) => item.height == 32), isTrue);
  });
  testWidgets('the row menu separates its sections with dividers', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    // Downloading row: the file-actions group is empty (no finished
    // file, and a running job keeps the priority it started with),
    // so the menu is Pause, Cancel | link and tools | Delete, with
    // two dividers.
    final dividers = find.byType(PopupMenuDivider);
    expect(dividers, findsNWidgets(2));
    expect(
      tester.getCenter(dividers.at(0)).dy,
      greaterThan(tester.getCenter(find.text('Cancel')).dy),
    );
    expect(
      tester.getCenter(dividers.at(0)).dy,
      lessThan(tester.getCenter(find.text('Copy link')).dy),
    );
    expect(
      tester.getCenter(dividers.at(1)).dy,
      greaterThan(tester.getCenter(find.text('Export selected downloads')).dy),
    );
    expect(
      tester.getCenter(dividers.at(1)).dy,
      lessThan(tester.getCenter(find.text('Delete')).dy),
    );
  });
  testWidgets('the window keeps its rounded frame when opening Settings', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync();
    addTearDown(() => temp.deleteSync(recursive: true));
    await pumpApp(
      tester,
      settingsPath: p.join(temp.path, 'settings.json'),
      browserIntegration: const BrowserIntegrationSnapshot(statuses: []),
    );
    final frame = find.ancestor(
      of: find.byType(Scaffold),
      matching: find.byType(ClipRRect),
    );
    expect(frame, findsOneWidget);
    expect(
      tester.widget<ClipRRect>(frame).borderRadius,
      BorderRadius.circular(10),
    );

    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    expect(find.byType(SettingsScreen), findsOneWidget);
    final settingsFrame = find.ancestor(
      of: find.byType(SettingsScreen),
      matching: find.byType(ClipRRect),
    );
    expect(settingsFrame, findsOneWidget);
    expect(
      tester.widget<ClipRRect>(settingsFrame).borderRadius,
      BorderRadius.circular(10),
    );
  });

  testWidgets('Perform virus check is disabled and does nothing', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('Perform virus check'), findsOneWidget);
    final item = find.ancestor(
      of: find.text('Perform virus check'),
      matching: find.byType(PopupMenuItem<String>),
    );
    expect(tester.widget<PopupMenuItem<String>>(item).enabled, isFalse);
    await tester.tap(find.text('Perform virus check'));
    await tester.pumpAndSettle();
    // The disabled item fires nothing: the menu stays open, no
    // snackbar appears.
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('the status bar uses xs text and a bigger snail toggle', (
    tester,
  ) async {
    await pumpApp(tester);
    // The speeds show in the table and the status bar; the last
    // match is the status bar one.
    final downloadSpeed = tester.widget<Text>(find.text('250 B/s').last);
    expect(downloadSpeed.style?.fontSize, 12);
    final uploadSpeed = tester.widget<Text>(find.text('0 B/s').last);
    expect(uploadSpeed.style?.fontSize, 12);
    // The snail toggle is bigger than the 14px icon it had.
    final snail = tester.widget<SnailIcon>(find.byType(SnailIcon));
    expect(snail.size, 16);
  });

  testWidgets('the status bar shows the selected download name only', (
    tester,
  ) async {
    await pumpApp(tester);
    // Nothing selected: the file name shows only in the table row.
    expect(find.text('f.bin'), findsOneWidget);
    // Select the row: the name appears in the status bar too.
    await tester.tap(find.text('f.bin'));
    await tester.pumpAndSettle();
    expect(find.text('f.bin'), findsNWidgets(2));
    // The status bar name is xs and its button sits flush to the
    // right edge (950px wide minus the 12px bar padding).
    final statusName = tester.widget<Text>(find.text('f.bin').last);
    expect(statusName.style?.fontSize, 12);
    final statusButton = find.ancestor(
      of: find.text('f.bin').last,
      matching: find.byType(InkWell),
    );
    expect(tester.getBottomRight(statusButton).dx, closeTo(938, 1));
  });

  testWidgets(
    'the status bar file name button is a compact select-like button',
    (tester) async {
      await pumpApp(tester);
      // Nothing selected: no name button at all.
      expect(find.byIcon(Icons.arrow_drop_up), findsNothing);
      // Select the row: the button appears at the far right.
      await tester.tap(find.text('f.bin').first);
      await tester.pumpAndSettle();
      final button = find.ancestor(
        of: find.text('f.bin').last,
        matching: find.byType(InkWell),
      );
      // Compact: far narrower than the 950px-wide status bar.
      expect(tester.getSize(button).width, lessThan(400));
      // Text on the left, chevron on the right.
      expect(
        find.descendant(of: button, matching: find.byIcon(Icons.arrow_drop_up)),
        findsOneWidget,
      );
      final nameCenter = tester.getCenter(find.text('f.bin').last);
      final iconCenter = tester.getCenter(find.byIcon(Icons.arrow_drop_up));
      expect(nameCenter.dx, lessThan(iconCenter.dx));
      // Opening the panel flips the chevron down.
      await tester.tap(find.text('f.bin').last);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: button,
          matching: find.byIcon(Icons.arrow_drop_down),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: button, matching: find.byIcon(Icons.arrow_drop_up)),
        findsNothing,
      );
      expect(find.byType(DownloadDetailsPanel), findsOneWidget);
    },
  );

  testWidgets('the bulk bar uses xs text', (tester) async {
    await pumpApp(tester);
    // Select the row so the bulk bar appears.
    await tester.tap(find.text('f.bin'));
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    final count = tester.widget<Text>(find.text('1 selected'));
    expect(count.style?.fontSize, 12);
    for (final label in ['Pause', 'Cancel', 'Delete']) {
      final buttonText = tester.widget<Text>(find.text(label));
      expect(buttonText.style?.fontSize, 12);
    }
  });

  testWidgets('the table rows have a small checkbox and no bottom border', (
    tester,
  ) async {
    await pumpApp(tester);
    // The row checkbox is the last Checkbox in the tree (the toolbar
    // select-all comes first); it is scaled down to 0.8x.
    final rowCheckbox = find.byType(Checkbox).last;
    final transforms = tester.widgetList<Transform>(
      find.ancestor(of: rowCheckbox, matching: find.byType(Transform)),
    );
    expect(
      transforms.any(
        // The x-scale is storage[0]; getMaxScaleOnAxis would return
        // the z-scale (1.0) for a 2D scale matrix.
        (t) => (t.transform.storage[0] - 0.8).abs() < 0.001,
      ),
      isTrue,
    );
    // The row container is the only 40px one in the tree (the bulk
    // bar is hidden when nothing is selected); it has no border.
    final containers = tester.widgetList<Container>(find.byType(Container));
    final rowContainers = containers
        .where((c) => c.constraints?.maxHeight == 40)
        .toList();
    expect(rowContainers.length, 1);
    final decoration = rowContainers.single.decoration as BoxDecoration?;
    expect(decoration?.border, isNull);
  });

  // Opens the details panel: tap the row to select it, then tap the
  // file name button in the status bar.
  Future<void> openDetailsPanel(
    WidgetTester tester, [
    String fileName = 'f.bin',
  ]) async {
    await tester.tap(find.text(fileName).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(fileName).last);
    await tester.pumpAndSettle();
  }

  testWidgets('the status bar file name opens the details panel', (
    tester,
  ) async {
    await pumpApp(tester);
    // Nothing selected: no name in the status bar, no panel.
    expect(find.byType(DownloadDetailsPanel), findsNothing);
    await openDetailsPanel(tester);
    expect(find.byType(DownloadDetailsPanel), findsOneWidget);
    expect(find.text('GENERAL'), findsOneWidget);
    expect(find.text('PROGRESS'), findsOneWidget);
    expect(find.text('CONNECTIONS'), findsOneWidget);
    // GENERAL tab: the downloaded / total and the percent.
    expect(find.text('Downloaded'), findsOneWidget);
    expect(find.text('500 B / 1000 B'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
  });

  testWidgets('the details panel file name uses xs text', (tester) async {
    await pumpApp(tester);
    await openDetailsPanel(tester);
    final nameStyle = tester
        .widget<Text>(
          find.descendant(
            of: find.byType(DownloadDetailsPanel),
            matching: find.text('f.bin'),
          ),
        )
        .style;
    expect(nameStyle?.fontSize, 12);
  });

  testWidgets('the details panel GENERAL tab shows the tags', (tester) async {
    const tagged = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 250,
      tags: ['iso', 'music'],
    );
    await pumpApp(tester, downloads: const [tagged]);
    await openDetailsPanel(tester);
    final panel = find.byType(DownloadDetailsPanel);
    expect(
      find.descendant(of: panel, matching: find.text('Tags')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('iso, music')),
      findsOneWidget,
    );
  });

  testWidgets('the details panel GENERAL tab shows a dash with no tags', (
    tester,
  ) async {
    await pumpApp(tester);
    await openDetailsPanel(tester);
    final panel = find.byType(DownloadDetailsPanel);
    expect(
      find.descendant(of: panel, matching: find.text('Tags')),
      findsOneWidget,
    );
    // The dash is the empty-tags value next to the Tags label.
    final tagsRow = find.ancestor(
      of: find.descendant(of: panel, matching: find.text('Tags')),
      matching: find.byType(Row),
    );
    expect(
      find.descendant(of: tagsRow, matching: find.text('\u2014')),
      findsOneWidget,
    );
  });

  testWidgets('the details panel GENERAL tab shows the download fields', (
    tester,
  ) async {
    final detailed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/f.bin',
      fileName: 'f.bin',
      state: DownloadState.downloading,
      downloadedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 250,
      createdAt: DateTime(2026, 11, 11, 17, 10),
      filePath: '/tmp/downloads/f.bin',
      priority: 2,
    );
    await pumpApp(tester, downloads: [detailed]);
    await openDetailsPanel(tester);
    final panel = find.byType(DownloadDetailsPanel);
    expect(
      find.descendant(of: panel, matching: find.text('/tmp/downloads')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('Priority')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('high')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('Added at')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('11 thg 11 2026, 17:10')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: panel,
        matching: find.text('http://127.0.0.1:9/f.bin'),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'the details panel GENERAL tab shows a large thumbnail on the left',
    (tester) async {
      final detailed = Download(
        id: 'dl-1',
        url: 'http://127.0.0.1:9/f.bin',
        fileName: 'f.bin',
        state: DownloadState.downloading,
        downloadedBytes: 500,
        totalBytes: 1000,
        bytesPerSecond: 250,
        createdAt: DateTime(2026, 11, 11, 17, 10),
        filePath: '/tmp/downloads/f.bin',
        priority: 2,
      );
      await pumpApp(tester, downloads: [detailed]);
      await openDetailsPanel(tester);
      final panel = find.byType(DownloadDetailsPanel);
      final thumb = find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) => w is Icon && w.icon == Icons.arrow_downward && w.size == 56,
        ),
      );
      expect(thumb, findsOneWidget);
      expect(
        tester.getSize(find.byKey(const Key('details-thumb'))),
        const Size(120, 120),
      );
      final thumbRect = tester.getRect(thumb);
      final name = find.descendant(of: panel, matching: find.text('f.bin'));
      expect(name, findsOneWidget);
      final nameRect = tester.getRect(name);
      expect(thumbRect.right, lessThanOrEqualTo(nameRect.left));
      expect(thumbRect.top, lessThanOrEqualTo(nameRect.top + 1));
    },
  );

  testWidgets('the details panel GENERAL tab shows the image itself', (
    tester,
  ) async {
    // Real file I/O awaited directly in a testWidgets body deadlocks
    // on the fake-async zone, so the fixture file is created inside
    // runAsync. The tearDown deletes it synchronously for the same
    // reason.
    late final Directory tempDir;
    late final File imageFile;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('pdm-thumb-test-');
      // A 1x1 transparent PNG.
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      imageFile = File(p.join(tempDir.path, 'pic.png'));
      await imageFile.writeAsBytes(base64Decode(pngBase64));
    });
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    final detailed = Download(
      id: 'dl-1',
      url: 'http://127.0.0.1:9/pic.png',
      fileName: 'pic.png',
      state: DownloadState.completed,
      downloadedBytes: 100,
      totalBytes: 100,
      bytesPerSecond: 0,
      createdAt: DateTime(2026, 11, 11, 17, 10),
      filePath: imageFile.path,
      priority: 0,
    );
    await pumpApp(tester, downloads: [detailed]);
    await openDetailsPanel(tester, 'pic.png');
    final panel = find.byType(DownloadDetailsPanel);
    expect(
      find.descendant(of: panel, matching: find.byType(Image)),
      findsOneWidget,
    );
    expect(
      tester.getSize(find.byKey(const Key('details-thumb'))),
      const Size(120, 120),
    );
  });

  testWidgets(
    'the details panel GENERAL tab falls back to the icon when no thumbnail is available',
    (tester) async {
      final detailed = Download(
        id: 'dl-1',
        url: 'http://127.0.0.1:9/clip.mp4',
        fileName: 'clip.mp4',
        state: DownloadState.completed,
        downloadedBytes: 100,
        totalBytes: 100,
        bytesPerSecond: 0,
        createdAt: DateTime(2026, 11, 11, 17, 10),
        filePath: '/tmp/downloads/clip.mp4',
        priority: 0,
      );
      await pumpApp(tester, downloads: [detailed]);
      await openDetailsPanel(tester, 'clip.mp4');
      final panel = find.byType(DownloadDetailsPanel);
      expect(
        find.descendant(
          of: panel,
          matching: find.byWidgetPredicate(
            (w) => w is Icon && w.icon == Icons.folder && w.size == 56,
          ),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('the details panel PROGRESS tab shows the segment bitmap', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.getSegments(any())).thenAnswer(
      (_) async => const Right([
        DownloadSegment(segmentId: 0, start: 0, end: 499, downloaded: 500),
        DownloadSegment(segmentId: 1, start: 500, end: 999, downloaded: 0),
      ]),
    );
    await pumpApp(tester, actions: actions);
    await openDetailsPanel(tester);
    await tester.tap(find.text('PROGRESS'));
    await tester.pumpAndSettle();
    verify(() => actions.getSegments('dl-1')).called(1);
    final panel = find.byType(DownloadDetailsPanel);
    final context = tester.element(panel);
    final primary = Theme.of(context).colorScheme.primary;
    final dark = Theme.of(context).colorScheme.surfaceContainerHighest;
    // The first half of the file is downloaded (blue), the rest is
    // not (dark): both colors must appear in the bitmap.
    expect(
      find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) => w is Container && w.color == primary,
        ),
      ),
      findsWidgets,
    );
    expect(
      find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) => w is Container && w.color == dark,
        ),
      ),
      findsWidgets,
    );
  });

  testWidgets('the details panel CONNECTIONS tab shows a connections table', (
    tester,
  ) async {
    final actions = MockDownloadRepository();
    when(() => actions.getSegments(any())).thenAnswer(
      (_) async => const Right([
        DownloadSegment(segmentId: 0, start: 0, end: 499, downloaded: 500),
        DownloadSegment(segmentId: 1, start: 500, end: 999, downloaded: 0),
      ]),
    );
    await pumpApp(tester, actions: actions);
    await openDetailsPanel(tester);
    await tester.tap(find.text('CONNECTIONS'));
    await tester.pumpAndSettle();
    final panel = find.byType(DownloadDetailsPanel);
    // Header columns.
    for (final header in ['#', 'Host', 'Port', 'Downloaded', 'Progress']) {
      expect(
        find.descendant(of: panel, matching: find.text(header)),
        findsOneWidget,
      );
    }
    // One row per segment: the first is fully downloaded, the second
    // has not started. Both connect to the download's host and port.
    expect(
      find.descendant(of: panel, matching: find.text('1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('2')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('127.0.0.1')),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: panel, matching: find.text('9')),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: panel, matching: find.text('500 B')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('0 B')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('100%')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('0%')),
      findsOneWidget,
    );
  });

  testWidgets(
    'the details panel CONNECTIONS tab shows no connections when empty',
    (tester) async {
      final actions = MockDownloadRepository();
      when(() => actions.getSegments(any()))
          .thenAnswer((_) async => const Right(<DownloadSegment>[]));
      await pumpApp(tester, actions: actions);
      await openDetailsPanel(tester);
      await tester.tap(find.text('CONNECTIONS'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(DownloadDetailsPanel),
          matching: find.text('No connections yet.'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'adding a download that already exists shows the conflict dialog',
    (tester) async {
      final fixture = conflictFixture();
      final actions = MockDownloadRepository();
      final queued = <Either<Failure, Download>>[
        Left(FileExistsFailure(p.join(fixture.dir.path, 'f.bin'))),
        Right(_download),
      ];
      final policies = <FileConflictPolicy?>[];
      when(
        () => actions.addDownload(
          any(),
          directory: any(named: 'directory'),
          fileName: any(named: 'fileName'),
          paused: any(named: 'paused'),
        ),
      ).thenAnswer((invocation) async {
        policies.add(
          invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
        );
        return queued.removeAt(0);
      });
      when(
        () => actions.addDownload(
          any(),
          directory: any(named: 'directory'),
          fileName: any(named: 'fileName'),
          conflictPolicy: any(named: 'conflictPolicy'),
          paused: any(named: 'paused'),
        ),
      ).thenAnswer((invocation) async {
        policies.add(
          invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
        );
        return queued.removeAt(0);
      });
      stubProbe(actions);
      await pumpApp(
        tester,
        actions: actions,
        settingsPath: fixture.settingsPath,
      );
      await addDownloadViaDialog(tester, 'http://127.0.0.1:9/f.bin');
      final dialog = find.byType(PdmDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('File already exists')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('f.bin')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Save as "f (1).bin"')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Remember my choice')),
        findsOneWidget,
      );
    },
  );

  testWidgets('choosing Rename retries with rename and remembers it', (
    tester,
  ) async {
    final fixture = conflictFixture();
    final actions = MockDownloadRepository();
    final queued = <Either<Failure, Download>>[
      Left(FileExistsFailure(p.join(fixture.dir.path, 'f.bin'))),
      Right(_download),
    ];
    final policies = <FileConflictPolicy?>[];
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    stubProbe(actions);
    await pumpApp(tester, actions: actions, settingsPath: fixture.settingsPath);
    await addDownloadViaDialog(tester, 'http://127.0.0.1:9/f.bin');
    final dialog = find.byType(PdmDialog);
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('Remember my choice')),
    );
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('Download')),
    );
    await tester.pumpAndSettle();
    expect(policies, [null, FileConflictPolicy.rename]);
    expect(
      JsonSettingsRepository(filePath: fixture.settingsPath)
          .loadSettings()
          .fileConflictPolicy,
      FileConflictPolicy.rename,
    );
    expect(find.text('File already exists'), findsNothing);
  });

  testWidgets('choosing Overwrite retries with overwrite', (tester) async {
    final fixture = conflictFixture();
    final actions = MockDownloadRepository();
    final queued = <Either<Failure, Download>>[
      Left(FileExistsFailure(p.join(fixture.dir.path, 'f.bin'))),
      Right(_download),
    ];
    final policies = <FileConflictPolicy?>[];
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    stubProbe(actions);
    await pumpApp(tester, actions: actions, settingsPath: fixture.settingsPath);
    await addDownloadViaDialog(tester, 'http://127.0.0.1:9/f.bin');
    final dialog = find.byType(PdmDialog);
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('Overwrite')),
    );
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('Download')),
    );
    await tester.pumpAndSettle();
    expect(policies, [null, FileConflictPolicy.overwrite]);
    expect(
      JsonSettingsRepository(filePath: fixture.settingsPath)
          .loadSettings()
          .fileConflictPolicy,
      isNull,
    );
  });

  testWidgets('a remembered choice skips the dialog', (tester) async {
    final fixture = conflictFixture();
    File(fixture.settingsPath)
        .writeAsStringSync('{"fileConflictPolicy": "overwrite"}');
    final actions = MockDownloadRepository();
    final policies = <FileConflictPolicy?>[];
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return Right(_download);
    });
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return Right(_download);
    });
    stubProbe(actions);
    await pumpApp(tester, actions: actions, settingsPath: fixture.settingsPath);
    await addDownloadViaDialog(tester, 'http://127.0.0.1:9/f.bin');
    expect(policies, [FileConflictPolicy.overwrite]);
    expect(find.text('File already exists'), findsNothing);
  });

  testWidgets('cancelling the dialog adds nothing', (tester) async {
    final fixture = conflictFixture();
    final actions = MockDownloadRepository();
    final queued = <Either<Failure, Download>>[
      Left(FileExistsFailure(p.join(fixture.dir.path, 'f.bin'))),
      Right(_download),
    ];
    final policies = <FileConflictPolicy?>[];
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    when(
      () => actions.addDownload(
        any(),
        directory: any(named: 'directory'),
        fileName: any(named: 'fileName'),
        conflictPolicy: any(named: 'conflictPolicy'),
        paused: any(named: 'paused'),
      ),
    ).thenAnswer((invocation) async {
      policies.add(
        invocation.namedArguments[#conflictPolicy] as FileConflictPolicy?,
      );
      return queued.removeAt(0);
    });
    stubProbe(actions);
    await pumpApp(tester, actions: actions, settingsPath: fixture.settingsPath);
    await addDownloadViaDialog(tester, 'http://127.0.0.1:9/f.bin');
    await tester.tap(
      find.descendant(
        of: find.byType(PdmDialog),
        matching: find.text('Cancel'),
      ),
    );
    await tester.pumpAndSettle();
    expect(policies, [null]);
  });

  testWidgets('the details panel closes with the X button', (tester) async {
    await pumpApp(tester);
    await openDetailsPanel(tester);
    expect(find.byType(DownloadDetailsPanel), findsOneWidget);
    // The panel's X is the close button inside the panel; the window
    // title bar has its own close button.
    await tester.tap(
      find.descendant(
        of: find.byType(DownloadDetailsPanel),
        matching: find.byTooltip('Close'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DownloadDetailsPanel), findsNothing);
  });
}
