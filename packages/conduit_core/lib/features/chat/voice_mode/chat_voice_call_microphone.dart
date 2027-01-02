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
  /// Why the call pauses after listens in which nothing was said.
  (String, ChatVoiceModeError) get _nothingHeard =>
      switch (_voiceInput?.lastListenFailure) {
        null => ('No speech detected.', ChatVoiceModeError.noSpeech),
        final failure => ('$failure', _errorKindOf(failure)),
      };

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

  /// Whether a pause has thrown [it] away, or anything said or asked for
  /// since, also once its reply is over.
  bool _isStale(_Unsent it) =>
      it.pauses != _facts.pauses || it.turn != _facts.turn || _replying;

  /// What was said before, once all of it is recognized: none of it is left to
  /// go by itself. Empty while some is not, which then goes with the last.
  String _takeUnsent() {
    _unsent.removeWhere(_isStale);
    if (_unsent.any((it) => it.words == null)) return '';
    final words = [
      for (final it in _unsent)
        if (it.words case final text? when text.isNotEmpty) text,
    ].join(' ');
    _unsent.clear();
    return words;
  }

  /// Sends what was said before a mute, once it is recognized. The call stays
  /// muted. What was said before it and is recognized only later goes first, in
  /// the same message.
  Future<void> _sendOnce(_Unsent said, Future<String> coming, int token) async {
    said.coming = true;
    final language = _transcriptLanguage;
    var words = '';
    try {
      words = await coming;
    } catch (error, stackTrace) {
      said.failure = (error, stackTrace);
    }
    if (!_isCurrent(token)) return;
    _unsent.removeWhere(_isStale);
    if (!_unsent.contains(said)) return;
    if (isOnlyFillerSounds(words, language: language)) words = '';
    said.words = [?said.held?.words, words].join(' ').trim();
    if (_unsent.any((it) => it.words == null)) return;

    final all = List.of(_unsent);
    final failure = all.map((it) => it.failure).nonNulls.firstOrNull;
    // The button is held again: they wait for what becomes of that.
    if (_talk != null && failure == null) return;
    words = _takeUnsent();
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

/// From the start of the line said beside a reply, for as long as it can take
/// in any language and a recognizer needs after it.
const _asideEchoWindow = Duration(seconds: 15);

/// The reply, heard by the microphone.
extension _Echo on ChatVoiceModeController {
  /// Whether [heard] is the reply coming back through the microphone.
  ///
  /// Where the platform cancels no echo (Android before 13 listens through
  /// the recognizer's own microphone), a reply on the loudspeaker is heard
  /// and transcribed.
  bool _isEchoOfSpeech(_FinalTranscript heard) {
    final index = _activeAssistantSpeechChunkIndex;
    final chunks = _assistantSpeechChunks;
    final played = [
      if (index >= 0 && index < chunks.length) ...chunks.take(index + 1),
    ];
    return _isEchoOf(_asPlayed(played), heard, playing: true);
  }

  /// The line beside the reply begins to play, or goes on after a pause.
  void _noteAside() => _asidePlayed = (
    words: _speech?.aside ?? '',
    after: _activeAssistantSpeechChunkIndex,
    at: clock.now(),
  );

  /// [chunks] of the reply, with the line said beside it where it was said.
  List<String> _asPlayed(List<String> chunks) => switch (_asidePlayed) {
    null => chunks,
    (:final words, :final after, at: _) => [
      ...chunks.take(after + 1),
      words,
      ...chunks.skip(after + 1),
    ],
  };

  bool _isEchoOf(
    List<String> played,
    _FinalTranscript heard, {
    required bool playing,
  }) {
    bool echoes(List<String> spoken) =>
        spoken.isNotEmpty &&
        isReplyEcho(
          heard.text,
          spoken,
          playing: playing,
          stillCaption: heard.stillCaption,
        );
    final aside = _asidePlayed;
    if (aside == null ||
        !played.reversed.take(2).contains(aside.words)) {
      return echoes(played);
    }
    // With nothing said after it, there is no telling when it ended.
    if (played.last == aside.words &&
        !clock.now().isBefore(aside.at.add(_asideEchoWindow))) {
      return echoes(played.sublist(0, played.length - 1));
    }
    // One chunk, of several sentences: a recognizer may end each.
    return echoes(played) ||
        aside.words
            .split(RegExp(r'(?<=[.!?。！？])'))
            .any((sentence) => echoes([sentence]));
  }

  /// Whether [heard] is the end of the reply that just played. A recognizer
  /// that listened through it finalizes its last sentence only after the
  /// silence that follows, once playback has ended.
  bool _isEchoOfFinishedReply(_FinalTranscript heard) {
    final window = heard.stillCaption
        ? ChatVoiceModeController._stillCaptionEchoWindow
        : ChatVoiceModeController._finishedReplyEchoWindow;
    final finishedAt = _finishedReplyAt;
    if (finishedAt == null ||
        !clock.now().isBefore(finishedAt.add(window))) {
      return false;
    }
    return _isEchoOf(
      _finishedReplyChunks,
      heard,
      playing: false,
    );
  }
}

extension _Over on ChatVoiceModeSnapshot {
  /// Whether End Call has nothing to wait for: no call runs yet, or any more.
  bool get closesAtOnce =>
      phase == ChatVoiceModePhase.starting || phase == ChatVoiceModePhase.error;

  /// Nothing of the call is left on screen.
  ChatVoiceModeSnapshot get over => copyWith(
    phase: ChatVoiceModePhase.ended,
    transcript: '',
    assistantPreview: '',
    clearSpokenResponse: true,
    intensity: 0,
    elapsed: Duration.zero,
    clearStartedAt: true,
    clearActiveCallId: true,
    isMuted: false,
    isSpeakerphoneEnabled: false,
  );
}
