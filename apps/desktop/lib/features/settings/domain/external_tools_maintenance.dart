abstract interface class ExternalToolsMaintenance {
  Stream<bool> get busyChanges;

  Future<T> withExternalToolsMaintenance<T>(
    Future<T> Function(Future<void> Function() refresh) action,
  );
}
