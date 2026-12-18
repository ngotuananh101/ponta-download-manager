import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';

import 'dtorrent_transfer.dart';
import 'torrent_backend.dart';
import 'torrent_input.dart';
import 'torrent_network_policy.dart';

enum TorrentLookupFailureReason { cancelled, timedOut, unavailable, privateMetadataRequiresFile }

final class TorrentLookupFailure implements Exception {
  const TorrentLookupFailure(this.reason);
  final TorrentLookupFailureReason reason;

  @override
  String toString() => 'Torrent metadata lookup: ${reason.name}';
}

final class DTorrentBackend implements TorrentBackend {
  DTorrentBackend({
    TorrentNetworkPolicy? policy,
    StandaloneDHT Function()? dhtFactory,
    Duration lookupTimeout = const Duration(seconds: 60),
  }) : _policy = policy ?? TorrentNetworkPolicy.publicOnly(),
       _dhtFactory = dhtFactory,
       _lookupTimeout = lookupTimeout;

  final TorrentNetworkPolicy _policy;
  final StandaloneDHT Function()? _dhtFactory;
  final Duration _lookupTimeout;

  @override
  Future<TorrentMetadata> resolveMagnet(MagnetInput input, {
    required Future<void> cancelled,
  }) async {
    final lookup = _MetadataLookup();
    // Drop the session reference when the lookup finishes even if the caller
    // never completes its cancellation future.
    void Function()? cancelLookup = () => lookup.fail(TorrentLookupFailureReason.cancelled);
    unawaited(cancelled.then<void>((_) => cancelLookup?.call(),
        onError: (Object _, StackTrace _) => cancelLookup?.call()));
    final timer = Timer(_lookupTimeout, () => lookup.fail(TorrentLookupFailureReason.timedOut));
    MetadataDownloader? downloader;
    try {
      // Let an already-completed cancellation future win before any dial.
      await Future<void>.microtask(() {});
      if (!lookup.completed) {
        final session = downloader = MetadataDownloader(input.infoHash,
          trackers: input.trackers,
          networkPolicy: _policy,
          dht: input.trackers.isEmpty ? _createDht() : null,
        );
        session.createListener()
          ..on<MetaDataDownloadComplete>((event) => lookup.complete(event.data))
          ..on<MetaDataDownloadFailed>((_) => lookup.fail(TorrentLookupFailureReason.unavailable));
        unawaited(session.startDownload().then<void>((_) {},
            onError: (Object _, StackTrace _) => lookup.fail(TorrentLookupFailureReason.unavailable)));
      }
      final outcome = await lookup.result;
      if (outcome is TorrentLookupFailureReason) throw TorrentLookupFailure(outcome);
      return parseMagnetMetadata(input, outcome as Uint8List);
    } on TorrentLookupFailure {
      rethrow;
    } on Object {
      throw const TorrentLookupFailure(TorrentLookupFailureReason.unavailable);
    } finally {
      cancelLookup = null;
      timer.cancel();
      try {
        await downloader?.stop();
      } on Object {
        throw const TorrentLookupFailure(TorrentLookupFailureReason.unavailable);
      }
    }
  }

  StandaloneDHT _createDht() => _dhtFactory?.call() ?? BittorrentDHTAdapter(
      driver: InRepoStandaloneDHTDriver(networkPolicy: _policy),
      bootstrapMaxAttempts: 1,
      operationMaxAttempts: 1,
    );

  @override
  TorrentTransfer prepareTransfer(TorrentMetadata metadata, {
    required Directory workspace,
    required String workspaceIdentity,
    required Set<int> selected,
  }) => DTorrentTransfer(metadata, workspace, workspaceIdentity, selected, (infoHash, pieceCount) {
    return ManagedPieceTransfer(
      infoHash: infoHash,
      pieceCount: pieceCount,
      trackers: metadata.trackers,
      policy: _policy,
      dht: metadata.trackers.isEmpty && !metadata.isPrivate ? _createDht() : null,
    );
  });
}

final class _MetadataLookup {
  final _result = Completer<Object>();
  bool get completed => _result.isCompleted;
  Future<Object> get result => _result.future;

  void complete(List<int> info) {
    if (completed) return;
    if (info.isEmpty || info.length > maxMetainfoBytes) {
      fail(TorrentLookupFailureReason.unavailable);
    } else {
      _result.complete(Uint8List.fromList(info));
    }
  }

  void fail(TorrentLookupFailureReason reason) {
    if (!completed) _result.complete(reason);
  }
}

TorrentMetadata parseMagnetMetadata(MagnetInput input, Uint8List info) {
  if (info.isEmpty || info.length > maxMetainfoBytes) {
    throw const FormatException('Invalid torrent input');
  }
  final prefix = StringBuffer('d');
  if (input.trackers.isNotEmpty) {
    String trackerString(Uri tracker) {
      final value = tracker.toString();
      return '${utf8.encode(value).length}:$value';
    }
    prefix.write('8:announce${trackerString(input.trackers.first)}13:announce-listl');
    for (final tracker in input.trackers) {
      prefix.write('l${trackerString(tracker)}e');
    }
    prefix.write('e');
  }
  prefix.write('4:info');
  final header = utf8.encode(prefix.toString());
  final envelope = Uint8List(header.length + info.length + 1)
    ..setAll(0, header)
    ..setAll(header.length, info)
    ..[header.length + info.length] = 0x65;
  final metadata = parseMetainfo(envelope, expectedInfoHash: input.infoHash);
  if (metadata.isPrivate && input.trackers.isEmpty) {
    throw const TorrentLookupFailure(TorrentLookupFailureReason.privateMetadataRequiresFile);
  }
  return metadata;
}
