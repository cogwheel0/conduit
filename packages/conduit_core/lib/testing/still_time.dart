import 'dart:async';

/// Time that stands still for what is begun in [run]: a timer there fires only as
/// the test moves on ([tick]). Sockets, storage and microtasks go on, as fake_async's
/// would not. With [only], just the timers of that length stand still.
final class StillTime {
  StillTime({this.only});

  final Duration? only;
  final List<_HeldTimer> _held = [];

  T run<T>(T Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (_, parent, zone, duration, callback) =>
          duration <= Duration.zero || (only ?? duration) != duration
          ? parent.createTimer(zone, duration, callback)
          : _hold((_) => callback(), periodic: false),
      createPeriodicTimer: (_, parent, zone, duration, callback) =>
          (only ?? duration) != duration
          ? parent.createPeriodicTimer(zone, duration, callback)
          : _hold(callback, periodic: true),
    ),
  );

  Timer _hold(void Function(Timer timer) callback, {required bool periodic}) {
    final timer = _HeldTimer(callback, periodic: periodic);
    _held.add(timer);
    return timer;
  }

  bool get holds => _held.any((timer) => timer.isActive);

  /// Each timer that waits now fires once.
  void tick() {
    for (final timer in [..._held]) {
      timer._fire();
    }
    _held.removeWhere((timer) => !timer.isActive);
  }
}

final class _HeldTimer implements Timer {
  _HeldTimer(this._callback, {required this.periodic});

  final void Function(Timer timer) _callback;
  final bool periodic;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  @override
  void cancel() => isActive = false;

  void _fire() {
    if (!isActive) return;
    isActive = periodic;
    tick++;
    _callback(this);
  }
}
