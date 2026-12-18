import 'dart:io';

import 'package:pdm_engine/src/torrent/torrent_network_policy.dart';
import 'package:test/test.dart';

void main() {
  final public = TorrentNetworkPolicy.publicOnly();
  group('outbound endpoint policy', () {
    for (final address in [
      '0.0.0.0', '10.1.2.3', '100.64.1.2', '127.9.8.7', '169.254.169.254',
      '172.16.1.2', '192.0.0.1', '192.0.2.1', '192.168.0.1', '192.88.99.1',
      '198.18.1.2', '198.51.100.4', '203.0.113.4', '224.0.0.1',
      '255.255.255.255', '::', '::1', 'fc00::1', 'fe80::1', 'ff02::1',
      '2001:db8::1', '2002:7f00:1::', '64:ff9b::a00:1', '3fff::1',
      '::ffff:127.0.0.1', '::ffff:192.168.0.1',
    ]) {
      test('rejects non-public $address', () {
        expect(public.allows(InternetAddress(address), 443), isFalse);
      });
    }

    test('allows only valid ports on public addresses', () {
      for (final address in ['93.184.215.14', '2606:4700::1111',
        '::ffff:93.184.215.14']) {
        final target = InternetAddress(address);
        expect(public.allows(target, 1), isTrue);
        expect(public.allows(target, 65535), isTrue);
        expect(public.allows(target, 0), isFalse);
        expect(public.allows(target, 65536), isFalse);
      }
    });

    test('pins only authorized resolved addresses and never dials the hostname', () async {
      final chosen = InternetAddress('93.184.215.14');
      final calls = <String>[];
      final addresses = await public.resolve('tracker.example', 443,
          lookup: (host) async {
        calls.add(host);
        return [InternetAddress('::ffff:127.0.0.1'), chosen];
      });
      expect(calls, ['tracker.example']);
      expect(addresses, [chosen]);
    });

    test('rejects a DNS answer with no usable address without exposing the host', () async {
      await expectLater(public.resolve('tracker.example', 443,
          lookup: (_) async => [InternetAddress('10.0.0.1')]),
          throwsA(isA<TorrentEndpointDenied>().having(
              (error) => error.toString(), 'safe error', 'Torrent endpoint denied')));
    });

    test('does not send literal addresses through DNS', () async {
      await expectLater(public.resolve('127.0.0.1', 443,
          lookup: (_) async => throw StateError('unexpected DNS lookup')),
          throwsA(isA<TorrentEndpointDenied>()));
    });

    test('fixture exception is scoped to its exact endpoint', () {
      final address = InternetAddress('10.7.0.2');
      final fixture = TorrentNetworkPolicy.fixture({(address, 9876)});
      expect(fixture.allows(address, 9876), isTrue);
      expect(fixture.allows(address, 9877), isFalse);
      expect(fixture.allows(InternetAddress('10.7.0.3'), 9876), isFalse);
      expect(fixture.allows(InternetAddress('93.184.215.14'), 9876), isFalse);
    });
  });

  group('tracker redirects', () {
    final original = Uri.parse('https://tracker.example:443/announce?token=secret');

    test('keeps authority on a relative redirect without copying old credentials', () {
      expect(public.trackerRedirect(original, '/other?x=1'),
          Uri.parse('https://tracker.example/other?x=1'));
    });

    for (final location in [
      'https://other.example/announce',
      'http://tracker.example/announce',
      'https://tracker.example:444/announce',
      'https://user@tracker.example/announce',
      '//127.0.0.1/announce',
      '/next#fragment',
    ]) {
      test('rejects redirect to $location', () {
        expect(() => public.trackerRedirect(original, location),
            throwsA(isA<TorrentEndpointDenied>()));
      });
    }
  });
}
