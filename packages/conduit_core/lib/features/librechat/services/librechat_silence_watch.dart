import 'dart:async';

import 'package:clock/clock.dart';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/connectivity_port.dart';

/// Notices that a followed reply has said nothing for [limit], while the app
/// is in front.
///
/// LibreChat sends nothing while a model thinks, and a connection can die
/// without an error, so silence alone tells neither. [onSilence] finds out;
/// it is called at most once in [limit], and at once when the app comes back
/// to a stream that said nothing just before. The device joining a network can
/// cut the connection, whatever was answered before: it is asked then as soon
/// as the words stop.
final class LibreChatSilenceWatch {
  LibreChatSilenceWatch(
    AppLifecyclePort lifecycle,
    ConnectivityPort network,
    this.onSilence,
  ) : _background = lifecycle.current?.isBackground ?? false {
    _phases = lifecycle.changes.listen((phase) {
      if (phase.isBackground == _background) return;
      _background = phase.isBackground;
      if (_background) {
        _timer?.cancel();
        _timer = null;
      } else if (_listening) {
        _check(clock.now().difference(_heard) < _justNow ? limit : _justNow);
      }
    });
    _networks = network.onChanged.listen((online) {
      if (online && _listening && !_background) {
        _check(_justNow, pause: _justNow);
      }
    });
  }

  static const Duration limit = Duration(minutes: 1);
  static const Duration _justNow = Duration(seconds: 5);

  final void Function() onSilence;
  late final StreamSubscription<AppLifecyclePhase> _phases;
  late final StreamSubscription<bool> _networks;
  bool _background;
  bool _listening = false;
  Timer? _timer;
  DateTime _heard = clock.now();
  DateTime? _asked;

  /// A stream is being opened: its silence counts from now.
  void start() {
    _listening = true;
    _heard = clock.now();
    if (!_background) _check(limit);
  }

  /// The stream said something. Called for every word, so it only notes it.
  void heard() => _heard = clock.now();

  /// The stream is closed; [start] watches the next one.
  void stop() {
    _listening = false;
    _timer?.cancel();
    _timer = null;
  }

  void close() {
    stop();
    unawaited(_phases.cancel());
    unawaited(_networks.cancel());
  }

  /// Asks when the stream has been silent for [silence] and nothing was asked
  /// within [pause]; else looks again when that can first be so, for a
  /// silence of [pause].
  void _check(Duration silence, {Duration pause = limit}) {
    _timer?.cancel();
    final now = clock.now();
    var due = _heard.add(silence);
    if (_asked?.add(pause) case final next? when next.isAfter(due)) due = next;
    if (due.isAfter(now)) {
      _timer = Timer(due.difference(now), () => _check(pause, pause: pause));
      return;
    }
    _asked = now;
    _timer = Timer(limit, () => _check(limit));
    onSilence();
  }
}
