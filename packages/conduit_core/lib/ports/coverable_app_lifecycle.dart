import 'dart:async';

import 'app_lifecycle.dart';

/// The app's lifecycle over a host whose own view a native screen can cover.
///
/// A full-screen native screen takes the host's view out of the window, and
/// the host then reports that view, not the app: it leaves
/// [AppLifecyclePhase.resumed] although the app is in front, and while the
/// view is out of the window it reports nothing at all, a real trip to the
/// background included. So while covered, the phase comes from the window's
/// own activation, which the platform reports through [coveredSceneChanged],
/// and the host's changes are not passed on.
///
/// With nothing covering the view this is the host's port unchanged: the
/// same [current], every change passed on as it arrives.
class CoverableAppLifecycle implements AppLifecyclePort {
  CoverableAppLifecycle(this._host) {
    _hostChanges = _host.changes.listen(_onHostChange);
  }

  final AppLifecyclePort _host;
  late final StreamSubscription<AppLifecyclePhase> _hostChanges;

  // Synchronous, so a change passed on from the host reaches listeners when
  // it would have without this port in between.
  final StreamController<AppLifecyclePhase> _changes =
      StreamController<AppLifecyclePhase>.broadcast(sync: true);

  int _covers = 0;

  /// The phase this port reports instead of the host's, while covered or
  /// [_heldInBackground]; null otherwise.
  AppLifecyclePhase? _own;

  /// The cover went while the window was in the background. The host's view
  /// is back in the window, but the host says `inactive` for it there; the
  /// app stays in the background until the host reports it resumed.
  bool _heldInBackground = false;

  bool get isCovered => _covers > 0;

  @override
  AppLifecyclePhase? get current => _own ?? _host.current;

  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;

  /// A native screen is about to cover the host's view. Called before it is
  /// shown, so the host's reaction to losing its view is not passed on.
  void cover() {
    if (_covers++ > 0) return;
    _heldInBackground = false;
    _own = current ?? AppLifecyclePhase.resumed;
  }

  /// The window's activation changed while covered: [phase] is
  /// [AppLifecyclePhase.resumed], [AppLifecyclePhase.inactive] or
  /// [AppLifecyclePhase.paused]. Ignored when nothing covers the view.
  void coveredSceneChanged(AppLifecyclePhase phase) {
    if (!isCovered) return;
    _set(phase);
  }

  /// The native screen has gone and the host's view is back. Called once the
  /// host has had its view back: its own report for that has arrived, so
  /// [current] is the host's again, unless the window is in the background.
  void uncover() {
    if (_covers == 0 || --_covers > 0) return;
    if (_own case final phase? when phase.isBackground) {
      _heldInBackground = true;
      return;
    }
    final shown = _own;
    _own = null;
    final phase = _host.current;
    if (phase != null && phase != shown) _emit(phase);
  }

  void _onHostChange(AppLifecyclePhase phase) {
    if (isCovered) return;
    if (_heldInBackground) {
      if (phase != AppLifecyclePhase.resumed &&
          phase != AppLifecyclePhase.detached) {
        return;
      }
      _heldInBackground = false;
      _own = null;
    }
    _emit(phase);
  }

  void _set(AppLifecyclePhase phase) {
    if (phase == _own) return;
    _own = phase;
    _emit(phase);
  }

  void _emit(AppLifecyclePhase phase) {
    if (!_changes.isClosed) _changes.add(phase);
  }

  Future<void> dispose() async {
    await _hostChanges.cancel();
    await _changes.close();
  }
}
