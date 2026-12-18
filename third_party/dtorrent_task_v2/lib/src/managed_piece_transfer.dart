import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'events.dart';
import 'network_policy.dart';
import 'peer/protocol/peer.dart';
import 'peer/protocol/peer_events.dart';
import 'standalone/compact_address_bridge.dart';
import 'standalone/dht/standalone_dht.dart';
import 'standalone/dtorrent_common.dart';
import 'standalone/dtorrent_tracker/tracker/tracker_base.dart' hide PeerEvent;
import 'utils.dart';

/// Outbound v1 piece transport for a caller-owned selection and workspace.
/// The caller verifies and persists each full piece before accepting it.
class ManagedPieceTransfer {
  ManagedPieceTransfer({
    required this.infoHash,
    required this.pieceCount,
    required this.trackers,
    required this.policy,
    this.dht,
  });

  static const _maxPeers = 32;
  static const _discoveryTimeout = Duration(seconds: 15);
  final Uint8List infoHash;
  final int pieceCount;
  final List<Uri> trackers;
  final NetworkPolicy policy;
  final StandaloneDHT? dht;
  final _peerId = generatePeerId();
  final _trackers = <Tracker>[];
  final _discovered = <CompactAddress>{};
  final _queue = Queue<CompactAddress>();
  final _signal = _Signal();
  EventsListener<StandaloneDHTEvent>? _dhtEvents;
  Future<void>? _discovery;
  Future<void>? _running;
  Future<void>? _stopping;
  ConnectionTask<Socket>? _dial;
  _PiecePeer? _peer;
  bool _stopped = false;
  bool _discoveryEnded = false;
  Timer? _discoveryTimer;

  Future<void> run(
    SplayTreeSet<int> missing, {
    required int Function(int index) pieceSize,
    required Future<bool> Function(int index, Uint8List bytes) accept,
    required int Function() left,
  }) {
    if (_running != null || _stopped) throw StateError('Piece session already used');
    return _running = _run(missing, pieceSize, accept, left);
  }

  Future<void> _run(
    SplayTreeSet<int> missing,
    int Function(int) pieceSize,
    Future<bool> Function(int, Uint8List) accept,
    int Function() left,
  ) async {
    if (missing.isEmpty) return;
    _discoveryTimer = Timer(_discoveryTimeout, _endDiscovery);
    _discovery = _discover(left);
    while (!_stopped && missing.isNotEmpty) {
      if (_queue.isEmpty) {
        if (_discoveryEnded) throw StateError('No torrent peers available');
        await _signal.next;
        continue;
      }
      final peer = await _connect(_queue.removeFirst());
      if (peer == null) continue;
      try {
        while (!_stopped && missing.isNotEmpty) {
          final piece = await peer.nextPiece(missing, pieceSize);
          if (piece == null || _stopped || !await accept(piece.index, piece.bytes)) break;
          missing.remove(piece.index);
        }
      } finally {
        await peer.stop();
        _peer = null;
      }
    }
  }

  void _endDiscovery() {
    _discoveryEnded = true;
    _signal.wake();
  }

  Future<void> _discover(int Function() left) async {
    if (trackers.isNotEmpty) {
      try {
        await Future.wait(trackers.map((uri) => _announce(uri, left())));
      } finally {
        _endDiscovery();
      }
      return;
    }
    final session = dht;
    if (session == null) {
      _endDiscovery();
      return;
    }
    try {
      final hash = String.fromCharCodes(infoHash);
      session.setReadOnly(true);
      _dhtEvents = session.createListener()
        ..on<StandaloneDHTNewPeerEvent>((event) {
          if (event.infoHash == hash) _offer(compactAddressFromExternal(event.address));
        });
      final port = await session.bootstrap();
      if (_stopped || port == null) {
        _endDiscovery();
      } else {
        session.requestPeers(hash);
      }
    } on Object {
      _endDiscovery();
    }
  }

