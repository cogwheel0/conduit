/// The microphone of one Standard voice call.
///
/// [microphoneFor] says what it should be, from what the person asked for and
/// what the call is doing. [ChatVoiceMicrophone] makes it so, and nothing
/// else in a call starts or stops a capture.
library;

import 'dart:async';

import 'package:conduit_core/utils/debug_logger.dart';

import 'voice_mode_ports.dart';

/// What a call's microphone should be.
enum MicrophoneWish {
  closed,

  /// A capture nobody transcribes, which keeps the call alive (iPhone) while
  /// it waits for a reply or speaks one.
  keepAlive,

  /// Listening under a reply, for Barge In.
  bargeIn,
  listening;

  bool get _open => this == bargeIn || this == listening;

  /// Whether going to [other] needs another capture.
  bool _sameCapture(MicrophoneWish other) =>
      this == other || _open && other._open;
}

/// [paused] is the person's pause or the system's. [replying]: a reply is
/// under way or being asked for. [bargeIn]: it may be talked over, and the
/// listening for that has not failed under it.
MicrophoneWish microphoneFor({
  required bool paused,
  required bool muted,
  required bool replying,
  required bool bargeIn,
}) {
  if (paused) return MicrophoneWish.closed;
  if (muted) {
    return replying ? MicrophoneWish.keepAlive : MicrophoneWish.closed;
  }
  if (!replying) return MicrophoneWish.listening;
  return bargeIn ? MicrophoneWish.bargeIn : MicrophoneWish.keepAlive;
}

/// What the capture is.
enum _Capture {
  closed,
  listening,
  bargeIn,

  /// The listen is over or was cut off; the input may still hold something.
  ended,

  /// The input gave its capture up for the wait.
  handedOver,
  keptAlive,
}

/// What a call does as its microphone changes.
abstract interface class MicrophoneCall {
  MicrophoneWish get wish;

  /// A listen is about to open, or one opened under a reply goes on after it.
  void listening();

  void heard(VoiceTranscriptEvent event);
  void loudness(int intensity);

  /// The listen ended by itself. Whether it ended with words.
  bool ended();

  /// Listens kept ending with nothing said.
  Future<void> heardNothing();

  /// A capture that is still wished for could not start, or died.
  Future<void> failed(Object error, StackTrace stackTrace);
}

/// Compares the call's wish with the capture, takes one step, and looks again
/// after every wait, until they agree.
///
/// A step whose wish has gone is left at once: the iPhone may wait a second
/// for an old engine and five for CallKit. What still comes of it is ignored,
/// its failure too. That goes by a count of changes, not by comparing wishes:
/// Pause and Resume within one step end at the wish they began with.
final class ChatVoiceMicrophone {
  ChatVoiceMicrophone({
    required VoiceModeInput input,
    required VoiceAudioSessionPort? audio,
    required MicrophoneCall call,
    required bool isIOS,
    required String? Function() callKitCallId,
    required bool Function() audioSessionManagedExternally,
    this.beforeFirstWords,
  }) : _input = input,
       _audio = audio,
       _call = call,
       _isIOS = isIOS,
       _callKitCallId = callKitCallId,
       _audioSessionManagedExternally = audioSessionManagedExternally;

  static const _maxEmptyRestarts = 4;
  static const _emptyRestartDelay = Duration(milliseconds: 250);
  static const _longestRestartDelay = Duration(seconds: 2);

  final VoiceModeInput _input;
  final VoiceAudioSessionPort? _audio;
  final MicrophoneCall _call;
  final bool _isIOS;
  final String? Function() _callKitCallId;
  final bool Function() _audioSessionManagedExternally;

  /// Runs once, when the first listen is open and before its words count.
  void Function()? beforeFirstWords;

  var _capture = _Capture.closed;
  var _wish = MicrophoneWish.closed;
  var _changes = 0;
  var _changed = Completer<void>();
  Completer<void>? _settling;
  var _over = false;

  /// Whether a wait capture was asked for and not ended yet.
  var _waiting = false;

  /// Whether a listen was cut off while it opened: the input is stopped
  /// before anything else.
  var _opening = false;
  var _cutOff = false;

  /// Whether the turn just begun still needs its audio mode.
  var _modeDue = false;
  Completer<void>? _turnReady;

  /// A hand-over still with the input, which the next listen and a teardown
  /// let finish.
  Future<void>? _handingOver;

  StreamSubscription<VoiceTranscriptEvent>? _words;
  StreamSubscription<int>? _loudness;
  var _emptyRestarts = 0;
  Timer? _restart;

  /// Whether a listen may stay open under a reply: the one open, or the next.
  bool get canListenUnderReply => switch (_capture) {
    _Capture.listening || _Capture.bargeIn => _input.isUsingNativeLocalStt,
    _ => _input.willUseNativeLocalStt,
  };

  /// Grows each time the wish asks for another capture.
  int get changes => _changes;

