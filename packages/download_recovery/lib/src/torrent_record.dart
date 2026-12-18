import 'dart:typed_data';

/// Durable proof needed to settle an interrupted publication.
class TorrentPublication {
  const TorrentPublication({
    required this.preparedIdentity,
    required this.destination,
    this.stagingPath,
    this.stagingIdentity,
  });

  final String preparedIdentity;
  final String destination;
  final String? stagingPath;
  final String? stagingIdentity;
}

/// Torrent-specific state. Lifecycle status lives in the parent download row.
class TorrentRecord {
  TorrentRecord({
    required this.downloadId,
    required this.infoHash,
    required Uint8List metainfo,
    required Set<int> selectedIndices,
    required this.workspacePath,
    required this.workspaceIdentity,
    required this.outputIsDirectory,
    this.publication,
  }) : metainfo = Uint8List.fromList(metainfo).asUnmodifiableView(),
       selectedIndices = Set.unmodifiable(selectedIndices);

  final String downloadId;
  final String infoHash;
  final Uint8List metainfo;
  final Set<int> selectedIndices;
  final String workspacePath;
  final String workspaceIdentity;
  final bool outputIsDirectory;
  final TorrentPublication? publication;
}

class DuplicateLiveTorrent implements Exception {
  const DuplicateLiveTorrent();

  @override
  String toString() => 'A live torrent already uses this hash';
}
