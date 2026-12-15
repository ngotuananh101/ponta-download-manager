import 'package:fpdart/fpdart.dart';
import 'package:pdm/core/error/failures.dart';

import '../app_settings.dart';
import '../settings_repository.dart';

/// Retains the original exception for the existing controller/UI contract.
class SettingsSaveFailure extends Failure {
  SettingsSaveFailure(this.cause, this.stackTrace) : super(cause.toString());

  final Object cause;
  final StackTrace stackTrace;
}

class SaveSettings {
  SaveSettings({
    required this._repository,
    required this._setAutostart,
    required this._isLoggingEnabled,
    required this._setLoggingEnabled,
  });

  final SettingsRepository _repository;
  final Future<void> Function(bool) _setAutostart;
  final bool Function() _isLoggingEnabled;
  final void Function(bool) _setLoggingEnabled;
  bool _saving = false;

  Future<Either<Failure, Unit>> call(
    AppSettings value, {
    List<String>? recentDirectories,
    Map<String, bool>? exclusionEdits,
    bool keepLatestConflict = false,
  }) async {
    try {
      value.validate();
      if (_saving) throw StateError('A settings save is already in progress');
      _saving = true;
      try {
        final previous = _repository.loadSettings();
        final autostartChanged =
            previous.launchAtStartup != value.launchAtStartup;
        final loggingWasEnabled = _isLoggingEnabled();
        if (autostartChanged) await _setAutostart(value.launchAtStartup);
        try {
          _setLoggingEnabled(value.systemLoggingEnabled);
          final latest = autostartChanged
              ? _repository.loadSettings()
              : previous;
          final saved =
              exclusionEdits == null &&
                  !keepLatestConflict &&
                  latest.hasSameExclusions(previous.excludedSites)
              ? value
              : value.mergeConcurrentChanges(
                  latest,
                  exclusionEdits ?? value.exclusionChangesFrom(previous),
                  keepLatestConflict: keepLatestConflict,
                );
          _repository.saveSettings(saved, recentDirectories: recentDirectories);
        } catch (error) {
          final rollbackErrors = <String>[];
          try {
            _setLoggingEnabled(loggingWasEnabled);
          } catch (rollback) {
            rollbackErrors.add(
              'System logging could not be restored: $rollback',
            );
          }
          if (autostartChanged) {
            try {
              await _setAutostart(previous.launchAtStartup);
            } catch (rollback) {
              rollbackErrors.add(
                'Startup registration could not be restored: $rollback',
              );
            }
          }
          if (rollbackErrors.isNotEmpty) {
            throw StateError(
              'Settings could not be saved: $error. ${rollbackErrors.join('. ')}',
            );
          }
          rethrow;
        }
        return right(unit);
      } finally {
        _saving = false;
      }
    } catch (error, stackTrace) {
      return left(SettingsSaveFailure(error, stackTrace));
    }
  }
}