  bool get isKeptAlive => _capture == _Capture.keptAlive;

  bool get isListening =>
      _capture == _Capture.listening || _capture == _Capture.bargeIn;

  /// Looks at the wish again. Whoever changes what [microphoneFor] reads calls
  /// this; the future completes once the capture agrees.
  Future<void> look() {
    if (_over) return Future<void>.value();
    _readWish();
    final settling = _settling;
    if (settling != null) return settling.future;
    final next = _settling = Completer<void>();
    unawaited(_settle());
    return next.future;
  }

  /// A turn's words are on their way. Completes once its audio mode is set
  /// and what must keep the call alive does.
  Future<void> beginTurn() {
    if (_over) return Future<void>.value();
    _modeDue = true;
    final ready = _turnReady ??= Completer<void>();
    unawaited(look());
    return ready.future;
  }

  /// The call is over. Nothing here starts or reports anything any more; the
  /// caller stops the input and the wait capture once this completes.
  Future<void> close() async {
    _over = true;
    _change();
    final handingOver = _handingOver;
    _completeTurn();
    final cancelled = _cancelWords();
    try {
      await handingOver;
    } catch (_) {}
    try {
      await cancelled;
    } catch (_) {}
  }

  void _readWish() {
    final wish = _call.wish;
    final before = _wish;
    _wish = wish;
    if (!before._sameCapture(wish)) _change();
  }

  void _change() {
    ++_changes;
    _restart?.cancel();
    _restart = null;
    if (_opening) {
      _opening = false;
      _cutOff = true;
      _capture = _Capture.ended;
    }
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }

  Future<void> _settle() async {
    while (!_over) {
      _readWish();
      if (_turnIsReady) _completeTurn();
      final step = _nextStep();
      if (step == null) break;
      final changes = _changes;
      final changed = _changed.future;
      try {
        final taken = step(changes);
        // The speech relies on the mode, so that one is waited for.
        await (step == _setMode ? taken : Future.any([taken, changed]));
      } catch (error, stackTrace) {
        if (changes != _changes) continue;
        final wish = _wish;
        _capture = _Capture.ended;
        _cutOff = _opening;
        _opening = false;
        await _call.failed(error, stackTrace);
        if (_over) break;
        _readWish();
        // The call has nothing else to try.
        if (_wish == wish) break;
      }
    }
    _completeTurn();
    final settling = _settling;
    _settling = null;
    settling?.complete();
  }

  bool get _turnIsReady =>
      !_modeDue &&
      (_wish != MicrophoneWish.keepAlive || _capture == _Capture.keptAlive);

  void _completeTurn() {
    _turnReady?.complete();
    _turnReady = null;
  }

  Future<void> Function(int changes)? _nextStep() {
    if (_cutOff) return _stop;
    if (_wish == MicrophoneWish.closed && _capture != _Capture.closed) {
      return _stop;
    }
    final open = isListening;
    if (_wish == MicrophoneWish.keepAlive &&
        (open || _capture == _Capture.ended)) {
      return _handOver;
    }
    // After the hand-over, which says what the mode depends on, and before
    // anything new is captured or said.
    if (_modeDue) return _setMode;
    switch (_wish) {
      case MicrophoneWish.closed:
        return null;
      case MicrophoneWish.keepAlive:
        return _capture == _Capture.keptAlive ? null : _keepAlive;
      case MicrophoneWish.bargeIn:
        if (!open) return _restart == null ? _open : null;
        _capture = _Capture.bargeIn;
        return null;
      case MicrophoneWish.listening:
        if (!open) return _restart == null ? _open : null;
        return _capture == _Capture.listening ? null : _listenOn;
    }
  }

  Future<void> _stop(int changes) async {
    _cutOff = false;
    _capture = _Capture.closed;
    final waiting = _waiting;
    _waiting = false;
    // Neither waits for the other, and neither can fail a call.
    await Future.wait([
      _quietly('stop-listening', () async {
        await _cancelWords();
        await _input.stopListening();
      }),
      if (waiting) _quietly('stop-waiting', _endWait),
    ]);
  }

  Future<void> _handOver(int changes) async {
    _capture = _Capture.ended;
    await _cancelWords();
    if (changes != _changes) return;
    final handing = _input.prepareResponseWaitHandoff();
    final done = _handingOver = handing.then<void>((_) {});
    // Read by [close] only; the step itself reports its failure.
    done.ignore();
    final bool held;
    try {
      held = await handing;
    } finally {
      if (identical(_handingOver, done)) _handingOver = null;
    }
    if (changes != _changes) return;
    _capture = held ? _Capture.keptAlive : _Capture.handedOver;
  }

