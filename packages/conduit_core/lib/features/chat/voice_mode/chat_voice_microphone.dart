/// The microphone of one Standard voice call.
///
/// [microphoneFor] says what it should be, from what the person asked for and
/// what the call is doing. [ChatVoiceMicrophone] makes it so, and nothing
/// else in a call starts or stops a capture.
library;

import 'dart:async';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/voice/voice_session.dart';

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

/// What of the system can hold a call's audio: a phone call that put this one
/// on hold, or an interruption (Siri, an alarm).
enum SystemHold { call, interruption }

/// What the microphone and the speech go by, in one place so that no change can
/// miss them: each wakes [onChange], once the code making it is through, so that it
/// is never seen halfway.
final class MicrophoneFacts {
  MicrophoneFacts(this.onChange);

  final void Function() onChange;
  var _waking = false;

  void _changed() {
    if (_waking) return;
    _waking = true;
    scheduleMicrotask(() {
      _waking = false;
      onChange();
    });
  }

  var _pausedByPerson = false;
  final _holds = <SystemHold>{};
  var _realtime = false;
  var _takenBack = false;
  var _muted = false;
  var _awaitingReply = false;
  var _doing = ChatVoiceModePhase.starting;
  var _bargeInFailed = false;
  var _turn = 0;
  var _returns = 0;
  var _pauses = 0;
  var _over = false;

  /// Paused by the person, or by the system until it gives the audio back.
  bool get paused => _pausedByPerson || _holds.isNotEmpty;

  bool get pausedByPerson => _pausedByPerson;

  /// Whether the system holds the call's audio, taken back or not.
  bool get systemHolds => _holds.isNotEmpty;

  /// Whether a Realtime call should have its audio: the system does not hold
  /// it, or the person took it back during this hold.
  bool get audioWanted => _holds.isEmpty || _takenBack;

  /// Whether the person brings a Realtime call back, once it has its audio.
  bool get takenBack => _takenBack;

  bool get over => _over;

  /// Whether a reply may be heard.
  bool get maySpeak => !paused && !_over;

  /// Whether a reply is under way or being asked for.
  bool get replying => _awaitingReply || _doing == ChatVoiceModePhase.sending;

  /// The stretch of listening the call is in: another turn, a reply that
  /// begins or ends, and the way back from a pause or a mute each begin one.
  Object get period => (_turn, replying, _returns);

  /// Grows with each pause, the person's or the system's.
  int get pauses => _pauses;

  bool get muted => _muted;
  bool get awaitingReply => _awaitingReply;
  ChatVoiceModePhase get doing => _doing;
  bool get bargeInFailed => _bargeInFailed;
  int get turn => _turn;

  set awaitingReply(bool value) {
    _awaitingReply = value;
    _changed();
  }

  set doing(ChatVoiceModePhase value) {
    _doing = value;
    _changed();
  }

  /// Whether listening for Barge In failed under this reply.
  set bargeInFailed(bool value) {
    _bargeInFailed = value;
    _changed();
  }

  /// The call is over, from the moment somebody hangs up.
  void hangUp() {
    _over = true;
    _changed();
  }

  void pause() {
    _pausedByPerson = true;
    _pauses++;
    _changed();
  }

  void mute() {
    _muted = true;
    _changed();
  }

  void hold(SystemHold hold) {
    _holds.add(hold);
    _pauses++;
    _takenBack = false;
    _changed();
  }

  /// The call is a Realtime one, from before it has its voice.
  void startsRealtime() => _realtime = true;

  /// The system gives the audio back. A Standard call taken off hold is back
  /// whole, whatever else was never said to be over. Of a Realtime one only
  /// [hold] is over: audio that does not open ends the call, so none is tried
  /// while something else may still have it.
  void giveBack(SystemHold hold) {
    final wasPaused = paused;
    if (hold == SystemHold.call && !_realtime) {
      _holds.clear();
    } else {
      _holds.remove(hold);
    }
    if (wasPaused && !paused) _returns++;
    _changed();
  }

  /// The person brings a Realtime call back: [comeBack] once it has its
  /// audio. A later hold, pause or mute counts over it.
  void takeBack() {
    _takenBack = true;
    _changed();
  }

  void dropTakeBack() {
    _takenBack = false;
    _changed();
  }

  /// The audio did not open. Whether the call is the system's again.
  bool leaveToSystem() {
    if (!_takenBack || _holds.isEmpty) return false;
    dropTakeBack();
    return true;
  }

