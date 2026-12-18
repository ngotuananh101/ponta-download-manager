import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../events.dart';
import 'package:b_encode_decode/b_encode_decode.dart';
import 'package:crypto/crypto.dart' show sha1;

import '../network_policy.dart';
import '../peer/protocol/peer.dart';
import '../peer/protocol/peer_events.dart';
import '../standalone/compact_address_bridge.dart';
import '../standalone/dht/standalone_dht.dart';
import '../standalone/dtorrent_common.dart';
import '../standalone/dtorrent_tracker/tracker/tracker_base.dart';
import '../utils.dart';
import 'metadata_downloader_events.dart';
import 'metadata_messenger.dart';

/// One metadata exchange. Discovery is tracker-only when trackers are supplied;
/// otherwise the embedding application supplies a read-only DHT session.
class MetadataDownloader
    with MetaDataMessenger, EventsEmittable<MetadataDownloaderEvent>
    implements AnnounceOptionsProvider {
  MetadataDownloader(this._hash, {
    required NetworkPolicy networkPolicy,
    required List<Uri> trackers,
    StandaloneDHT? dht,
  }) : _policy = networkPolicy,
       _trackers = List.unmodifiable(trackers),
       _dht = trackers.isEmpty ? dht : null,
       _hashBytes = Uint8List.fromList(hexString2Buffer(_hash) ?? []) {
    if (_hashBytes.length != 20) throw ArgumentError('Invalid v1 info hash');
  }

  static const maxMetadataBytes = 8 * 1024 * 1024;
  static const _blockSize = 16 * 1024;
  static const _maxPeers = 32;
  static const _maxHeaderBytes = 1024;
  final String _hash;
  final Uint8List _hashBytes;
  final String _peerId = generatePeerId();
  final NetworkPolicy _policy;
  final List<Uri> _trackers;
  final StandaloneDHT? _dht;
  final _trackerClients = <Tracker>[];
  final _peerEndpoints = <CompactAddress>{};
  final _peerWork = <Future<void>>{};
  final _dials = <ConnectionTask<Socket>>{};
  final _peers = Set<Peer>.identity();
  final _closingPeers = <Future<void>>{};
  EventsListener<StandaloneDHTEvent>? _dhtListener;
  Future<void>? _discovery;
  Future<void>? _stopping;
  bool _running = false;
  bool _finished = false;

  Peer? _metadataPeer;
  Uint8List? _metadata;
  int _piece = 0;
  final _available = Map<Peer, int>.identity();
  Timer? _pieceDeadline;

  Future<void> startDownload() {
    if (_discovery != null || _stopping != null) {
      throw StateError('Metadata session already used');
    }
    _running = true;
    return _discovery = _discover();
  }

  Future<void> _discover() async {
    if (_trackers.isNotEmpty) {
      final announced = await Future.wait(_trackers.map(_announce));
      if (_running && !announced.contains(true)) _fail();
      return;
    }
    final dht = _dht;
    if (dht == null) {
      _fail();
      return;
    }
    dht.setReadOnly(true);
    _dhtListener = dht.createListener()
      ..on<StandaloneDHTNewPeerEvent>((event) {
        if (event.infoHash == String.fromCharCodes(_hashBytes)) {
          _addPeer(compactAddressFromExternal(event.address), PeerSource.dht);
        }
      });
    final port = await dht.bootstrap();
    if (!_running) return;
    if (port == null) {
      _fail();
    } else {
      dht.requestPeers(String.fromCharCodes(_hashBytes));
    }
  }

  Future<bool> _announce(Uri uri) async {
    try {
      final Tracker client;
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        client = HttpTracker(uri, _hashBytes, provider: this)
          ..networkPolicy = _policy;
      } else if (uri.scheme == 'udp') {
        client = UDPTracker(uri, _hashBytes, provider: this)
          ..networkPolicy = _policy;
      } else {
        return false;
      }
      _trackerClients.add(client);
      final options = await getOptions(uri, _hash);
      if (!_running) return false;
      final response = await client.announce('started', options);
      if (!_running || response == null) return false;
      for (final endpoint in response.peers) {
        _addPeer(endpoint, PeerSource.tracker);
        if (_peerEndpoints.length >= _maxPeers) break;
      }
      return true;
    } on Object {
      return false;
    }
  }

  void _addPeer(CompactAddress endpoint, PeerSource source) {
    if (!_running || _finished || _peerEndpoints.length >= _maxPeers ||
        !_policy.allows(endpoint.address, endpoint.port) ||
        !_peerEndpoints.add(endpoint)) return;
    final work = _connect(endpoint, source);
    _peerWork.add(work);
    unawaited(work.then<void>((_) { _peerWork.remove(work); }));
  }

  Future<void> _connect(CompactAddress endpoint, PeerSource source) async {
    Socket? socket;
    ConnectionTask<Socket>? dial;
    try {
      if (!_running || !_policy.allows(endpoint.address, endpoint.port)) return;
      dial = await Socket.startConnect(endpoint.address, endpoint.port);
      _dials.add(dial);
      if (!_running) dial.cancel();
      socket = await dial.socket.timeout(const Duration(seconds: 8),
          onTimeout: () {
        dial!.cancel();
        throw const SocketException('Metadata peer connection timed out');
      });
      if (!_running || _finished) return;
      final peer = Peer.newTCPMetadataPeer(endpoint, _hashBytes, socket, source);
      if (!_peers.add(peer)) return;
      socket = null;
      peer.registerExtend('ut_metadata');
      peer.createListener()
        ..on<PeerConnected>((_) => peer.sendHandShake(_peerId))
        ..on<PeerDisposeEvent>((_) => _forgetPeer(peer))
        ..on<ExtendedEvent>((event) => _extended(peer, event));
      await peer.connect();
    } on Object {
      // This endpoint failed; other discovered peers may still respond.
    } finally {
      if (dial != null) _dials.remove(dial);
      socket?.destroy();
    }
  }

  void _extended(Peer peer, ExtendedEvent event) {
    if (!_running || _finished || !_peers.contains(peer)) return;
    final data = event.data;
    if (event.eventName == 'handshake' && data is Map) {
      final size = data['metadata_size'];
      if (size is! int || size < 1 || size > maxMetadataBytes ||
          (peer.getExtendedEventId('ut_metadata') ?? 0) <= 0) {
        _closePeer(peer);
        return;
      }
      if (identical(peer, _metadataPeer)) return;
      _available[peer] = size;
      _nextPeer();
    } else if (event.eventName == 'ut_metadata' &&
        identical(peer, _metadataPeer) && data is Uint8List) {
      _receivePiece(peer, data);
    }
  }

  void _nextPeer() {
    if (!_running || _finished || _metadataPeer != null || _available.isEmpty) return;
    final entry = _available.entries.first;
    _available.remove(entry.key);
    _metadataPeer = entry.key;
    _metadata = Uint8List(entry.value);
    _piece = 0;
    _requestPiece(entry.key);
  }

  void _requestPiece(Peer peer) {
    _pieceDeadline?.cancel();
    _pieceDeadline = Timer(const Duration(seconds: 10), () => _closePeer(peer));
    peer.sendExtendMessage('ut_metadata', createRequestMessage(_piece));
  }

  void _receivePiece(Peer peer, Uint8List data) {
    final buffer = _metadata!;
    final offset = _piece * _blockSize;
    final length = (buffer.length - offset).clamp(0, _blockSize);
    final headerLength = data.length - length;
    if (headerLength < 1 || headerLength > _maxHeaderBytes) return;
    try {
      final header = decode(data, start: 0, end: headerLength);
      if (header is! Map || header['msg_type'] != 1 ||
          header['piece'] != _piece || header['total_size'] != buffer.length) return;
    } on Object {
      return;
    }
    buffer.setRange(offset, offset + length, data, headerLength);
    if (offset + length < buffer.length) {
      _piece++;
      _requestPiece(peer);
      return;
    }
    if (sha1.convert(buffer).toString() != _hash) {
      _closePeer(peer);
      return;
    }
    _finished = true;
    _pieceDeadline?.cancel();
    events.emit(MetaDataDownloadComplete(buffer));
  }

  void _closePeer(Peer peer) {
    _forgetPeer(peer);
    final closing = peer.dispose().then<void>((_) {});
    _closingPeers.add(closing);
    unawaited(closing.whenComplete(() => _closingPeers.remove(closing)));
  }

  void _forgetPeer(Peer peer) {
    _peers.remove(peer);
    _available.remove(peer);
    if (!identical(_metadataPeer, peer)) return;
    _pieceDeadline?.cancel();
    _metadataPeer = null;
    _metadata = null;
    _nextPeer();
  }

  void _fail() {
    if (!_running || _finished) return;
    _finished = true;
    _pieceDeadline?.cancel();
    events.emit(MetaDataDownloadFailed('Metadata unavailable'));
  }

  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    _running = false;
    _pieceDeadline?.cancel();
    for (final dial in _dials) { dial.cancel(); }
    final dht = _dht;
    final dhtListener = _dhtListener;
    await Future.wait<void>([
      if (dhtListener != null) dhtListener.dispose(),
      if (dht != null) dht.stop(),
      for (final tracker in _trackerClients) tracker.dispose(),
      for (final peer in _peers) peer.dispose().then<void>((_) {}),
      ..._peerWork,
      ..._closingPeers,
    ]);
    try {
      await _discovery;
    } on Object {
      // Discovery caller owns the error.
    }
    _peers.clear();
    _available.clear();
    _metadataPeer = null;
    _metadata = null;
    await events.dispose();
  }

  @override
  Future<Map<String, dynamic>> getOptions(Uri uri, String infoHash) async => {
    'downloaded': 0,
    'uploaded': 0,
    'left': maxMetadataBytes,
    'numwant': _maxPeers,
    'compact': 1,
    'peerId': _peerId,
    'port': 0,
  };
}