  Future<void> _setMode(int changes) async {
    _modeDue = false;
    // Voice chat's processing plays replies far quieter than spoken audio
    // (#912), so iOS keeps it only while something still listens: Barge In,
    // or a server recorder held through the reply, which `record` does not
    // restart after a mode change. The native wait capture does restart.
    if (_isIOS &&
        (_wish == MicrophoneWish.bargeIn || _capture == _Capture.keptAlive)) {
      await _audio?.configureForBargeInSpeaking();
    } else {
      await _audio?.configureForSpeaking();
    }
  }

  Future<void> _keepAlive(int changes) async {
    // Until it has started, there may be something to end.
    _waiting = true;
    _capture = _Capture.handedOver;
    await _audio?.beginResponseWaitCapture(callKitCallId: _callKitCallId());
    if (changes == _changes) _capture = _Capture.keptAlive;
  }

  Future<void> _open(int changes) async {
    bool stale() => changes != _changes;
    // One left behind still closes what the input has open as it ends.
    if (_handingOver case final handingOver?) {
      await _quietly('hand-over', () => handingOver);
      if (stale()) return;
    }
    _opening = true;
    // The on-device recognizer takes the wait's capture over as it starts;
    // the server's recorder needs it gone.
    final takesOver = _input.willUseNativeLocalStt;
    if (_waiting && !takesOver) {
      _waiting = false;
      await _endWait();
      if (stale()) return;
    }
    // A held recorder goes on into the listen.
    if (!_input.isHoldingServerRecorderForResponse) {
      await _quietly('stop-listening', _input.stopListening);
      if (stale()) return;
    }
    await _audio?.configureForListening();
    if (stale()) return;
    _call.listening();
    final stream = await _input.beginListeningEvents(
      iosAudioSessionManagedExternally: _audioSessionManagedExternally(),
    );
    if (stale()) return;

    // What comes before the listen counts is kept until it does.
    final early = <VoiceTranscriptEvent>[];
    (Object, StackTrace)? earlyError;
    var earlyEnd = false;
    var counts = false;
    late final StreamSubscription<VoiceTranscriptEvent> words;
    words = _words = stream.listen(
      (event) => counts ? _call.heard(event) : early.add(event),
      onError: (Object error, StackTrace stackTrace) {
        if (counts) {
          _listenFailed(words, error, stackTrace);
        } else {
          earlyError ??= (error, stackTrace);
        }
      },
      onDone: () => counts ? _listenEnded(words) : earlyEnd = true,
    );
    if (_waiting) {
      _waiting = false;
      await _endWait();
      if (stale()) return;
    }
    await _loudness?.cancel();
    if (stale()) return;
    _loudness = _input.intensityStream.listen(_call.loudness);
    if (earlyError case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    final first = beforeFirstWords;
    beforeFirstWords = null;
    first?.call();
    if (stale()) return;
    _opening = false;
    _capture = _wish == MicrophoneWish.bargeIn
        ? _Capture.bargeIn
        : _Capture.listening;
    counts = true;
    for (final event in early) {
      if (stale()) return;
      _call.heard(event);
    }
    if (earlyEnd && !stale()) _listenEnded(words);
  }

  /// A listen opened under a reply goes on after it.
  Future<void> _listenOn(int changes) async {
    await _audio?.configureForListening();
    if (changes != _changes || !isListening) return;
    _capture = _Capture.listening;
    // A reply's empty listens are not held against the one after it.
    _emptyRestarts = 0;
    _call.listening();
  }

  void _listenEnded(StreamSubscription<VoiceTranscriptEvent> words) {
    if (_over || !identical(words, _words)) return;
    _words = null;
    _capture = _Capture.ended;
    if (_call.ended()) {
      _emptyRestarts = 0;
    } else if (++_emptyRestarts > _maxEmptyRestarts) {
      _emptyRestarts = 0;
      unawaited(_call.heardNothing());
    } else {
      final delay = _emptyRestartDelay * (1 << (_emptyRestarts - 1));
      _restart = Timer(
        delay < _longestRestartDelay ? delay : _longestRestartDelay,
        () {
          _restart = null;
          unawaited(look());
        },
      );
    }
    unawaited(look());
  }

  void _listenFailed(
    StreamSubscription<VoiceTranscriptEvent> words,
    Object error,
    StackTrace stackTrace,
  ) {
    if (_over || !identical(words, _words)) return;
    unawaited(_cancelWords());
    _capture = _Capture.ended;
    _readWish();
    if (!_wish._open) return;
    unawaited(_call.failed(error, stackTrace).then((_) => look()));
  }

  Future<void> _cancelWords() async {
    final words = _words;
    final loudness = _loudness;
    _words = null;
    _loudness = null;
    await Future.wait([?words?.cancel(), ?loudness?.cancel()]);
  }

  Future<void> _endWait() async => _audio?.endResponseWaitCapture();

  Future<void> _quietly(String what, Future<void> Function() step) async {
    try {
      await step();
    } catch (error) {
      DebugLogger.warning(
        '$what-failed',
        scope: 'chat/voice_mode',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}
