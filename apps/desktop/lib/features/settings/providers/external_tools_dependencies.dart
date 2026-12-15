import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdm/core/services/external_tools_service.dart';

import '../domain/external_tools_maintenance.dart';

final externalToolsMaintenanceProvider = Provider<ExternalToolsMaintenance>(
  (ref) => throw StateError(
    'External tools maintenance must be bound at the app root',
  ),
);

final externalToolsOperationsProvider = Provider((ref) {
  final service = ref.watch(externalToolsUpdateServiceProvider);
  return (
    checkAll: service.checkAll,
    installUpdates: service.installUpdates,
    removeDownloaded: service.removeDownloaded,
    inspectInstalled: service.inspectInstalled,
  );
});
