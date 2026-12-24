import 'dart:async';

import 'realtime_call_state.dart';

/// The audio of one Realtime call. It compares whether the call should have
/// its audio with whether it has, takes one step, and looks again, until they
/// agree. Nothing else opens a call's audio or gives it up while it goes on.
///
/// Giving up waits for nothing, also while an opening is slow or stuck. What
/// still comes of a step left behind is ignored, its failure too: a release
/// sent after an opening ends that one.
final class RealtimeCallAudio {
  RealtimeCallAudio({
    required RealtimeCallEngine engine,
    required bool Function() wanted,
    required Future<void> Function() prepare,
    required void Function() opened,
    required bool Function() withdraw,
    required bool Function() systemHolds,
    required void Function() failed,
  }) : _engine = engine,
       _wanted = wanted,
       _prepare = prepare,
       _opened = opened,
       _withdraw = withdraw,
       _systemHolds = systemHolds,
       _failed = failed;

  final RealtimeCallEngine _engine;
  final bool Function() _wanted;

  /// Readies the device's audio for a call that was without it.
  final Future<void> Function() _prepare;
  final void Function() _opened;

  /// Asked when the audio did not open: whether the call goes without it.
  final bool Function() _withdraw;
  final bool Function() _systemHolds;
  final void Function() _failed;

  var _wants = true;
  var _has = false;
  var _over = false;
  var _changes = 0;
  var _changed = Completer<void>();
  Future<void>? _following;

  /// Opens the call's first audio. Completes once the call has what it should,
  /// or with why the audio did not open.
  Future<void> open() {
    _read();
    return _follow();
  }

  /// Looks again. Whoever changes what [RealtimeCallAudio] goes by calls this.
  void look() {
    if (_over) return;
    _read();
    if (_following != null || _has == _wants) return;
    unawaited(_follow().catchError((Object _) => _failed()));
  }

  /// The call is over: what is still under way counts no more.
  void close() {
    _over = true;
    _change();
  }

  void _read() {
    final wants = _wanted();
    if (wants == _wants) return;
    _wants = wants;
    _change();
    if (wants) return;
    _has = false;
    _engine.setHeld(true);
  }

  void _change() {
    ++_changes;
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }

  Future<void> _follow() =>
      _following ??= _run().whenComplete(() => _following = null);

  Future<void> _run() async {
    while (!_over && _wants && !_has) {
      final changes = _changes;
      final changed = _changed.future;
      final held = _systemHolds();
      try {
        await Future.any([_open(changes), changed]);
      } on Object {
        if (changes != _changes) continue;
        // What had the microphone then is gone since: once more, without it.
        if (held && !_systemHolds()) continue;
        if (!_withdraw()) rethrow;
        _read();
      }
    }
  }

  Future<void> _open(int changes) async {
    if (_engine.state.held) await _prepare();
    if (changes != _changes) return;
    await _engine.openAudio();
    if (changes != _changes) return;
    _has = true;
    _engine.setHeld(false);
    _opened();
  }
}
