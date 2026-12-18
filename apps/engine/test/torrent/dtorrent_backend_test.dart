import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dtorrent_task_v2/src/standalone/dht/standalone_dht.dart';
import 'package:pdm_engine/src/torrent/dtorrent_backend.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:test/test.dart';

const _hash = 'fe0a9b2ed9007f6dbe0a6a04386f75c4cc56758c';
const _magnet = 'magnet:?xt=urn:btih:$_hash';
final _info = Uint8List.fromList(utf8.encode(
    'd4:name5:a.txt6:lengthi1e12:piece lengthi16384e6:pieces20:${'x' * 20}e'));

void main() {
  test('retains exact info bytes and only the explicit tracker list', () {
    final input = parseMagnet('$_magnet&tr=https%3A%2F%2Ftracker.example'
        '%2Fannounce%3Fpasskey%3Dopaque&xs=https%3A%2F%2Fother.example');
    final metadata = parseMagnetMetadata(input, _info);
    expect(metadata.infoHash, _hash);
    expect(metadata.infoBytes, _info);
    expect(metadata.trackers, [Uri.parse('https://tracker.example/announce?passkey=opaque')]);
    expect(parseMetainfo(metadata.bytes).trackers, metadata.trackers);
  });

  test('rejects an info dictionary that does not match the magnet hash', () {
    final wrong = parseMagnet('magnet:?xt=urn:btih:${'0' * 40}');
    expect(() => parseMagnetMetadata(wrong, _info), throwsFormatException);
  });

  test('trackerless lookup cannot accept private metadata', () {
    final source = Uint8List.fromList(utf8.encode(
        'd4:info${utf8.decode(_info).substring(0, _info.length - 1)}7:privatei1eee'));
    final private = parseMetainfo(source);
    final input = parseMagnet('magnet:?xt=urn:btih:${private.infoHash}');
    expect(() => parseMagnetMetadata(input, private.infoBytes),
        throwsA(isA<TorrentLookupFailure>().having((e) => e.reason, 'reason',
            TorrentLookupFailureReason.privateMetadataRequiresFile)));
  });

  test('pre-cancelled lookup never starts discovery', () async {
    final backend = DTorrentBackend(dhtFactory: () => throw StateError('Unexpected DHT'));
    await expectLater(backend.resolveMagnet(parseMagnet(_magnet),
        cancelled: Future<void>.value()), _lookupFailure(TorrentLookupFailureReason.cancelled));
  });

  test('cancellation during bootstrap waits for shutdown', () async {
    final driver = _BlockingDhtDriver();
    final backend = DTorrentBackend(dhtFactory: () => BittorrentDHTAdapter(
        driver: driver, bootstrapMaxAttempts: 1));
    final cancel = Completer<void>();
    var returned = false;
    final result = backend.resolveMagnet(parseMagnet(_magnet), cancelled: cancel.future)
        .whenComplete(() => returned = true);
    final checked = expectLater(result, _lookupFailure(TorrentLookupFailureReason.cancelled));
    try {
      await driver.started.future.timeout(const Duration(seconds: 2));
      cancel.complete();
      await driver.stopping.future.timeout(const Duration(seconds: 2));
      expect(returned, isFalse);
      expect(driver.readOnly, isTrue);
    } finally {
      driver.drained.complete();
    }
    await checked;
  });

  test('lookup deadline drains pending discovery before returning', () async {
    final driver = _BlockingDhtDriver()..drained.complete();
    final backend = DTorrentBackend(
      lookupTimeout: const Duration(milliseconds: 20),
      dhtFactory: () => BittorrentDHTAdapter(driver: driver, bootstrapMaxAttempts: 1),
    );
    await expectLater(backend.resolveMagnet(parseMagnet(_magnet),
        cancelled: Completer<void>().future), _lookupFailure(TorrentLookupFailureReason.timedOut));
    expect(driver.stopping.isCompleted, isTrue);
  });

  test('denied explicit tracker does not fall back to DHT', () async {
    final backend = DTorrentBackend(dhtFactory: () => throw StateError('Unexpected DHT'));
    final input = parseMagnet('$_magnet&tr=http%3A%2F%2F127.0.0.1%2Fannounce');
    await expectLater(backend.resolveMagnet(input, cancelled: Completer<void>().future),
        _lookupFailure(TorrentLookupFailureReason.unavailable));
  });
}

Matcher _lookupFailure(TorrentLookupFailureReason reason) =>
    throwsA(isA<TorrentLookupFailure>().having((e) => e.reason, 'reason', reason));

// No test socket or service: control when a DHT driver finishes shutdown.
final class _BlockingDhtDriver implements StandaloneDHTDriver {
  final started = Completer<void>();
  final stopping = Completer<void>();
  final drained = Completer<void>();
  final _binding = Completer<int?>();

  @override
  Stream<StandaloneDHTDriverEvent> get events => const Stream.empty();
  @override
  bool readOnly = false;
  @override
  StandaloneDHTAddressFamilyMode addressFamilyMode = StandaloneDHTAddressFamilyMode.ipv4Only;

  @override
  Future<int?> bootstrap({int port = 0}) {
    started.complete();
    return _binding.future;
  }

  @override
  Future<void> stop() async {
    stopping.complete();
    await drained.future;
    _binding.complete(null);
  }

  @override
  void requestPeers(String infoHash) => throw StateError('Unexpected get_peers');
  @override
  void announce(String infoHash, int port) => throw StateError('Unexpected announce');
  @override
  Future<void> addBootstrapNode(Uri url) async => throw StateError('Unexpected bootstrap node');
  @override
  void clearBootstrapNodes() => throw StateError('Unexpected bootstrap reset');
}
