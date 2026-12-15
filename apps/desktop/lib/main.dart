import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:logging/logging.dart';
import 'package:pdm/app/app.dart';
import 'package:pdm/app/providers/feature_bindings.dart';
import 'package:pdm/app/startup_error_app.dart';
import 'package:pdm/core/services/browser_extension_installer.dart';
import 'package:pdm/core/services/browser_integration_service.dart';
import 'package:pdm/core/services/linux_desktop_service.dart';
import 'package:pdm/features/settings/providers/system_log_providers.dart';
import 'package:pdm/core/services/window_api.dart';
import 'package:pdm/app/window_service.dart';
import 'package:pdm/app/window_preferences.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';
import 'package:pdm/app/providers/engine_runtime_providers.dart';
import 'package:window_manager/window_manager.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final container = ProviderContainer(overrides: featureBindings());
  container.read(systemLogServiceProvider);
  try {
    if (Platform.isWindows) await initializeRunnerWindow();
    await _startApp(args, container);
  } catch (e, stack) {
    Logger('Startup').severe('Startup failed', e, stack);
    await container.read(systemLogServiceProvider).flush();
    // Startup failed before the first frame (engine, IPC server, or
    // window setup): show the error instead of dying silently.
    runApp(StartupErrorApp(message: e.toString()));
    whenCurrentWindow((window) {
      window.show();
      window.focus();
    });
  }
}

Future<void> _startApp(List<String> args, ProviderContainer container) async {
  await LinuxDesktopService.ensureDesktopIntegration();

  // Persistent AppImage assets must not point into a transient mount.
  // Optional browser setup cannot prevent the engine/UI from starting.
  try {
    final paths = await BrowserIntegrationService.prepareBundlePaths();
    await BrowserIntegrationService.ensureNativeHosts(
      hostBinaryPath: paths.hostPath,
    );
    await BrowserExtensionInstaller.install(
      extensionDirectory: paths.extensionPath,
    );
  } catch (error) {
    // The integration dialog retries and reports the concrete failure.
    Logger('BrowserIntegration').warning('Browser setup failed: $error');
  }

  // The engine runs in this process: open it, start the IPC server
  // for the browser extension, and start the tray + window listener
  // before the first frame. The container is created here so the
  // services start exactly once, outside the widget tree.
  // The container (and opt-in diagnostics) already exists before startup.
  container.read(downloadDatasourceProvider);
  await container.read(engineIpcHostProvider.future);
  await container.read(windowServiceProvider.future);

  // The app draws its own header bar (AppHeader), so the window
  // carries no native title bar. On Linux the runner already created
  // it undecorated; on other platforms that is done here (asking
  // nativeapi for a hidden title bar on Linux switches on its
  // custom-shadow mode, which 0.5.10 gets the geometry of wrong).
  // The Dart side must also honour --minimized: the runner alone
  // cannot stop this show() from presenting the window on auto-start.
  final isMinimized = shouldStartHidden(
    container.read(appSettingsProvider),
    args,
    container.read(windowServiceProvider.notifier).trayAvailable,
  );
  whenCurrentWindow((window) {
    if (!Platform.isLinux) {
      window.titleBarStyle = TitleBarStyle.hidden;
      window.isWindowControlButtonsVisible = false;
    }
    window.title = 'Ponta Download Manager';
    window.setSize(const Size(950, 650).toNative(), false);
    window.minimumSize = const Size(950, 650).toNative();
    window.backgroundColor = Colors.transparent.toNative();
    window.center();
    applyStartupVisibility(
      hidden: isMinimized,
      hide: window.hide,
      show: window.show,
      focus: window.focus,
    );
  });

  runApp(
    UncontrolledProviderScope(container: container, child: const PdmApp()),
  );
}
