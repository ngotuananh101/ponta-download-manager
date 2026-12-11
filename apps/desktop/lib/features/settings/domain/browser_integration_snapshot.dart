import 'package:pdm/core/models/browser_extension_status.dart';
import 'package:pdm/core/models/browser_registration.dart';

/// Everything the Browser integration section shows: what each browser
/// profile looks like, plus the instructions that only a user can follow.
class BrowserIntegrationSnapshot {
  const BrowserIntegrationSnapshot({
    required this.statuses,
    this.manualSteps,
    this.hostPath,
    this.hostRegistration,
    this.setupReason,
  });

  final List<BrowserExtensionStatus> statuses;

  /// Platform-specific instructions for the browsers the app cannot set up
  /// itself (Windows Chrome/Edge, Firefox). Null when there are none.
  final String? manualSteps;

  /// The native host binary the manifests point at, for the "host" line.
  final String? hostPath;
  final BrowserIntegrationResult? hostRegistration;
  final String? setupReason;

  bool get allReady =>
      hostRegistration?.reason == null &&
      hostRegistration?.ok == true &&
      statuses.isNotEmpty &&
      statuses.every((s) => s.status == ExtensionStatus.installed);
}
