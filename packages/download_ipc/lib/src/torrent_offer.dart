import 'dart:convert';

final _offerId = RegExp(r'^t1:([0-9]{13}):[0-9a-f]{32}$');
final _control = RegExp(r'[\x00-\x20\x7f-\x9f]');
final _topic = RegExp(r'^urn:btih:(?:[0-9a-f]{40}|[a-z2-7]{32})$', caseSensitive: false);

/// Syntactic checks only. The desktop validates freshness and the engine
/// validates the full input and network policy before any metadata lookup.
int? torrentOfferIssuedAt(Object? id) {
  if (id is! String || id.length != 49) return null;
  final match = _offerId.firstMatch(id);
  return match == null ? null : int.parse(match.group(1)!);
}

bool isTorrentOfferMagnet(Object? value) {
  const maxBytes = 16 * 1024;
  if (value is! String || value.length > maxBytes ||
      utf8.encode(value).length > maxBytes || _control.hasMatch(value)) {
    return false;
  }
  try {
    final uri = Uri.parse(value);
    return uri.scheme == 'magnet' && !uri.hasAuthority && uri.path.isEmpty &&
      !uri.hasFragment && (uri.queryParametersAll['xt'] ?? const []).any(_topic.hasMatch);
  } on FormatException {
    return false;
  } on ArgumentError {
    return false;
  }
}
