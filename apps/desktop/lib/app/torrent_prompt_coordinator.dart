import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:download_api/download_api.dart';
import 'package:download_ipc/download_ipc.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/providers/download_prompt_provider.dart';

final torrentPromptCoordinatorProvider = Provider<TorrentPromptCoordinator>((ref) {
  final coordinator = TorrentPromptCoordinator(ref.watch(downloadPromptSlotProvider));
  ref.onDispose(coordinator.close);
  return coordinator;
});

/// Accepts offers only while the desktop has a presenter. Receipts are held
/// in memory for this desktop session and contain no raw magnet URI.
class TorrentPromptCoordinator {
  TorrentPromptCoordinator(this._slot, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static const _lifetime = Duration(minutes: 2);
  static const _clockSkew = Duration(seconds: 5);
  static const _maxReceipts = 64;
  static const _notReady = DownloadError('torrent-not-ready', 'The torrent prompt is not ready.');
  static const _busy = DownloadError('torrent-busy', 'Close the current download prompt and try again.');
  static const _invalid = DownloadError(IpcErrorCode.invalidParams, 'Invalid torrent offer.');

  final DownloadPromptSlot _slot;
  final DateTime Function() _now;
  final _receipts = <String, ({int expires, Digest digest})>{};
  ({Future<void> Function(String) present, void Function() restore})? _presenter;
  bool _closed = false;

  void Function() register(Future<void> Function(String) present, {required void Function() restore}) {
    final entry = (present: present, restore: restore);
    if (!_closed) _presenter = entry;
    return () {
      if (identical(_presenter, entry)) _presenter = null;
    };
  }

  Future<void> offer(String id, String magnet) async {
    if (_closed) throw const DownloadError('torrent-unavailable', 'The torrent prompt is unavailable.');
    final issued = torrentOfferIssuedAt(id);
    final now = _now().millisecondsSinceEpoch;
    if (issued == null || now - issued >= _lifetime.inMilliseconds ||
        issued - now > _clockSkew.inMilliseconds || !isTorrentOfferMagnet(magnet)) {
      throw _invalid;
    }
    _receipts.removeWhere((_, receipt) => receipt.expires <= now);
    final digest = sha256.convert(utf8.encode(magnet));
    final receipt = _receipts[id];
    if (receipt != null) {
      if (receipt.digest != digest) throw _invalid;
      return;
    }
    final presenter = _presenter;
    if (presenter == null) throw _notReady;
    if (_receipts.length >= _maxReceipts) throw _busy;
    final release = _slot.tryReserve();
    if (release == null) throw _busy;
    late final Future<void> closed;
    try {
      presenter.restore();
      closed = presenter.present(magnet);
    } catch (_) {
      release();
      throw _notReady;
    }
    _receipts[id] = (expires: issued + _lifetime.inMilliseconds, digest: digest);
    unawaited(closed.then<void>((_) => release(), onError: (Object _) => release()));
  }

  void close() {
    _closed = true;
    _presenter = null;
    _receipts.clear();
  }
}
