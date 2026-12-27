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
  /// muted.
  Future<void> _sendLastWords(Future<String> coming, int token) async {
    final held = _said;
    _said = null;
    final pauses = _facts.pauses;
    final turn = _facts.turn;
    final language = _transcriptLanguage;
    // A pause throws it away, and so does anything said or asked for since,
    // also once its reply is over.
    bool dropped() =>
        !_isCurrent(token) ||
        pauses != _facts.pauses ||
        turn != _facts.turn ||
        _replying;

    String words;
    try {
      words = await coming;
    } catch (error, stackTrace) {
      if (dropped()) return;
      return _failWith('last-words-failed', error, stackTrace, token);
    }
    if (dropped()) return;
    if (isOnlyFillerSounds(words, language: language)) words = '';
    if (held != null) words = '${held.words} $words'.trim();
    if (_talk case final talk?) {
      // The button is held again: it goes with that.
      if (words.trim().isNotEmpty) talk.before.add(words.trim());
      return;
    }
    if (words.trim().isEmpty) {
      if (held != null && !held.tapped) {
        _tell(ChatVoiceModeNotice.nothingHeard);
      }
      return;
    }
    await _handleFinalTranscript((
      text: words,
      stillCaption: false,
      beforeMute: true,
    ), token);
  }
}
