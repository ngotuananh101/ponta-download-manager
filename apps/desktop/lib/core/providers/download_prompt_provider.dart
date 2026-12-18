import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A single foreground slot shared by manual Add and browser offers.
final downloadPromptSlotProvider = Provider<DownloadPromptSlot>((ref) => DownloadPromptSlot());

class DownloadPromptSlot {
  Object? _owner;

  /// Returns an idempotent release callback, or null if already reserved.
  void Function()? tryReserve() {
    if (_owner != null) return null;
    final owner = Object();
    _owner = owner;
    return () {
      if (identical(_owner, owner)) _owner = null;
    };
  }
}
