import 'dart:io';

/// Policy supplied by the embedding application, not by metainfo or peers.
abstract interface class NetworkPolicy {
  bool allows(InternetAddress address, int port);
  Future<List<InternetAddress>> resolve(String host, int port);
  Uri trackerRedirect(Uri original, String location);
}
