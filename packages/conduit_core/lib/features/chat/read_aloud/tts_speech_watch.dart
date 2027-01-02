part of 'tts_manager.dart';

/// Ends the speech of a call that says nothing any more, for which the call
/// would wait for good.
///
/// Only what was given to the voice and is not held counts: a reply still
/// being written, or a sentence the server still prepares, is waited for. It
/// counts its own ticks, which stand still with the app.
final class _SpeechWatch {
  _SpeechWatch(this._manager);

  static const _tick = Duration(seconds: 1);

  /// How many ticks a sentence may take to begin (a voice can come over the
  /// network), and how many one under way may say nothing before its engine
  /// is asked.
  static const _toBegin = 10;
  static const _quiet = 5;

  final TtsManager _manager;
  Timer? _timer;

  /// Whether the call holds its reply.
  bool held = false;
  bool _begun = false;
  int _signs = 0;
  Object? _last;
  int _ticks = 0;

  void begin() {
    end();
    _timer = Timer.periodic(_tick, (_) => unawaited(_look()));
  }

  void end() {
    _timer?.cancel();
    _timer = null;
    held = _begun = false;
    _last = null;
    _ticks = 0;
  }

  /// A sentence was given to the device's engine.
  void asked() {
    _begun = false;
    ++_signs;
  }

  /// The engine said something of it.
  void heard() {
    _begun = true;
    ++_signs;
  }

  /// What changes while something is heard; null when nothing should be.
  Object? get _sign {
    final session = _manager._activeSession;
    if (session == null || held) return null;
    if (!session.usesAudioPlayer) {
      return _manager._currentChunkIndex < 0 ||
              _manager._deviceWaitingForStreamingChunk
          ? null
          : _signs;
    }
    if (!_manager._hasBufferedServerChunk(0)) return null;
    final player = _manager._player;
    return switch (player.processingState) {
      // Nothing to play yet, or no more until the server has the next.
      AudioProcessingState.idle || AudioProcessingState.completed => null,
      final state => (state, player.currentIndex, player.reachedPosition),
    };
  }

  Future<void> _look() async {
    final sign = _sign;
    if (sign == null || sign != _last) {
      _last = sign;
      _ticks = 0;
      return;
    }
    final session = _manager._activeSession!;
    final begun = session.usesAudioPlayer || _begun;
    if (++_ticks < (begun ? _quiet : _toBegin)) return;
    _ticks = 0;
    if (begun && !session.usesAudioPlayer) {
      // Not every voice tells of its words.
      bool? speaks;
      try {
        speaks = await _manager._nativeTts.isSpeaking();
      } catch (_) {
        speaks = false;
      }
      if (speaks != false ||
          !_manager._owns(session) ||
          _sign != sign) {
        return;
      }
    }
    _manager._endSilentSpeech(session);
  }
}

extension _SilentSpeech on TtsManager {
  void _endSilentSpeech(TtsPlaybackSession session) {
    DebugLogger.warning(
      'speech-silent',
      scope: 'tts/manager',
      data: {'server': session.useServerTts},
    );
    final generation = _sessionCounter;
    _activeSession = null;
    _resetPlaybackState();
    // Nothing waits for an engine that may not answer.
    final stopped = session.usesAudioPlayer
        ? _onPlaylist(() => _sessionCounter == generation, _player.stop)
        : _nativeTts.stop();
    stopped.ignore();
    _emitEvent(const TtsCancelled(unasked: true));
  }
}

final _wholeSentence = RegExp(r'''[.!?…。！？]["'”’»）)」』]*\s*$''');

extension TtsAside on TtsManager {
  /// Says [text] after what the reply being spoken has so far. It is no part
  /// of the reply, whose chunks count on without it. The reply's last sentence,
  /// held back while it may go on, comes first if it is whole.
  Future<void> sayAside(String text) async {
    final session = _activeSession;
    if (session == null || !_isStreamingSession || _streamingFinalized) return;
    _watch.held = false;
    _streamingFeedSerial = _streamingFeedSerial.then((_) async {
      if (!_owns(session)) return;
      if (_wholeSentence.hasMatch(_streamingText)) {
        await _feedStreamingChunks(session, _streamingText, finalized: true);
      }
      if (!_owns(session)) return;
      _asides.add(session.chunks.length);
      await _appendStreamingChunk(session, text);
    });
    await _streamingFeedSerial;
  }

  /// Where chunk [index] is in the reply; -1 for one that is no part of it.
  int _inReply(int index) => _asides.contains(index)
      ? -1
      : index - _asides.where((aside) => aside < index).length;
}

extension _DeviceVoices on TtsManager {
  List<Map<String, dynamic>> _mergeDeviceVoices(
    List<List<Map<String, dynamic>>> groups,
  ) {
    final merged = <String, Map<String, dynamic>>{};
    for (final group in groups) {
      for (final voice in group) {
        final key = _voiceDedupeKey(voice);
        if (key == null || merged.containsKey(key)) {
          continue;
        }
        merged[key] = voice;
      }
    }
    return merged.values.toList(growable: false);
  }

  String? _voiceDedupeKey(Map<String, dynamic> voice) {
    for (final key in const ['identifier', 'id', 'voiceIdentifier', 'name']) {
      final value = voice[key]?.toString().trim();
      if (value != null && value.isNotEmpty) {
        return value.toLowerCase();
      }
    }
    return null;
  }
}
