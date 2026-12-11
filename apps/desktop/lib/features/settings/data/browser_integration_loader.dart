import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pdm/core/services/browser_extension_installer.dart';
import 'package:pdm/core/services/browser_integration_service.dart';

import '../domain/browser_integration_snapshot.dart';

/// Runs the same real registration/setup used at startup. Overrides select
/// temporary paths/platforms in tests without replacing the service behavior.
Future<BrowserIntegrationSnapshot> loadBrowserIntegrationSnapshot({
  String? programDirectory,
  String? homeDir,
  String? configHome,
  String? localAppData,
  String? appData,
  bool? isWindows,
  bool? isReleaseBuild,
  bool Function(String profilePath)? isBrowserRunning,
  Map<String, String>? environment,
}) async {
  final windows = isWindows ?? Platform.isWindows;
  final env = environment ?? Platform.environment;
  String? nonEmpty(String? value) =>
      value == null || value.isEmpty ? null : value;
  final home =
      nonEmpty(homeDir) ?? nonEmpty(env[windows ? 'USERPROFILE' : 'HOME']);
  final config =
      nonEmpty(configHome) ??
      nonEmpty(env['XDG_CONFIG_HOME']) ??
      (home == null ? null : p.join(home, '.config'));
  final local =
      nonEmpty(localAppData) ??
      nonEmpty(env['LOCALAPPDATA']) ??
      (home == null ? null : p.windows.join(home, 'AppData', 'Local'));
  final roaming =
      nonEmpty(appData) ??
      nonEmpty(env['APPDATA']) ??
      (home == null ? null : p.windows.join(home, 'AppData', 'Roaming'));
  final base = programDirectory ?? p.dirname(Platform.resolvedExecutable);
  final paths = await BrowserIntegrationService.prepareBundlePaths(
    programDirectory: base,
    isWindows: windows,
    isReleaseBuild: isReleaseBuild,
    environment: environment,
  );
  final extensionDirectory = paths.extensionPath;
  final hostPath = paths.hostPath;
  final host = await BrowserIntegrationService.ensureNativeHosts(
    hostBinaryPath: hostPath,
    homeDir: home,
    configHome: config,
    localAppData: local,
    appData: roaming,
    environment: env,
    isWindows: windows,
    isReleaseBuild: isReleaseBuild,
  );
  final install = await BrowserExtensionInstaller.install(
    extensionDirectory: extensionDirectory,
    configHome: config,
    localAppData: local,
    isWindows: windows,
    environment: env,
    isReleaseBuild: isReleaseBuild,
    isBrowserRunning: isBrowserRunning,
  );
  final statuses = [
    ...install.alreadyInstalled,
    ...install.installed,
    ...install.skipped,
  ];
  statuses.sort(
    (a, b) => '${a.browserLabel}/${a.profilePath}'.compareTo(
      '${b.browserLabel}/${b.profilePath}',
    ),
  );
  return BrowserIntegrationSnapshot(
    statuses: statuses,
    hostPath: hostPath,
    hostRegistration: host,
    setupReason: install.reason,
    manualSteps: manualInstallSteps(extensionDirectory, isWindows: windows),
  );
}

/// The instructions for the browsers no unattended install exists for.
///
/// Windows needs a browser-controlled Load unpacked step. Firefox needs a
/// signed release for permanent installation; none is published yet.
String? manualInstallSteps(String extensionDirectory, {bool? isWindows}) {
  final chromium = (isWindows ?? Platform.isWindows)
      ? 'Open chrome://extensions (or edge://extensions), turn on Developer '
            'mode, then choose "Load unpacked" and pick $extensionDirectory.\n'
      : '';
  return '${chromium}Firefox: permanent installation requires a signed PDM add-on '
      '(not yet published). Temporary loading in about:debugging is for development.';
}
