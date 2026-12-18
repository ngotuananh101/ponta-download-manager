import 'dart:async';

/// Asynchronous, typed events for the vendored runtime. Neither payloads nor
/// lifecycle operations are sent to the application's logging sinks.
mixin EventsEmittable<T> {
  final events = EventsEmitter<T>();

  EventsListener<T> createListener() => EventsListener<T>(events);
}

class EventsEmitter<T> {
  final _controller = StreamController<T>.broadcast();

  void emit(T event) {
    if (!_controller.isClosed) _controller.add(event);
  }

  Future<void> dispose() => _controller.close();
}

class EventsListener<T> {
  EventsListener(this._emitter);

  final EventsEmitter<T> _emitter;
  final _subscriptions = <StreamSubscription<T>>[];
  Future<void>? _stopping;

  void listen(FutureOr<void> Function(T) callback) {
    if (_stopping != null) throw StateError('Event listener is closed');
    _subscriptions.add(_emitter._controller.stream.listen(callback));
  }

  void on<E extends T>(FutureOr<void> Function(E) callback) {
    listen((event) {
      if (event is E) callback(event);
    });
  }

  Future<void> dispose() => _stopping ??= _stop();

  Future<void> _stop() async {
    await Future.wait(_subscriptions.map((subscription) => subscription.cancel()));
    _subscriptions.clear();
  }
}