  /// The person brings the call back, from the system too: iOS does not
  /// promise to say that an interruption is over.
  void comeBack() {
    _pausedByPerson = false;
    _holds.clear();
    _takenBack = false;
    _muted = false;
    _returns++;
    _changed();
  }

  void nextTurn() {
    _turn++;
    _bargeInFailed = false;
    _changed();
  }

  void reset() {
    _pausedByPerson = false;
    _holds.clear();
    _takenBack = false;
    _muted = false;
    _awaitingReply = false;
    _doing = ChatVoiceModePhase.starting;
    _bargeInFailed = false;
    _over = false;
    _realtime = false;
  }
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

  /// Changes when a new stretch of listening begins: listens that end with
  /// nothing said are counted within one.
  Object get period;

  /// A listen is about to open, or one opened under a reply goes on after it.
  void listening();

  void heard(VoiceTranscriptEvent event);

  /// Whether the microphone closes for a mute alone, so that what is being
  /// said still counts.
  bool get keepsLastWords;

  /// What was said before the mute, once it is recognized.
  void saidLast(Future<String> words);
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
/// Closing waits for nothing: once the wish is closed, the capture is stopped
/// next, whatever step is slow, stuck or failing.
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
  var _running = false;
  Completer<void>? _settling;
  var _over = false;
  Future<void>? _closing;
  Object? _period;

  /// Whether a wait capture was asked for and not ended yet.
  var _waiting = false;

  /// Whether a listen was cut off while it opened: the input is stopped
  /// before anything else.
  var _opening = false;
  var _cutOff = false;

  /// Whether the listen opened under a reply is to go on, the reply over: it
  /// does once its audio mode is set, and what it hears already counts.
  var _goesOn = false;

  /// Whether the turn just begun still needs its audio mode, until setting it
  /// has succeeded; and the change it failed at while the call was paused,
  /// which does not try again.
  var _modeDue = false;
  int? _modeFailedAt;
  Completer<void>? _turnReady;

  /// Why the wait capture died before its start was reported.
  Object? _diedStarting;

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

  bool get isListening =>
      _capture == _Capture.listening || _capture == _Capture.bargeIn;

  /// Looks at the wish again. Whoever changes what [microphoneFor] reads calls
  /// this; the future completes once the capture agrees.
  Future<void> look() {
    if (_over) return Future<void>.value();
    _readWish();
    if (!_running) {
      _running = true;
      final settling = _settling = Completer<void>();
      unawaited(_settle());
      return settling.future;
    }
    // Only a turn's audio mode is still on its way.
    if (_settling == null && _captureStep() == null) {
      return Future<void>.value();
    }
    return (_settling ??= Completer<void>()).future;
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

  /// The wait capture died, or the recorder held for it. Before its start was
  /// reported, that start has failed.
  void died(Object error) {
    if (_over) return;
    _readWish();
    if (_wish != MicrophoneWish.keepAlive) return;
    if (_capture == _Capture.keptAlive) {
      unawaited(_call.failed(error, StackTrace.current));
    } else if (_waiting) {
      _diedStarting = error;
    }
  }

  /// The call is over: the capture stops now, and nothing here starts or
  /// reports anything any more. Completes once a hand-over still under way
  /// has ended too; what it left behind is the caller's to stop.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final waiting = _waiting;
    final handingOver = _handingOver;
    _over = true;
    _waiting = false;
    _change();
    await Future.wait([
      _quietly('cancel-words', _cancelWords),
      _quietly('stop-listening', _input.stopListening),
      if (waiting) _quietly('stop-waiting', _endWait),
      if (handingOver != null) _quietly('hand-over', () => handingOver),
    ]);
  }

