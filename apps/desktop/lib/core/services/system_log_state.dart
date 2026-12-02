import 'package:flutter/foundation.dart';

/// The observable state of system logging, kept separate from the persisted
/// preference: a write failure stops logging without changing what the user
/// asked to be saved, and the Settings UI must show both facts.
@immutable
class SystemLogState {
  const SystemLogState({
    required this.active,
    this.error,
  });

  /// Whether records are being written right now.
  final bool active;

  /// The last runtime failure, or null after a clean (re)enable.
  final String? error;

  @override
  bool operator ==(Object other) =>
      other is SystemLogState && other.active == active && other.error == error;

  @override
  int get hashCode => Object.hash(active, error);
}

/// A listenable view of the service's runtime status for widgets.
class SystemLogStatus extends ChangeNotifier {
  SystemLogStatus(this._read);

  final SystemLogState Function() _read;
  SystemLogState? _last;

  SystemLogState get state => _read();

  /// Re-reads the service and notifies only when the observable state changed.
  void refresh() {
    final next = _read();
    if (next == _last) return;
    _last = next;
    notifyListeners();
  }
}
