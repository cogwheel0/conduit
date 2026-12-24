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
/// to a stream that said nothing just before.
///
/// The device joining a network can cut the connection too, and there the
/// server's word doesn't help: it may still think, with the way to it gone.
/// [onMoved] opens the stream anew, once the words have stopped.
final class LibreChatSilenceWatch {
  LibreChatSilenceWatch(
    AppLifecyclePort lifecycle,
    ConnectivityPort network,
    this.onSilence,
    this.onMoved,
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
      if (!online || !_listening) return;
      _moved = true;
      if (!_background) _check(limit);
    });
  }

  static const Duration limit = Duration(minutes: 1);
  static const Duration _justNow = Duration(seconds: 5);

  final void Function() onSilence;
  final void Function() onMoved;
  late final StreamSubscription<AppLifecyclePhase> _phases;
  late final StreamSubscription<bool> _networks;
  bool _background;
  bool _listening = false;

  /// A network was joined since the stream was opened.
  bool _moved = false;
  Timer? _timer;
  DateTime _heard = clock.now();
  DateTime? _asked;

  /// A stream is being opened: its silence counts from now.
  void start() {
    _listening = true;
    _moved = false;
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
  /// within [limit]; else looks again when that can first be so. After a move
  /// a few seconds of silence are enough, whatever was asked.
  void _check(Duration silence) {
    _timer?.cancel();
    final now = clock.now();
    var due = _heard.add(_moved ? _justNow : silence);
    if (_asked?.add(limit) case final next?
        when !_moved && next.isAfter(due)) {
      due = next;
    }
    if (due.isAfter(now)) {
      _timer = Timer(due.difference(now), () => _check(limit));
      return;
    }
    if (_moved) return onMoved();
    _asked = now;
    _timer = Timer(limit, () => _check(limit));
    onSilence();
  }
}
