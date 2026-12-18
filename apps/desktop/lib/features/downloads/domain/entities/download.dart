import 'package:equatable/equatable.dart';

enum DownloadState {
  queued,
  downloading,
  paused,
  completed,
  missing,
  failed,
  cancelled,
}

/// A download as the UI sees it. Engine-side types live in `download_api`;
/// this is the presentation-facing model for the downloads feature.
class Download extends Equatable {
  const Download({
    required this.id,
    required this.url,
    required this.fileName,
    required this.state,
    this.downloadedBytes = 0,
    required this.totalBytes,
    this.bytesPerSecond = 0,
    this.createdAt,
    this.filePath,
    this.errorCode,
    this.errorMessage,
    this.isTorrent = false,
    this.outputIsDirectory = false,
    this.priority = 0,
    this.tags = const [],
  });

  final String id;
  final String url;
  final String fileName;
  final DownloadState state;
  final int downloadedBytes;
  final int totalBytes;
  final int bytesPerSecond;

  /// When the download was added (the FDM "Added" column). Null for
  /// downloads created before this field existed.
  final DateTime? createdAt;

  /// Final on-disk destination. Null when unknown (e.g. a download
  /// created before this field existed). Checked at load: a completed
  /// download whose file is gone shows as Missing.
  final String? filePath;

  /// Why the download failed, from the engine's failed event (e.g.
  /// ffmpeg/yt-dlp are missing for a stream). Null unless the
  /// download is failed. Shown as a tooltip on the Status cell.
  final String? errorMessage;
  final String? errorCode;
  final bool isTorrent;
  final bool outputIsDirectory;

  /// Queue priority. Higher runs first; 0 is the default (normal).
  /// Shown as high / normal / low on the details panel's GENERAL tab.
  final int priority;

  /// Labels on the download, for grouping. Shown comma-separated on
  /// the details panel's GENERAL tab.
  final List<String> tags;

  double get progress => totalBytes <= 0 ? 0 : downloadedBytes / totalBytes;

  Download copyWith({
    String? id,
    String? url,
    String? fileName,
    DownloadState? state,
    int? downloadedBytes,
    int? totalBytes,
    int? bytesPerSecond,
    DateTime? createdAt,
    String? filePath,
    String? errorCode,
    String? errorMessage,
    int? priority,
    List<String>? tags,
    bool clearErrorMessage = false,
  }) {
    return Download(
      id: id ?? this.id,
      url: url ?? this.url,
      fileName: fileName ?? this.fileName,
      state: state ?? this.state,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      createdAt: createdAt ?? this.createdAt,
      filePath: filePath ?? this.filePath,
      errorCode: clearErrorMessage ? null : errorCode ?? this.errorCode,
      errorMessage: clearErrorMessage ? null : errorMessage ?? this.errorMessage,
      isTorrent: isTorrent,
      outputIsDirectory: outputIsDirectory,
      priority: priority ?? this.priority,
      tags: tags ?? this.tags,
    );
  }

  @override
  List<Object?> get props => [
    id,
    url,
    fileName,
    state,
    downloadedBytes,
    totalBytes,
    bytesPerSecond,
    createdAt,
    filePath,
    errorCode,
    errorMessage,
    isTorrent,
    outputIsDirectory,
    priority,
    tags,
  ];
}
