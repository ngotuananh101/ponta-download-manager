import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/repositories/download_preferences.dart';
import '../../domain/use_cases/add_download_batch.dart';
import '../../domain/use_cases/create_download.dart';
import '../../domain/use_cases/remember_download_directory.dart';
import '../../providers/download_providers.dart';

final downloadPreferencesProvider = Provider<DownloadPreferences>(
  (ref) =>
      throw StateError('Download preferences must be bound at the app root'),
);

final createDownloadProvider = Provider<CreateDownload>(
  (ref) => CreateDownload(
    ref.watch(downloadRepositoryProvider),
    ref.watch(downloadPreferencesProvider),
  ),
);

final addDownloadBatchProvider = Provider<AddDownloadBatch>(
  (ref) => AddDownloadBatch(
    ref.watch(downloadRepositoryProvider),
    ref.watch(downloadPreferencesProvider),
  ),
);

final rememberDownloadDirectoryProvider = Provider<RememberDownloadDirectory>(
  (ref) => RememberDownloadDirectory(ref.watch(downloadPreferencesProvider)),
);

final exportSettingsTextProvider = Provider<String Function()>(
  (ref) => throw StateError('Settings export must be bound at the app root'),
);

final importSettingsTextProvider = Provider<Future<bool> Function(String)>(
  (ref) => throw StateError('Settings import must be bound at the app root'),
);
