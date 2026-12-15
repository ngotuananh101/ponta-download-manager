import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/entities/download.dart';
import '../../providers/download_providers.dart';

/// The live list comes only from engine snapshots and events.
final downloadsProvider = StreamProvider<List<Download>>(
  (ref) => ref.watch(downloadRepositoryProvider).watchDownloads(),
);

final downloadDirectoryProvider = Provider<String>(
  (ref) =>
      throw StateError('The download directory must be bound at the app root'),
);

final openSettingsProvider = Provider<Future<void> Function(BuildContext)>(
  (ref) =>
      throw StateError('Settings navigation must be bound at the app root'),
);

final settingsHasUpdatesProvider = Provider<bool>((ref) => false);

final downloadDeleteChoiceProvider = Provider<bool?>((ref) => null);
