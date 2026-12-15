import 'dart:io';

/// A site is stored as a hostname only, even when pasted as an HTTP URL.
/// International names arrive from browser URL parsing as ASCII punycode.
String? normalizeExcludedSite(String input) {
  final text = input.trim();
  if (text.isEmpty || text.contains(RegExp(r'[\\\r\n\t]'))) return null;
  final absolute = RegExp(r'^https?://', caseSensitive: false).hasMatch(text);
  if (!absolute && text.contains(RegExp(r'[/?#]'))) return null;
  final address = absolute ? text : 'https://$text';
  final authority = address.split('/')[2].split(RegExp(r'[?#]')).first;
  if (authority.isEmpty || authority.contains(RegExp(r'[@%*]'))) return null;
  final uri = Uri.tryParse(address);
  if (uri == null || uri.host.isEmpty || uri.port > 65535 || uri.port < 0) {
    return null;
  }
  if (uri.host.contains(':')) {
    final ip = InternetAddress.tryParse(uri.host);
    if (ip == null) return null;
    return '[${InternetAddress.fromRawAddress(ip.rawAddress).address}]';
  }
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (RegExp(r'(^|\.)([0-9]+|0x[0-9a-f]*)$').hasMatch(host)) {
    final ip = InternetAddress.tryParse(host);
    return ip?.type == InternetAddressType.IPv4 ? ip!.address : null;
  }
  final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  if (host.length > 253 || !host.split('.').every(label.hasMatch)) return null;
  return host;
}

/// Accept only hostname deltas, never a settings snapshot or arbitrary keys.
Map<String, bool>? parseExclusionEdits(Object? raw) {
  if (raw is! Map<String, Object?>) return null;
  final result = <String, bool>{};
  for (final entry in raw.entries) {
    final value = entry.value;
    if (value is! bool || normalizeExcludedSite(entry.key) != entry.key) {
      return null;
    }
    result[entry.key] = value;
  }
  return result;
}
