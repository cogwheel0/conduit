part of 'chat_voice_mode_controller.dart';

/// One hold of the microphone button. What the recognizer finishes meanwhile is
/// collected here: a pause in speaking ends no message while the button is held.
final class _Talk {
  /// Whether the microphone was open before the touch.
  late final bool wasOpen;

  final pieces = <String>[];
  Timer? timer;

  /// Whether the touch was a tap, which need not have heard anything.
  bool tapped = false;

  String get words => pieces.join(' ');
}

/// Hold to Talk in a Standard call. A Realtime call has none: a mute there
/// throws away what is being said.
extension _HoldToTalk on ChatVoiceModeController {
  Future<void> _beginTalking() => _enqueueThenMicrophone(() async {
    if (!_callState.isActive || _realtime != null || _talk != null) return;
    final talk = _talk = _Talk()..wasOpen = !_muted && !_paused;
    _showHeld(true);
    if (_replying) {
      talk.timer = Timer(
        holdToTalkTap,
        () => _inBackground(
          _enqueueThenMicrophone(() async {
            if (!identical(talk, _talk) || _callState.waitsInChat) return;
            await _interruptAssistantForBargeIn(_token);
            if (identical(talk, _talk)) _openFor(talk);
          }),
          'hold-to-talk',
        ),
      );
    } else {
      _openFor(talk);
    }
  });

  void _openFor(_Talk talk) {
    _voiceInput?.listensThroughPauses = true;
    if (!talk.wasOpen) _carryOn();
    talk.timer = Timer(
      longestHoldToTalk,
      () => _inBackground(
        _enqueueThenMicrophone(() async {
          if (!identical(talk, _talk)) return;
          _setMuted(true);
          _tell(ChatVoiceModeNotice.holdTooLong);
        }),
        'longest-hold',
      ),
    );
  }

  Future<void> _endTalking(HoldToTalkEnd end) =>
      _enqueueThenMicrophone(() async {
        final talk = _talk;
        if (talk == null) return;
        switch (end) {
          case HoldToTalkEnd.tap when talk.wasOpen:
            talk.tapped = true;
            _setMuted(true);
          case HoldToTalkEnd.send:
            _setMuted(true);
            // Let go before the reply gave way: the call was muted all along.
            if (identical(talk, _talk)) _leaveTalk();
          case HoldToTalkEnd.tap:
          case HoldToTalkEnd.undo when talk.wasOpen:
            _leaveTalk();
            if (!talk.wasOpen) _setMuted(false);
            final words = [_takeUnsent(), talk.words];
            _sendWords(words.join(' ').trim(), beforeMute: false);
          case HoldToTalkEnd.undo:
          case HoldToTalkEnd.discard:
            _leaveTalk();
            _dropsLastWords = true;
            _forgetWords();
            _setMuted(true);
            _sendWords(_takeUnsent(), beforeMute: true);
        }
      });

  void _sendWords(String words, {required bool beforeMute}) => _inBackground(
    _handleFinalTranscript((
      text: words,
      stillCaption: false,
      beforeMute: beforeMute,
    ), _token),
    'held-words',
  );

  _Talk? _leaveTalk() {
    final talk = _talk;
    _talk = null;
    talk?.timer?.cancel();
    _voiceInput?.listensThroughPauses = false;
    if (talk != null && !_disposed) _showHeld(false);
    return talk;
  }

  /// The call is over: neither a hold nor what one has still to send is left.
  void _forgetTalks() {
    _leaveTalk();
    _unsent.clear();
  }

  /// The call is muted: what the hold has heard goes with the last words the
  /// microphone has as it closes, or alone when it has none.
  void _sendHeld() {
    final talk = _leaveTalk();
    final microphone = _microphone;
    if (talk == null || microphone == null) return;
    final said = _addUnsent(talk);
    final token = _token;
    _inBackground(
      microphone.look().then<void>((_) async {
        if (!said.coming) await _sendOnce(said, Future.value(''), token);
      }),
      'held-words',
    );
  }

  /// A pause is about to begin. What holds let go of before have said goes
  /// first, and its reply waits; only what is still being recognized does not.
  void _sendBeforePause() {
    for (final it in _unsent) {
      it.words ??= it.held?.words;
    }
    _unsent.removeWhere((it) => it.words == null);
    _sendWords(_takeUnsent(), beforeMute: true);
  }

  /// A pause throws the hold away. The call rests muted once it is over.
  void _dropHeld() {
    if (_leaveTalk() == null) return;
    _forgetWords();
    _facts.mute();
  }

  /// Whether [heard] is collected by a hold rather than sent.
  bool _collects(_FinalTranscript heard) {
    final talk = _talk;
    if (talk == null || heard.beforeMute) return false;
    talk.pieces.add(heard.text);
    _currentTranscript = '';
    return true;
  }

  /// What the hold has heard so far, and [text] after it.
  String _heldWith(String text) => [
    if (_talk case final talk? when talk.pieces.isNotEmpty) ...talk.pieces,
    if (text.isNotEmpty) text,
  ].join(' ');
}
