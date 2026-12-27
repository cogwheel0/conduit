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

/// Words said before a mute, still being recognized or waiting for others that
/// are.
final class _Unsent {
  _Unsent(this.held, this.pauses, this.turn);

  /// The hold they end, when it was one.
  final _Talk? held;
  final int pauses;
  final int turn;

  /// Null until they are recognized.
  String? words;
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

  /// Sends what was said before a mute, once it is recognized. The call stays
  /// muted. What was said before it and is recognized only later goes first, in
  /// the same message.
  Future<void> _sendLastWords(Future<String> coming, int token) async {
    final said = _Unsent(_said, _facts.pauses, _facts.turn);
    _said = null;
    _unsent.add(said);
    final language = _transcriptLanguage;
    // A pause throws it away, and so does anything said or asked for since,
    // also once its reply is over.
    bool stale(_Unsent it) =>
        it.pauses != _facts.pauses || it.turn != _facts.turn || _replying;

    var words = '';
    (Object, StackTrace)? failure;
    try {
      words = await coming;
    } catch (error, stackTrace) {
      failure = (error, stackTrace);
    }
    if (!_isCurrent(token)) return;
    _unsent.removeWhere(stale);
    if (!_unsent.contains(said)) return;
    if (isOnlyFillerSounds(words, language: language)) words = '';
    said.words = [?said.held?.words, words].join(' ').trim();
    if (failure == null && _unsent.any((it) => it.words == null)) return;

    // After a failure the call ends: what is known by then still goes.
    final all = List.of(_unsent);
    _unsent.clear();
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
    if (failure case (final error, final stackTrace)?) {
      return _failWith('last-words-failed', error, stackTrace, token);
    }
    if (words.isEmpty && all.any((it) => it.held?.tapped == false)) {
      _tell(ChatVoiceModeNotice.nothingHeard);
    }
  }
}
