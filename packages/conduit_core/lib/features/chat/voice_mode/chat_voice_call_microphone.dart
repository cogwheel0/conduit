part of 'chat_voice_mode_controller.dart';

/// A turn the recognizer, or its standing caption, ended.
typedef _FinalTranscript = ({String text, bool stillCaption, bool beforeMute});

/// What the microphone of the call begun as [_token] asks and tells the
/// controller; nothing once another call or none is under way.
final class _MicrophoneCall implements MicrophoneCall {
  const _MicrophoneCall(this._controller, this._token);

  final ChatVoiceModeController _controller;
  final int _token;

  bool get _current => _controller._isCurrent(_token);

  @override
  MicrophoneWish get wish =>
      _current ? _controller._microphoneWish : MicrophoneWish.closed;

  @override
  Object get period => _controller._facts.period;

  @override
  void listening() {
    if (_current) _controller._listening();
  }

  @override
  void heard(VoiceTranscriptEvent event) =>
      _controller._handleTranscriptEvent(event, _token);

  @override
  bool get keepsLastWords =>
      _current &&
      _controller._muted &&
      !_controller._paused &&
      !_controller._replying &&
      !_controller._dropsLastWords;

  @override
  void saidLast(Future<String> words) {
    if (!_current) return;
    _controller._inBackground(
      _controller._sendLastWords(words, _token),
      'last-words',
    );
  }

  @override
  void loudness(int intensity) {
    if (_current) _controller._showLoudness(intensity);
  }

  @override
  bool ended() => _current && _controller._listenEnded(_token);

  @override
  Future<void> heardNothing() async {
    if (_current) await _controller._heardNothing();
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async {
    if (!_current) return;
    await _controller._microphoneFailed(error, stackTrace, _token);
  }
}

/// Words said before a mute, from the mute on: the microphone still closes, or
/// they are being recognized, or wait for others that are.
final class _Unsent {
  _Unsent(this.held, MicrophoneFacts facts)
    : period = facts.period,
      pauses = facts.pauses,
      turn = facts.turn;

  /// The hold they end, when it was one.
  final _Talk? held;
  final Object period;
  final int pauses;
  final int turn;

  /// Whether the microphone has closed: its last words are on their way, or it
  /// had none.
  bool coming = false;

  /// Null until they are recognized, or can't be ([failure]).
  String? words;
  (Object, StackTrace)? failure;
}

extension _LastWords on ChatVoiceModeController {
  void _enqueuePendingFinalTranscript(_FinalTranscript pending) {
    if (pending.text == _lastSubmittedTranscript ||
        (_pendingFinalTranscripts.isNotEmpty &&
            _pendingFinalTranscripts.last.text == pending.text)) {
      return;
    }
    _pendingFinalTranscripts.addLast(pending);
  }

  _FinalTranscript? _takePendingFinalTranscript() {
    while (_pendingFinalTranscripts.isNotEmpty) {
      final pending = _pendingFinalTranscripts.removeFirst();
      if (pending.text != _lastSubmittedTranscript) return pending;
    }
    return null;
  }

  _Unsent _addUnsent(_Talk? held) {
    final said = _Unsent(held, _facts);
    _unsent.add(said);
    return said;
  }

  /// The microphone closed for a mute, with words [coming]: they end the hold
  /// that this mute ended, when it was one.
  Future<void> _sendLastWords(Future<String> coming, int token) {
    final held = _unsent.where(
      (it) => !it.coming && it.period == _facts.period,
    );
    return _sendOnce(held.firstOrNull ?? _addUnsent(null), coming, token);
  }

  /// Sends what was said before a mute, once it is recognized. The call stays
  /// muted. What was said before it and is recognized only later goes first, in
  /// the same message.
  Future<void> _sendOnce(_Unsent said, Future<String> coming, int token) async {
    said.coming = true;
    final language = _transcriptLanguage;
    // A pause throws it away, and so does anything said or asked for since,
    // also once its reply is over.
    bool stale(_Unsent it) =>
        it.pauses != _facts.pauses || it.turn != _facts.turn || _replying;

    var words = '';
    try {
      words = await coming;
    } catch (error, stackTrace) {
      said.failure = (error, stackTrace);
    }
    if (!_isCurrent(token)) return;
    _unsent.removeWhere(stale);
    if (!_unsent.contains(said)) return;
    if (isOnlyFillerSounds(words, language: language)) words = '';
    said.words = [?said.held?.words, words].join(' ').trim();
    if (_unsent.any((it) => it.words == null)) return;

    final all = List.of(_unsent);
    _unsent.clear();
    final failure = all.map((it) => it.failure).nonNulls.firstOrNull;
    words = [
      for (final it in all)
        if (it.words case final text? when text.isNotEmpty) text,
    ].join(' ');
    if (_talk case final talk? when failure == null) {
      // The button is held again: it goes with that.
      if (words.isNotEmpty) talk.before.add(words);
      return;
    }
    if (words.isNotEmpty) {
      await _handleFinalTranscript((
        text: words,
        stillCaption: false,
        beforeMute: true,
      ), token);
    }
    // The call ends with it, whatever the others brought.
    if (failure case (final error, final stackTrace)?) {
      return _failWith('last-words-failed', error, stackTrace, token);
    }
    if (words.isEmpty && all.any((it) => it.held?.tapped == false)) {
      _tell(ChatVoiceModeNotice.nothingHeard);
    }
  }
}
