import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:logging/logging.dart';
import 'package:pdm_engine/src/torrent/dtorrent_backend.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:pdm_engine/src/torrent/torrent_network_policy.dart';

import 'transfer_probe.dart';

Future<void> main(List<String> arguments) async {
  final mode = arguments.first;
  final swarm = (await InternetAddress.lookup('swarm', type: InternetAddressType.IPv4)).single;
  final policy = TorrentNetworkPolicy.fixture({
    (swarm, 8080),
    (swarm, 8443),
    (swarm, 6881),
    (swarm, 6882),
    (swarm, 6883),
    (swarm, 6884),
    (swarm, 6885),
  });
  if (mode == 'resume-child') {
    await resumeCheckpointProbe(policy, Directory(arguments[1]));
    return;
  }
  final fixture = await _awaitFixture();
  if (mode == 'transfer') {
    await verifyTransfer(policy);
    return;
  }
  final records = <LogRecord>[];
  Logger.root.level = Level.ALL;
  final subscription = Logger.root.onRecord.listen(records.add);
  try {
    await _verifyTrackerLookup(fixture, policy, 'http://swarm:8080/announce?fixture=pdm');
    await _verifyTrackerLookup(fixture, policy, 'udp://swarm:6883/announce?fixture=pdm');
    await _verifyTrackerlessDhtLookup(fixture, swarm, policy);
    const tlsTracker = 'https://swarm:8443';
    await _verifyRejectedTracker(fixture, policy, '$tlsTracker/announce?fixture=pdm');
    // The throwaway client process trusts only this extra fixture certificate.
    // Production still uses the platform roots and hostname verification.
    SecurityContext.defaultContext.setTrustedCertificates('/fixture.crt');
    await _verifyTrackerLookup(fixture, policy, '$tlsTracker/redirect?fixture=pdm');
    await _verifyRejectedTracker(fixture, policy, '$tlsTracker/foreign?fixture=pdm');
    await _verifyRedirectRequests();
    await _verifyRedirectPrivacy(fixture, tlsTracker);
    await _verifyCancellation(fixture, policy);
    await _verifyMetadataPeer(fixture, policy, '/oversize', 'closed:0', 'closed:0');
    await _verifyMetadataPeer(fixture, policy, '/at-limit', 'requested:1', 'closed:1');
    await _verifyMetadataPeer(fixture, policy, '/stalled-handshake', 'pending:0', 'closed:0');
    if (records.isNotEmpty) {
      throw StateError('Metadata client emitted unsanitized library logs');
    }
    stdout.writeln('Verified exact metadata from independent v1 seeder');
    stdout.writeln('Verified metadata size boundary and peer cancellation');
  } finally {
    await subscription.cancel();
  }
  if (mode == 'all') await verifyTransfer(policy);
}

Future<void> _verifyTrackerLookup(
  TorrentMetadata fixture,
  TorrentNetworkPolicy policy,
  String trackerUri,
) async {
  final tracker = Uri.encodeQueryComponent(trackerUri);
  await _verifyOnce(fixture, _trackerBackend(policy), '&tr=$tracker');
}

DTorrentBackend _trackerBackend(TorrentNetworkPolicy policy) => DTorrentBackend(
  policy: policy,
  dhtFactory: () => throw StateError('Unexpected DHT in tracker-only lookup'),
  lookupTimeout: const Duration(seconds: 8),
);

Future<void> _verifyRejectedTracker(
  TorrentMetadata fixture,
  TorrentNetworkPolicy policy,
  String trackerUri,
) async {
  try {
    await _verifyTrackerLookup(fixture, policy, trackerUri);
  } on TorrentLookupFailure catch (error) {
    if (error.reason == TorrentLookupFailureReason.unavailable) return;
    rethrow;
  }
  throw StateError('Metadata lookup succeeded through a rejected tracker');
}

Future<void> _verifyTrackerlessDhtLookup(
  TorrentMetadata fixture,
  InternetAddress swarm,
  TorrentNetworkPolicy policy,
) async {
  final dht = BittorrentDHTAdapter(
    driver: InRepoStandaloneDHTDriver(
      networkPolicy: policy,
      bootstrapNodes: [Uri.parse('udp://swarm:6882')],
    ),
    bootstrapMaxAttempts: 1,
    operationMaxAttempts: 1,
  );
  final backend = DTorrentBackend(
    policy: policy,
    dhtFactory: () => dht,
    lookupTimeout: const Duration(seconds: 8),
  );
  await _verifyOnce(fixture, backend, '');
}

