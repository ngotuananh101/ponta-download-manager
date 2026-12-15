import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/json_settings_repository.dart';
import '../domain/settings_repository.dart';

final settingsFilePathProvider = Provider<String?>((ref) => null);

final _jsonSettingsRepositoryProvider = Provider<JsonSettingsRepository>(
  (ref) =>
      JsonSettingsRepository(filePath: ref.watch(settingsFilePathProvider)),
);

final settingsRepositoryProvider = Provider<SettingsRepository>(
  (ref) => ref.watch(_jsonSettingsRepositoryProvider),
);

final settingsDirectoryProvider = Provider<String>(
  (ref) => ref.watch(_jsonSettingsRepositoryProvider).directory,
);
