import 'dart:io';

import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';

final class TorrentEndpointDenied implements Exception {
  const TorrentEndpointDenied();

  @override
  String toString() => 'Torrent endpoint denied';
}

final class TorrentNetworkPolicy implements NetworkPolicy {
  const TorrentNetworkPolicy.publicOnly() : _fixtureEndpoints = null;

  TorrentNetworkPolicy.fixture(Set<(InternetAddress, int)> endpoints)
      : _fixtureEndpoints = Set.unmodifiable(endpoints);

  final Set<(InternetAddress, int)>? _fixtureEndpoints;

  @override
  bool allows(InternetAddress address, int port) {
    if (port < 1 || port > 65535) return false;
    final fixtureEndpoints = _fixtureEndpoints;
    if (fixtureEndpoints != null) {
      return fixtureEndpoints.contains((address, port));
    }

    final bytes = address.rawAddress;
    if (bytes.length == 4) return _allowsV4(bytes, 0);
    if (bytes.length != 16 || address.address.contains('%')) return false;
    if (bytes[10] == 0xff && bytes[11] == 0xff &&
        bytes.take(10).every((byte) => byte == 0)) {
      return _allowsV4(bytes, 12);
    }

    // Limit IPv6 to global unicast. Exclude special-use, transition and
    // documentation prefixes even when they fall in that range.
    final first = bytes[0];
    final second = bytes[1];
    final third = bytes[2];
    final fourth = bytes[3];
    return (first & 0xe0) == 0x20 &&
        !(first == 0x20 && second == 0x01 &&
          (third < 2 || (third == 0x0d && fourth == 0xb8))) &&
        !(first == 0x20 && second == 0x02) &&
        !(first == 0x3f && second == 0xfe) &&
        !(first == 0x3f && second == 0xff && third < 16);
  }

  @override
  Future<List<InternetAddress>> resolve(
    String host,
    int port, {
    Future<List<InternetAddress>> Function(String host)? lookup,
  }) async {
    if (host.isEmpty || port < 1 || port > 65535) {
      throw const TorrentEndpointDenied();
    }
    final literal = InternetAddress.tryParse(host);
    final List<InternetAddress> candidates;
    try {
      candidates = literal != null
          ? [literal]
          : await (lookup ?? InternetAddress.lookup)(host);
    } on SocketException {
      throw const TorrentEndpointDenied();
    }
    final pinned = candidates.where((address) => allows(address, port)).toSet();
    if (pinned.isEmpty) throw const TorrentEndpointDenied();
    return List.unmodifiable(pinned);
  }

  @override
  Uri trackerRedirect(Uri original, String location) {
    final Uri target;
    try {
      target = original.resolve(location);
    } on FormatException {
      throw const TorrentEndpointDenied();
    }
    if ((original.scheme != 'http' && original.scheme != 'https') ||
        original.host.isEmpty || original.authority.contains('@') ||
        original.hasFragment || target.authority.contains('@') ||
        target.hasFragment || target.scheme != original.scheme ||
        target.host != original.host || target.port != original.port) {
      throw const TorrentEndpointDenied();
    }
    return target;
  }

  static bool _allowsV4(List<int> bytes, int offset) {
    final first = bytes[offset];
    final second = bytes[offset + 1];
    final third = bytes[offset + 2];
    return first != 0 && first != 10 && first != 127 && first < 224 &&
        !(first == 100 && second >= 64 && second < 128) &&
        !(first == 169 && second == 254) &&
        !(first == 172 && second >= 16 && second < 32) &&
        !(first == 192 &&
          ((second == 0 && (third == 0 || third == 2)) ||
           (second == 88 && third == 99) || second == 168)) &&
        !(first == 198 && (second == 18 || second == 19 ||
          (second == 51 && third == 100))) &&
        !(first == 203 && second == 0 && third == 113);
  }
}
