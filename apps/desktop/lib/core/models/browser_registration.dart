enum BrowserFamily { chromium, firefox }

/// A browser PDM can register its native messaging host with.
class BrowserTarget {
  const BrowserTarget({
    required this.id,
    required this.label,
    required this.family,
    required this.registryKey,
  });

  /// Stable identifier used by the UI and the tests: `chrome`, `firefox`, ...
  final String id;
  final String label;
  final BrowserFamily family;

  /// Registry path below HKCU on Windows; unused on Linux.
  final String registryKey;

  @override
  String toString() => 'BrowserTarget($id)';
}

/// What `ensureNativeHosts` managed to register.
class BrowserIntegrationResult {
  const BrowserIntegrationResult({required this.registered, this.reason});

  /// One entry per browser that now has a valid manifest, whether it was
  /// written just now or was already correct.
  final List<BrowserTarget> registered;

  /// Why nothing was registered, or why some browsers were skipped. Null
  /// when every detected browser is registered.
  final String? reason;

  bool get ok => registered.isNotEmpty;

  @override
  String toString() =>
      'BrowserIntegrationResult(${registered.map((t) => t.id)}, '
      'reason: $reason)';
}
