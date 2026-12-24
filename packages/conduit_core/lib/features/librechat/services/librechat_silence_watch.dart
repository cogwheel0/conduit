import 'dart:async';

import 'package:clock/clock.dart';

import 'package:conduit_core/ports/app_lifecycle.dart';

/// Notices that a followed reply has said nothing for [limit], while the app
/// is in front.
///
/// LibreChat sends nothing while a model thinks, and a connection can die
/// without an error, so silence alone tells neither. [onSilence] finds out;
/// it is called at most once in [limit], and at once when the app comes back
/// to a stream that said nothing just before.
final class LibreChatSilenceWatch {
  LibreChatSilenceWatch(AppLifecyclePort lifecycle, this.onSilence)
    : _background = lifecycle.current?.isBackground ?? false {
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
  }

  static const Duration limit = Duration(minutes: 1);
  static const Duration _justNow = Duration(seconds: 5);

  final void Function() onSilence;
  late final StreamSubscription<AppLifecyclePhase> _phases;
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
  }

  /// Asks when the stream has been silent for [silence] and nothing was asked
  /// within [limit]; else looks again when that can first be so.
  void _check(Duration silence) {
    _timer?.cancel();
    final now = clock.now();
    var due = _heard.add(silence);
    if (_asked?.add(limit) case final next? when next.isAfter(due)) due = next;
    if (due.isAfter(now)) {
      _timer = Timer(due.difference(now), () => _check(limit));
      return;
    }
    _asked = now;
    _timer = Timer(limit, () => _check(limit));
    onSilence();
  }
}