  void _readWish() {
    final wish = _call.wish;
    final before = _wish;
    _wish = wish;
    if (!before._sameCapture(wish)) _change();
    final period = _call.period;
    if (period == _period) return;
    _period = period;
    _emptyRestarts = 0;
    _restart?.cancel();
    _restart = null;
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
      final captureStep = _captureStep();
      if (captureStep == null) _completeSettling();
      if (_turnIsReady) _completeTurn();
      final step = _nextStep(captureStep);
      if (step == null) break;
      final changes = _changes;
      final changed = _changed.future;
      try {
        await Future.any([step(changes), changed]);
      } catch (error, stackTrace) {
        if (changes != _changes) continue;
        if (step == _setMode && _wish == MicrophoneWish.closed) {
          _modeFailedAt = changes;
          continue;
        }
        final wish = _wish;
        if (step != _setMode) _capture = _Capture.ended;
        _cutOff = _opening;
        _opening = false;
        await _call.failed(error, stackTrace);
        if (_over) break;
        _readWish();
        // The call has nothing else to try.
        if (_wish == wish) break;
      }
    }
    _running = false;
    _completeTurn();
    _completeSettling();
  }

  void _completeSettling() {
    _settling?.complete();
    _settling = null;
  }

  bool get _modeCanWait =>
      _wish == MicrophoneWish.closed && _modeFailedAt == _changes;

  bool get _turnIsReady =>
      (!_modeDue || _modeCanWait) &&
      (_wish != MicrophoneWish.keepAlive || _capture == _Capture.keptAlive);

  void _completeTurn() {
    _turnReady?.complete();
    _turnReady = null;
  }

  Future<void> Function(int changes)? _nextStep(
    Future<void> Function(int changes)? captureStep,
  ) {
    // After what is open is stopped or handed over, which says what the mode
    // depends on, and before anything new is captured.
    final starts =
        captureStep == null ||
        captureStep == _keepAlive ||
        captureStep == _open ||
        captureStep == _listenOn;
    return _modeDue && !_modeCanWait && starts ? _setMode : captureStep;
  }

  /// What brings the capture to the wish, or null when it is there.
  Future<void> Function(int changes)? _captureStep() {
    if (_cutOff) return _stop;
    final open = isListening;
    switch (_wish) {
      case MicrophoneWish.closed:
        if (_capture == _Capture.closed) return null;
        final listens =
            _capture == _Capture.listening ||
            _capture == _Capture.bargeIn && _goesOn;
        return listens && _call.keepsLastWords ? _finish : _stop;
      case MicrophoneWish.keepAlive:
        if (open || _capture == _Capture.ended) return _handOver;
        return _capture == _Capture.keptAlive ? null : _keepAlive;
      case MicrophoneWish.bargeIn:
        if (!open) return _restart == null ? _open : null;
        _capture = _Capture.bargeIn;
        _goesOn = false;
        return null;
      case MicrophoneWish.listening:
        if (!open) return _restart == null ? _open : null;
        if (_capture == _Capture.listening) return null;
        _goesOn = true;
        return _listenOn;
    }
  }

  Future<void> _stop(int changes) async {
    _cutOff = false;
    _capture = _Capture.closed;
    final waiting = _waiting;
    _waiting = false;
    // None waits for another, and none can fail a call.
    await Future.wait([
      _quietly('cancel-words', _cancelWords),
      _quietly('stop-listening', _input.stopListening),
      if (waiting) _quietly('stop-waiting', _endWait),
    ]);
  }

  Future<void> _finish(int changes) async {
    _capture = _Capture.closed;
    // Before the words are let go of: the input drops what nobody waits for.
    final last = _input.finishListening();
    _call.saidLast(last.words);
    await Future.wait([
      _quietly('cancel-words', _cancelWords),
      _quietly('finish-listening', () => last.closed),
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
    final turn = _turnReady;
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
    // Left behind, or for a turn before this one, it is set again.
    if (changes == _changes && identical(turn, _turnReady)) _modeDue = false;
  }

  Future<void> _keepAlive(int changes) async {
    // Until it has started, there may be something to end.
    _waiting = true;
    _diedStarting = null;
    _capture = _Capture.handedOver;
    await _audio?.beginResponseWaitCapture(callKitCallId: _callKitCallId());
    if (changes != _changes) return;
    if (_diedStarting case final died?) throw died;
    _capture = _Capture.keptAlive;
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
    final underReply = _wish == MicrophoneWish.bargeIn;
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
    if (_wish == MicrophoneWish.listening) {
      _capture = _Capture.listening;
      // The reply ended while this opened under it.
      if (underReply) _call.listening();
    } else {
      _capture = _Capture.bargeIn;
    }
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
    _call.listening();
  }

  void _listenEnded(StreamSubscription<VoiceTranscriptEvent> words) {
    if (_over || !identical(words, _words)) return;
    _words = null;
    _capture = _Capture.ended;
    _readWish();
    if (_call.ended()) {
      _emptyRestarts = 0;
    } else if (++_emptyRestarts > _maxEmptyRestarts) {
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
