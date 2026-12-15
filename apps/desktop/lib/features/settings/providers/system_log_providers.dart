import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'settings_dependencies.dart';

import 'package:pdm/core/services/system_log_service.dart';

/// Does not depend on appSettingsProvider: logging starts before engine setup.
final systemLogServiceProvider = Provider<SystemLogService>((ref) {
  final store = ref.read(settingsRepositoryProvider);
  final service = SystemLogService(
    directory: p.join(ref.read(settingsDirectoryProvider), 'logs'),
  );
  ref.onDispose(() => unawaited(service.dispose()));
  try {
    service.setEnabled(store.loadSettings().systemLoggingEnabled);
  } catch (error) {
    // Diagnostics must not prevent startup when the disk is unavailable.
    service.lastError = 'Could not enable system logging: $error';
  }
  return service;
});
