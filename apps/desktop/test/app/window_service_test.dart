import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nativeapi/nativeapi.dart';
import 'package:pdm/app/providers/engine_runtime_providers.dart';
import 'package:pdm/app/window_service.dart';
import 'package:pdm/core/services/window_api.dart';
import 'package:pdm/features/settings/domain/app_settings.dart';
import 'package:pdm/features/settings/presentation/providers/settings_controller.dart';

class _Window extends Mock implements Window {}

class _WindowService extends WindowService {
  @override
  Future<void> build() async { trayAvailable = true; }
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(windowAction: WindowAction.tray);
}

void main() {
  test('hiding to tray does not stop the shared engine runtime', () async {
    final window = _Window();
    final previous = debugSetCurrentWindowResolver(() => window);
    addTearDown(() => debugSetCurrentWindowResolver(previous));
    var stops = 0;
    final container = ProviderContainer.test(overrides: [
      windowServiceProvider.overrideWith(_WindowService.new),
      appSettingsProvider.overrideWith(_Settings.new),
      stopEngineRuntimeProvider.overrideWithValue(() async { stops++; }),
    ]);
    await container.read(windowServiceProvider.future);
    await container.read(windowServiceProvider.notifier).minimizeWindow();
    verify(() => window.hide()).called(1);
    expect(stops, 0);
  });
}
