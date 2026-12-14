import 'package:freezed_annotation/freezed_annotation.dart';

import 'file_conflict_policy.dart';
import 'stream_kind.dart';

part 'create_download_request.freezed.dart';
part 'create_download_request.g.dart';

@freezed
abstract class CreateDownloadRequest with _$CreateDownloadRequest {
  const factory CreateDownloadRequest({
    required String url,
    required String destination,
    int? maxConnections,
    int? priority,
    FileConflictPolicy? conflictPolicy,
    @Default(false) bool paused,
    String? cookie,
    String? referrer,
    String? ytDlpFormat,
    StreamKind? streamKind,
  }) = _CreateDownloadRequest;

  factory CreateDownloadRequest.fromJson(Map<String, dynamic> json) =>
      _$CreateDownloadRequestFromJson(json);
}