Future<void> _verifyOnce(
  TorrentMetadata fixture,
  DTorrentBackend backend,
  String trackerQuery,
) async {
  final input = parseMagnet('magnet:?xt=urn:btih:${fixture.infoHash}$trackerQuery');
  final metadata = await backend.resolveMagnet(input, cancelled: Completer<void>().future);
  if (metadata.infoHash != fixture.infoHash ||
      !_sameList(metadata.infoBytes, fixture.infoBytes) ||
      !_sameList(metadata.trackers, input.trackers)) {
    throw StateError('Metadata differs from the independent seeder or magnet');
  }
}

bool _sameList<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> _verifyRedirectRequests() async {
  if (await _fixtureStatus('/tls-checks') != '1:1:1:0') {
    throw StateError('Unexpected tracker redirect requests');
  }
}

Future<void> _verifyRedirectPrivacy(TorrentMetadata fixture, String origin) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final hash = fixture.infoHash.replaceAllMapped(RegExp('..'), (match) => '%${match[0]}');
    for (final path in ['redirect', 'foreign']) {
      final url = Uri.parse('$origin/$path?fixture=pdm&info_hash=$hash&extra=discard');
      final request = await client.getUrl(url);
      request.followRedirects = false;
      final response = await request.close().timeout(const Duration(seconds: 3));
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>();
      if (response.statusCode != HttpStatus.found || location == null || location.contains('extra=')) {
        throw StateError('Fixture redirect must not reflect arbitrary query fields');
      }
    }
  } finally {
    client.close(force: true);
  }
}

Future<void> _verifyCancellation(TorrentMetadata fixture, TorrentNetworkPolicy policy) async {
  final tracker = Uri.encodeQueryComponent('http://swarm:8080/stalled');
  final input = parseMagnet('magnet:?xt=urn:btih:${fixture.infoHash}&tr=$tracker');
  final backend = _trackerBackend(policy);
  final cancelled = Completer<void>();
  try {
    await backend.resolveMagnet(input, cancelled: Future<void>.value());
    throw StateError('Pre-cancelled metadata lookup succeeded');
  } on TorrentLookupFailure catch (error) {
    if (error.reason != TorrentLookupFailureReason.cancelled) rethrow;
  }
  if (await _fixtureStatus('/stalled-state') != 'idle') {
    throw StateError('Pre-cancelled metadata lookup contacted the tracker');
  }
  await _cancelAtStatus(backend, input, cancelled, '/stalled-state', 'pending', 'closed');
}

Future<void> _verifyMetadataPeer(
  TorrentMetadata fixture,
  TorrentNetworkPolicy policy,
  String route,
  String beforeCancel,
  String afterCancel,
) {
  final tracker = Uri.encodeQueryComponent('http://swarm:8080$route');
  final input = parseMagnet('magnet:?xt=urn:btih:${fixture.infoHash}&tr=$tracker');
  return _cancelAtStatus(
    _trackerBackend(policy), input, Completer<void>(),
    '/metadata-peer-state', beforeCancel, afterCancel,
  );
}

Future<void> _cancelAtStatus(
  DTorrentBackend backend,
  MagnetInput input,
  Completer<void> cancelled,
  String statusPath,
  String beforeCancel,
  String afterCancel,
) async {
  final result = backend.resolveMagnet(input, cancelled: cancelled.future)
      .then<TorrentLookupFailureReason?>((_) => null, onError: (Object error) {
        if (error is TorrentLookupFailure) return error.reason;
        throw error;
      });
  try {
    await _awaitStatus(statusPath, beforeCancel);
  } finally {
    cancelled.complete();
  }
  if (await result.timeout(const Duration(seconds: 2)) != TorrentLookupFailureReason.cancelled) {
    throw StateError('In-flight metadata lookup did not cancel');
  }
  await _awaitStatus(statusPath, afterCancel);
}

Future<void> _awaitStatus(String path, String expected) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 2)) {
    if (await _fixtureStatus(path) == expected) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  throw StateError('Fixture did not reach expected state: $expected');
}

Future<String> _fixtureStatus(String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    final request = await client.getUrl(Uri.parse('http://swarm:8080$path'));
    final response = await request.close().timeout(const Duration(seconds: 1));
    if (response.statusCode != HttpStatus.ok) throw StateError('Fixture status unavailable');
    return await response.transform(ascii.decoder).join().timeout(const Duration(seconds: 1));
  } finally {
    client.close(force: true);
  }
}

Future<TorrentMetadata> _awaitFixture() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < const Duration(seconds: 10)) {
      try {
        final request = await client.getUrl(Uri.parse('http://swarm:8080/metainfo'));
        final response = await request.close().timeout(const Duration(seconds: 1));
        if (response.statusCode != HttpStatus.ok) {
          throw StateError('Fixture failed to serve metainfo');
        }
        final bytes = BytesBuilder();
        await for (final chunk in response.timeout(const Duration(seconds: 1))) {
          bytes.add(chunk);
        }
        return parseMetainfo(bytes.takeBytes());
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    throw StateError('Fixture did not become ready');
  } finally {
    client.close(force: true);
  }
}
