import 'dart:typed_data';

import 'models/download_info.dart';

/// Foreground torrent preparation and explicit job creation.
abstract interface class TorrentEngine {
  Future<TorrentDraft> prepareMagnet(String magnet, {required Future<void> cancelled});
  Future<TorrentDraft> prepareTorrentFile(Uint8List bytes);
  Future<void> discardTorrentDraft(String draftId);
  Future<DownloadInfo> createTorrent({
    required String draftId,
    required Set<int> selected,
    required String directory,
  });
  Future<void> retryTorrentPublication(String id, {
    required String directory,
    required String name,
  });
}

/// Display data only; neither tracker URLs nor the magnet leave preparation.
final class TorrentDraft {
  TorrentDraft({required this.id, required this.name, required this.isMultiFile,
    required Iterable<TorrentDraftFile> files}) : files = List.unmodifiable(files);

  final String id;
  final String name;
  final bool isMultiFile;
  final List<TorrentDraftFile> files;
}

final class TorrentDraftFile {
  const TorrentDraftFile({required this.index, required this.path, required this.length});

  final int index;
  final String path;
  final int length;
}
