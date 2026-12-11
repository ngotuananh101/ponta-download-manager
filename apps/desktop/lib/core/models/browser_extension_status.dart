/// Whether a browser profile has the PDM extension, and why not when it
/// does not.
enum ExtensionStatus {
  /// The profile lists the extension and the path it points at exists.
  installed,

  /// The browser exists but has no entry for the extension.
  notInstalled,

  /// The browser remembers a different extension directory (the app moved),
  /// or a Preferences file that cannot be parsed.
  needsRepair,

  /// The browser is running, and it would overwrite Preferences on exit.
  browserRunning,

  /// User consent or a manual browser step is required, or safe shutdown
  /// could not be verified. Preferences are left untouched.
  needsUserAction,
}

/// One browser profile and the state of the extension in it.
class BrowserExtensionStatus {
  const BrowserExtensionStatus({
    required this.browserId,
    required this.browserLabel,
    required this.profilePath,
    required this.status,
    this.reason,
  });

  final String browserId;
  final String browserLabel;

  /// The profile directory (`.../google-chrome/Default`).
  final String profilePath;
  final ExtensionStatus status;

  /// Human-readable explanation, shown under the browser name.
  final String? reason;

  @override
  String toString() =>
      'BrowserExtensionStatus($browserId/$profilePath: $status)';
}
