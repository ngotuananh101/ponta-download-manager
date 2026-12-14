// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'create_download_request.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

_CreateDownloadRequest _$CreateDownloadRequestFromJson(
  Map<String, dynamic> json,
) => _CreateDownloadRequest(
  url: json['url'] as String,
  destination: json['destination'] as String,
  maxConnections: (json['maxConnections'] as num?)?.toInt(),
  priority: (json['priority'] as num?)?.toInt(),
  conflictPolicy: $enumDecodeNullable(
    _$FileConflictPolicyEnumMap,
    json['conflictPolicy'],
  ),
  paused: json['paused'] as bool? ?? false,
  cookie: json['cookie'] as String?,
  referrer: json['referrer'] as String?,
  ytDlpFormat: json['ytDlpFormat'] as String?,
  streamKind: $enumDecodeNullable(_$StreamKindEnumMap, json['streamKind']),
);

Map<String, dynamic> _$CreateDownloadRequestToJson(
  _CreateDownloadRequest instance,
) => <String, dynamic>{
  'url': instance.url,
  'destination': instance.destination,
  'maxConnections': instance.maxConnections,
  'priority': instance.priority,
  'conflictPolicy': _$FileConflictPolicyEnumMap[instance.conflictPolicy],
  'paused': instance.paused,
  'cookie': instance.cookie,
  'referrer': instance.referrer,
  'ytDlpFormat': instance.ytDlpFormat,
  'streamKind': _$StreamKindEnumMap[instance.streamKind],
};

const _$FileConflictPolicyEnumMap = {
  FileConflictPolicy.overwrite: 'overwrite',
  FileConflictPolicy.rename: 'rename',
};

const _$StreamKindEnumMap = {StreamKind.hls: 'hls', StreamKind.dash: 'dash'};
