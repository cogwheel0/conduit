import 'dart:async';

import 'package:conduit_core/ports/app_lifecycle.dart';

/// A wait the server-list poll started, run when the test says.
final class PollWait implements Timer {
  PollWait(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;

  @override
  void cancel() => _active = false;

  void fire() {
    _active = false;
    _callback();
  }
}

/// The app going to the background and coming back, as the test says.
final class ScriptedLifecycle implements AppLifecyclePort {
  final StreamController<AppLifecyclePhase> _changes =
      StreamController<AppLifecyclePhase>.broadcast();
  AppLifecyclePhase _current = AppLifecyclePhase.resumed;

  @override
  AppLifecyclePhase? get current => _current;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  void emit(AppLifecyclePhase phase) {
    _current = phase;
    _changes.add(phase);
  }

  Future<void> close() => _changes.close();
}
