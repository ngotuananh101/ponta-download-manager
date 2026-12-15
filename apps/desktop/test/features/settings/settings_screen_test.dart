import 'package:pdm/app/providers/feature_bindings.dart';

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart';
import 'package:pdm/core/services/browser_extension_installer.dart';
import 'package:pdm/features/settings/providers/system_log_providers.dart';
import 'package:pdm/core/services/system_log_service.dart';
import 'package:pdm/core/services/system_log_state.dart';
import 'package:pdm/features/settings/data/json_settings_repository.dart';
import 'package:pdm/features/downloads/presentation/screens/downloads_screen.dart';
import 'package:pdm/features/downloads/presentation/providers/download_state.dart';
import 'package:pdm/core/providers/file_dialog_providers.dart';
import 'package:pdm/features/downloads/providers/download_providers.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/domain/browser_integration_snapshot.dart';
import 'package:pdm/features/settings/presentation/browser_integration_section.dart';
import 'package:pdm/features/settings/presentation/providers/browser_integration_status.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';
import 'package:pdm/features/settings/presentation/settings_screen.dart';
import 'package:pdm/shared/theme/app_theme.dart';

void main() {
  late Directory temp;
  late String settingsPath;
  JsonSettingsRepository store() =>
      JsonSettingsRepository(filePath: settingsPath);
  late BrowserIntegrationSnapshot snapshot;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('pdm-settings-ui-');
    settingsPath = '${temp.path}/settings.json';
    snapshot = const BrowserIntegrationSnapshot(
      statuses: [
        BrowserExtensionStatus(
          browserId: 'chrome',
          browserLabel: 'Google Chrome',
          profilePath: '/profile/Default',
          status: ExtensionStatus.installed,
        ),
      ],
    );
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Future<void> open(
    WidgetTester tester, {
    bool downloads = false,
    Future<String?> Function()? picker,
    List<Override> overrides = const [],
  }) async {
    if (downloads) {
      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...featureBindings(),
          settingsFilePathProvider.overrideWithValue(settingsPath),
          downloadDirectoryResolverProvider.overrideWithValue(
            () => '${temp.path}/os',
          ),
          directoryPickerProvider.overrideWithValue(picker ?? () async => null),
          dropTargetEnabledProvider.overrideWithValue(false),
          downloadsProvider.overrideWith((ref) => Stream.value([])),
          browserIntegrationStatusProvider.overrideWith(
            (ref) async => snapshot,
          ),
          ...overrides,
        ],
        child: MaterialApp(
          theme: AppTheme.dark,
          home: downloads
              ? const DownloadsScreen()
              : Scaffold(
                  body: Builder(
                    builder: (context) => TextButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const SettingsScreen(),
                        ),
                      ),
                      child: const Text('Open settings'),
                    ),
                  ),
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (downloads) {
      await tester.tap(find.byTooltip('Menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
    } else {
      await tester.tap(find.text('Open settings'));
    }
    await tester.pumpAndSettle();
  }

  Future<void> chooseSection(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  testWidgets('menu opens settings and saving edited limits persists them', (
    tester,
  ) async {
    await open(tester, downloads: true);
    expect(find.byType(SettingsScreen), findsOneWidget);
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '5');
    await tester.enterText(
      find.byKey(const Key('connections-per-download')),
      '16',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store().loadSettings().maxConcurrentDownloads, 5);
    expect(store().loadSettings().maxConnectionsPerDownload, 16);
    expect(find.byType(SettingsScreen), findsNothing);
  });

  testWidgets(
    'prefill, cancelled picker, and Cancel leave settings unchanged',
    (tester) async {
      store().saveSettings(
        AppSettings(
          downloadDirectory: temp.path,
          maxConcurrentDownloads: 7,
          windowAction: WindowAction.quit,
        ),
      );
      await open(tester);
      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const Key('concurrent-downloads')),
            )
            .controller!
            .text,
        '7',
      );
      await tester.tap(find.text('Browse'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('download-folder')))
            .controller!
            .text,
        temp.path,
      );
      await tester.enterText(
        find.byKey(const Key('concurrent-downloads')),
        '10',
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(store().loadSettings().maxConcurrentDownloads, 7);
    },
  );

  testWidgets('invalid limits cannot persist and errors stay visible', (
    tester,
  ) async {
    await open(tester);
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '0');
    await tester.enterText(
      find.byKey(const Key('connections-per-download')),
      '1.5',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Enter an integer from 1 to 32'), findsNWidgets(2));
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(File('${temp.path}/settings.json').existsSync(), isFalse);
  });

  testWidgets('invalid download field blocks Save from another section', (
    tester,
  ) async {
    await open(tester);
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '0');
    await chooseSection(tester, 'System');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    // Back on Downloads, with the error visible and nothing written.
    expect(find.text('Enter an integer from 1 to 32'), findsOneWidget);
    expect(File('${temp.path}/settings.json').existsSync(), isFalse);
  });

  testWidgets('failed save retains draft and reports the write error', (
    tester,
  ) async {
    final blocked = '${temp.path}/blocked';
    Directory(blocked).createSync();
    settingsPath = blocked;
    await open(tester);
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '9');
    await tester.tap(find.text('Save'));
    await tester.runAsync(() async {});
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not save settings'), findsOneWidget);
    await chooseSection(tester, 'System');
    // The error belongs to the whole screen, not the Downloads section.
    expect(find.textContaining('Could not save settings'), findsOneWidget);
    await chooseSection(tester, 'Downloads');
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('concurrent-downloads')))
          .controller!
          .text,
      '9',
    );
  });

  testWidgets('the sidebar switches sections without losing the draft', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(950, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await open(tester);
    expect(find.text('Default download folder'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '9');

    await chooseSection(tester, 'System');
    expect(find.text('Default download folder'), findsNothing);
    expect(find.text('Launch at system startup'), findsOneWidget);
    expect(find.text('Initial window state'), findsOneWidget);

    await chooseSection(tester, 'Downloads');
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('concurrent-downloads')))
          .controller!
          .text,
      '9',
    );
  });

  testWidgets('the delete action is a Downloads preference and persists', (
    tester,
  ) async {
    await open(tester);
    await tester.ensureVisible(find.text('When deleting a download'));
    await tester.pumpAndSettle();
    expect(find.text('When deleting a download'), findsOneWidget);
    await tester.ensureVisible(find.text('Always ask'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Always ask'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete the file on disk too').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store().loadSettings().deleteAction, DeleteAction.deleteFile);
  });

  testWidgets(
    'System logging stays a draft until Save and persists the toggle',
    (tester) async {
      await open(tester);
      await chooseSection(tester, 'System');
      final toggle = find.byKey(const Key('system-logging'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(store().loadSettings().systemLoggingEnabled, isFalse);
      expect(
        find.byKey(const Key('system-logging-session-state')),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open settings'));
      await tester.pumpAndSettle();
      await chooseSection(tester, 'System');
      await tester.ensureVisible(toggle);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(store().loadSettings().systemLoggingEnabled, isTrue);
    },
  );

  testWidgets(
    'a runtime logging failure shows the session-only state and retries on Save',
    (tester) async {
      store().saveSettings(const AppSettings(systemLoggingEnabled: true));
      // The real file-failure path is covered in system_log_state_test.dart.
      // Here a scriptable service stands in for it so the widget test stays in
      // fake async: it starts inactive with the error the service publishes,
      // and Save enables it like the real setEnabled would.
      final service = _StubLogService(
        directory: '${temp.path}/logs',
        state: const SystemLogState(
          active: false,
          error: 'Could not write system log: read-only file system',
        ),
      );
      await open(
        tester,
        overrides: [systemLogServiceProvider.overrideWithValue(service)],
      );
      await chooseSection(tester, 'System');
      expect(find.byKey(const Key('system-logging-error')), findsOneWidget);
      expect(find.textContaining('Select Save to try again'), findsOneWidget);
      // The toggle reflects the stored preference, not the runtime state.
      expect(
        tester
            .widget<SwitchListTile>(find.byKey(const Key('system-logging')))
            .value,
        isTrue,
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(service.state.active, isTrue);
      expect(service.state.error, isNull);
      expect(store().loadSettings().systemLoggingEnabled, isTrue);
    },
  );

  testWidgets('saving from System persists download fields edited earlier', (
    tester,
  ) async {
    await open(tester);
    // The whole form validates together, whichever section Save is shown on.
    await tester.enterText(find.byKey(const Key('concurrent-downloads')), '6');
    await chooseSection(tester, 'System');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store().loadSettings().maxConcurrentDownloads, 6);
  });

  testWidgets(
    'saving an unrelated draft keeps new exclusions and conflict choice',
    (tester) async {
      await open(tester);
      await tester.enterText(
        find.byKey(const Key('concurrent-downloads')),
        '6',
      );
      File(settingsPath).writeAsStringSync(
        '{"excludedSites":["browser.test"],"fileConflictPolicy":"rename"}',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final saved = store().loadSettings();
      expect(saved.maxConcurrentDownloads, 6);
      expect(saved.excludedSites, ['browser.test']);
      expect(saved.fileConflictPolicy?.name, 'rename');
    },
  );

  testWidgets(
    'excluded sites accept URLs, reject invalid sites and cancel edits',
    (tester) async {
      await open(tester);
      await chooseSection(tester, 'Browser integration');
      final input = find.byKey(const Key('excluded-site'));
      expect(input, findsOneWidget);
      await tester.enterText(input, 'not a site');
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Enter a valid hostname'), findsOneWidget);
      for (final site in [
        'https://Files.Example.org/docs',
        'files.example.org',
      ]) {
        await tester.enterText(input, site);
        await tester.tap(find.text('Add'));
        await tester.pumpAndSettle();
      }
      expect(find.text('files.example.org'), findsOneWidget);
      await chooseSection(tester, 'Downloads');
      await chooseSection(tester, 'Browser integration');
      expect(find.text('files.example.org'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(File(settingsPath).existsSync(), isFalse);
    },
  );

  testWidgets(
    'browser changes appear live without replacing pending add and remove',
    (tester) async {
      store().saveSettings(
        const AppSettings(excludedSites: ['old.test', 'keep.test']),
      );
      await open(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsScreen)),
        listen: false,
      );
      await chooseSection(tester, 'Browser integration');
      expect(find.text('old.test'), findsOneWidget);
      await tester.tap(find.byTooltip('Remove old.test'));
      await tester.enterText(
        find.byKey(const Key('excluded-site')),
        'desktop.test',
      );
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(store().loadSettings().excludedSites, ['old.test', 'keep.test']);
      container.read(appSettingsProvider.notifier).syncExclusions({
        'keep.test': false,
        'browser.test': true,
      });
      await tester.pumpAndSettle();
      expect(find.text('browser.test'), findsOneWidget);
      expect(find.text('desktop.test'), findsOneWidget);
      expect(find.text('keep.test'), findsNothing);
      expect(find.text('old.test'), findsNothing);
      await chooseSection(tester, 'Downloads');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      const expected = ['browser.test', 'desktop.test'];
      expect(store().loadSettings().excludedSites, expected);
      expect(container.read(appSettingsProvider).excludedSites, expected);
    },
  );

  testWidgets('Browser integration is a settings section with a retry', (
    tester,
  ) async {
    await open(tester);
    await chooseSection(tester, 'Browser integration');
    expect(find.byType(BrowserIntegrationSection), findsOneWidget);
    expect(find.text('Check again'), findsOneWidget);
    expect(find.text('Google Chrome'), findsOneWidget);
    expect(find.textContaining('listed as enabled'), findsOneWidget);
  });

  testWidgets(
    'short narrow screen collapses the sidebar and Back discards the draft',
    (tester) async {
      tester.view.physicalSize = const Size(420, 360);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await open(tester);
      expect(tester.takeException(), isNull);
      // Too narrow for labels: the sidebar is an icon rail, so move to System
      // through the title instead of tapping hidden text.
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsNothing);
      expect(File('${temp.path}/settings.json').existsSync(), isFalse);
    },
  );
}

/// Stands in for the real service's runtime state without touching the disk.
class _StubLogService extends SystemLogService {
  _StubLogService({required super.directory, required SystemLogState state})
    : _stateValue = state,
      super(maxFileBytes: 2048, maxRecordBytes: 1024);

  SystemLogState _stateValue;
  bool _active = false;

  @override
  bool get enabled => _active;

  @override
  SystemLogState get state => _stateValue;

  @override
  set lastError(String? value) => _publish(
    value == null
        ? SystemLogState(active: _active)
        : SystemLogState(active: _active, error: value),
  );

  @override
  void setEnabled(bool value) {
    if (value == enabled) return;
    _active = value;
    _publish(
      value
          ? const SystemLogState(active: true)
          : SystemLogState(active: false, error: _stateValue.error),
    );
  }

  void _publish(SystemLogState next) {
    if (next == _stateValue) return;
    _stateValue = next;
    status.refresh();
  }
}
