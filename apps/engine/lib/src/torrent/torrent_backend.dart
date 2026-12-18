import 'dart:io';

import 'torrent_input.dart';

abstract interface class TorrentBackend {
  /// Returns only after the metadata session has stopped, including on error.
  Future<TorrentMetadata> resolveMagnet(MagnetInput input, {
    required Future<void> cancelled,
  });

  /// Constructs an inert transfer; subscribe before calling [TorrentTransfer.start].
  TorrentTransfer prepareTransfer(TorrentMetadata metadata, {
    required Directory workspace,
    required String workspaceIdentity,
    required Set<int> selected,
  });
}

abstract interface class TorrentTransfer {
  Future<void> start();
  Stream<TorrentProgress> get progress;
  Future<void> get selectedComplete;

  /// Idempotent; waits for pending starts, network and file operations to drain.
  Future<void> stop({required bool checkpoint});
}

final class TorrentProgress {
  const TorrentProgress({required this.verifiedSelectedBytes, required this.bytesPerSecond});

  final int verifiedSelectedBytes;
  final double bytesPerSecond;
}