  Future<void> _announce(Uri uri, int left) async {
    try {
      final Tracker tracker;
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        tracker = HttpTracker(uri, infoHash)..networkPolicy = policy;
      } else if (uri.scheme == 'udp') {
        tracker = UDPTracker(uri, infoHash)..networkPolicy = policy;
      } else {
        return;
      }
      _trackers.add(tracker);
      final response = await tracker.announce('started', {
        'downloaded': 0,
        'uploaded': 0,
        'left': left,
        'numwant': _maxPeers,
        'compact': 1,
        'peerId': _peerId,
        'port': 0,
      });
      if (response == null) return;
      for (final endpoint in response.peers) {
        if (_discovered.length >= _maxPeers) break;
        _offer(endpoint);
      }
    } on Object {
      // Another authorized tracker may still provide peers.
    }
  }

  void _offer(CompactAddress endpoint) {
    if (_stopped || _discoveryEnded || _discovered.length >= _maxPeers ||
        !policy.allows(endpoint.address, endpoint.port) || !_discovered.add(endpoint)) return;
    _queue.addLast(endpoint);
    _signal.wake();
  }

  Future<_PiecePeer?> _connect(CompactAddress endpoint) async {
    Socket? socket;
    try {
      if (_stopped || !policy.allows(endpoint.address, endpoint.port)) return null;
      final dial = _dial = await Socket.startConnect(endpoint.address, endpoint.port);
      if (_stopped) dial.cancel();
      socket = await dial.socket.timeout(const Duration(seconds: 8), onTimeout: () {
        dial.cancel();
        throw const SocketException('Piece peer connection timed out');
      });
      if (_stopped) return null;
      final peer = _peer = _PiecePeer(Peer.newTCPPeer(
        endpoint, infoHash, pieceCount, socket,
        trackers.isEmpty ? PeerSource.dht : PeerSource.tracker,
        enableExtend: false, enableFast: false,
      ), _peerId);
      socket = null;
      await peer.connect();
      return peer;
    } on Object {
      await _peer?.stop();
      _peer = null;
      return null;
    } finally {
      socket?.destroy();
      _dial = null;
    }
  }

  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    _stopped = true;
    _discoveryTimer?.cancel();
    _signal.wake();
    _dial?.cancel();
    await Future.wait<void>([
      if (_peer != null) _peer!.stop(),
      for (final tracker in _trackers) tracker.dispose(),
      if (_dhtEvents != null) _dhtEvents!.dispose(),
      if (dht != null) dht!.stop(),
    ]);
    await _discovery;
    try {
      await _running;
    } on Object {
      // Run caller owns the error; stop only drains work.
    }
  }
}

class _Signal {
  Completer<void>? _waiting;

  Future<void> get next => (_waiting ??= Completer<void>()).future;

  void wake() {
    final waiting = _waiting;
    _waiting = null;
    waiting?.complete();
  }
}

class _PiecePeer {
  _PiecePeer(this._peer, this._peerId) {
    _listener = _peer.createListener()..listen(_onEvent);
  }

  static const _timeout = Duration(seconds: 10);
  static const _blockSize = 16 * 1024;
  static const _window = 16;
  final Peer _peer;
  final String _peerId;
  final _signal = _Signal();
  late final EventsListener<PeerEvent> _listener;
  Future<void>? _stopping;
  bool _stopped = false;
  bool _handshake = false;
  _IncomingPiece? _incoming;

  Future<void> connect() async => await _peer.connect();

  void _onEvent(PeerEvent event) {
    if (_stopped) return;
    if (event is PeerConnected) {
      _peer.sendHandShake(_peerId);
    } else if (event is PeerHandshakeEvent) {
      _handshake = true;
      _peer.sendInterested(true);
    } else if (event is PeerPieceEvent) {
      _incoming?.receive(event);
    } else if (event is RequestTimeoutEvent || event is PeerDisposeEvent) {
      unawaited(stop());
    }
    _signal.wake();
  }

  Future<_IncomingPiece?> nextPiece(
    Iterable<int> missing,
    int Function(int) pieceSize,
  ) async {
    var timer = Timer(_timeout, () => unawaited(stop()));
    try {
      while (!_stopped) {
        if (_handshake && !_peer.chokeMe) {
          for (final index in missing) {
            if (_peer.remoteHave(index) == true) {
              _incoming = _IncomingPiece(index, pieceSize(index));
              break;
            }
          }
          if (_incoming != null) break;
        }
        await _signal.next;
      }
      final piece = _incoming;
      if (piece == null) return null;
      var lastReceived = 0;
      while (!_stopped && !piece.complete) {
        if (piece.received != lastReceived) {
          lastReceived = piece.received;
          timer.cancel();
          timer = Timer(_timeout, () => unawaited(stop()));
        }
        if (!_peer.chokeMe) {
          while (piece.pending.length < _window && piece.sent < piece.bytes.length) {
            final begin = piece.sent;
            final length = min(_blockSize, piece.bytes.length - begin);
            if (!_peer.sendRequest(piece.index, begin, length)) break;
            piece.pending[begin] = length;
            piece.sent += length;
          }
        }
        await _signal.next;
      }
      return _stopped ? null : piece;
    } finally {
      timer.cancel();
      _incoming = null;
    }
  }

  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    _stopped = true;
    _signal.wake();
    await _listener.dispose();
    await _peer.dispose();
  }
}

class _IncomingPiece {
  _IncomingPiece(this.index, int size) : bytes = Uint8List(size);

  final int index;
  final Uint8List bytes;
  final pending = <int, int>{};
  int sent = 0;
  int received = 0;
  bool get complete => received == bytes.length;

  void receive(PeerPieceEvent event) {
    if (event.index != index || pending[event.begin] != event.block.length) return;
    pending.remove(event.begin);
    bytes.setAll(event.begin, event.block);
    received += event.block.length;
  }
}
