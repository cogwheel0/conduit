import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show OpenWebUiUserSettingsCache, openWebUiUserSettingsCacheProvider;
import 'package:conduit_core/sync/clock.dart' show SyncClock;
import 'package:riverpod/misc.dart' show Override;

/// A clock for [TurnsService]'s waits (its `now` and `pause`) that moves
/// only while the test awaits a step ([during]), never with the wall clock.
///
/// A pause asked during a step ends through the event loop, with the clock
/// at its end, so a loop of pauses lets sockets and timers run between
/// them. Outside a step, pauses stay pending. A pause of a second or more
/// caps a wait on something else and ends only when the test moves the
/// clock past it ([advance]): until then, what it caps decides.
final class StepClock {
  DateTime _now = DateTime.utc(2026, 11, 20, 9);
  final List<({DateTime end, Completer<void> done})> _paused = [];
  final List<({DateTime end, Completer<void> done})> _long = [];
  int _steps = 0;
  bool _releasing = false;

  DateTime now() => _now;

  final List<Completer<void>> _asked = [];

  /// Completes once a pause is next asked for: outside a step, what asked
  /// for it waits there until a step runs.
  Future<void> nextPause() {
    final asked = Completer<void>();
    _asked.add(asked);
    return asked.future;
  }

  Future<void> pause(Duration duration) {
    for (final asked in _asked) {
      asked.complete();
    }
    _asked.clear();
    final done = Completer<void>();
    if (duration < const Duration(seconds: 1)) {
      _paused.add((end: _now.add(duration), done: done));
      _releaseSoon();
    } else {
      _long.add((end: _now.add(duration), done: done));
    }
    return done.future;
  }

  /// Moves the clock on by [by], ending the long pauses that end by then.
  void advance(Duration by) {
    _now = _now.add(by);
    final due = [
      for (final pause in _long)
        if (!pause.end.isAfter(_now)) pause,
    ];
    for (final pause in due) {
      _long.remove(pause);
      pause.done.complete();
    }
  }

  /// Awaits [step], with the clock moving until it ends.
  Future<T> during<T>(Future<T> step) async {
    _steps++;
    _releaseSoon();
    try {
      return await step;
    } finally {
      _steps--;
    }
  }

  void _releaseSoon() {
    if (_steps == 0 || _releasing || _paused.isEmpty) return;
    _releasing = true;
    Timer.run(() {
      _releasing = false;
      if (_steps == 0) return;
      final due = [..._paused];
      _paused.clear();
      for (final pause in due) {
        if (pause.end.isAfter(_now)) _now = pause.end;
        pause.done.complete();
      }
    });
  }
}

/// The outbox's clock: it moves only as a test passes time, or with the
/// device's while it [runs].
///
/// It counts whole seconds. On the device's own, a request that fails right
/// before a second ends is tried again at once, not a second later, and a test
/// that looks at what waits finds it under way.
final class OutboxClock implements SyncClock {
  OutboxClock({this.runs = false});

  bool runs;
  int now = _device();

  static int _device() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  @override
  int nowEpochSeconds() => runs ? now = _device() : now;
}

/// Has the waits for the account's settings go by [clock]: a read a test holds
/// is waited for until the test moves it on.
Override settingsOnClock(StepClock clock) =>
    openWebUiUserSettingsCacheProvider.overrideWith(
      (ref) => OpenWebUiUserSettingsCache(
        time: Clock(clock.now),
        pause: clock.pause,
      ),
    );
