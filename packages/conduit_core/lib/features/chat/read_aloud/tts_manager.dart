import 'dart:async';
import 'dart:io' show Directory, File;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/ports/audio_playback_port.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/voice/voice_events.dart';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:conduit_markdown/conduit_markdown.dart' as speech;

import 'device_speech_engine.dart';
import 'tts_config.dart';

export 'package:conduit_core/voice/voice_events.dart'
    show
        TtsCancelled,
        TtsChunkStarted,
        TtsCompleted,
        TtsError,
        TtsEvent,
        TtsPaused,
        TtsResumed,
        TtsStarted,
        TtsWordProgress;

export 'tts_config.dart';

// =============================================================================
// TTS Events live in conduit_core (voice/voice_events.dart), so the core
// voice-mode controller can read them; re-exported above.
// =============================================================================

// =============================================================================
// Playback Session
// =============================================================================

/// Represents a single TTS playback session.
class TtsPlaybackSession {
  TtsPlaybackSession._({
    required this.id,
    required this.chunks,
    required this.useServerTts,
    this.serverSpeech,
    this.seekable = false,
    this.sample,
  });

  /// Unique session identifier.
  final int id;

  /// Text chunks to be spoken.
  final List<String> chunks;

  /// Whether to use server TTS (true) or device TTS (false).
  final bool useServerTts;
  final bool seekable;
  final TtsVoiceSample? sample;
  bool get usesAudioPlayer => useServerTts || seekable;

  /// The server that speaks it, chosen when it started: text is only ever
  /// spoken by the chat it came from.
  final ServerSpeechProvider? serverSpeech;
}

@visibleForTesting
StreamingChunkAdvance advanceStreamingChunksForTesting({
  required List<String> chunks,
  required int fedChunkCount,
  required String spokenText,
  required bool finalized,
}) {
  return advanceStreamingChunks(
    chunks: chunks,
    fedChunkCount: fedChunkCount,
    spokenText: spokenText,
    finalized: finalized,
  );
}

@visibleForTesting
bool isServerTtsPlaybackCompleteForTesting({
  required AudioProcessingState processingState,
  required int currentIndex,
  required int lastChunkIndex,
  required int lastEnqueuedIndex,
}) {
  return _isServerTtsPlaybackComplete(
    processingState: processingState,
    currentIndex: currentIndex,
    lastChunkIndex: lastChunkIndex,
    lastEnqueuedIndex: lastEnqueuedIndex,
  );
}

bool _isServerTtsPlaybackComplete({
  required AudioProcessingState processingState,
  required int currentIndex,
  required int lastChunkIndex,
  required int lastEnqueuedIndex,
}) {
  return processingState == AudioProcessingState.completed &&
      currentIndex >= lastChunkIndex &&
      lastEnqueuedIndex >= lastChunkIndex;
}

// =============================================================================
// TTS Manager
// =============================================================================

/// Single global manager for all TTS operations.
///
/// This manager owns native device TTS and the host audio player, and ensures
/// only one playback session is active at a time. Events are emitted via
/// a stream that consumers can listen to.
class TtsManager {
  static const int _serverPrefetchParallelism = 3;

  /// Device renders asked for ahead of the chunk playing, as server fetches
  /// are: the engine starts the next one as soon as it finishes one.
  static const int _devicePrefetchDepth = 3;
  static const Duration _serverInitialLookaheadTimeout = Duration(
    milliseconds: 220,
  );
  static const String splitOnPunctuation = speechSplitOnPunctuation;
  static const String splitOnParagraphs = speechSplitOnParagraphs;
  static const String splitOnNone = speechSplitOnNone;

  /// A voice's own pace on the rate scale every device bridge takes: Apple's,
  /// where it is the default utterance rate (Android's bridge doubles it).
  static const double _deviceBaseRate = 0.5;

  TtsManager._();
  static final instance = TtsManager._();

  /// Where server speech is kept while it plays: temporary files on the
  /// phone; the daemon serves it to the window at `GET /tts/{job}`.
  static TtsClipStore clipStore = const TemporaryFileClipStore();

  /// Asks the host to keep running while server speech plays (iOS's
  /// background task, Android's foreground service). Best effort.
  static Future<void> Function(String leaseId) beginBackgroundLease = _noLease;

  /// Releases what [beginBackgroundLease] asked for.
  static Future<void> Function(String leaseId) endBackgroundLease = _noLease;

  static Future<void> _noLease(String leaseId) async {}

  bool _ttsInitialized = false;
  Completer<void>? _initCompleter;
  DeviceSpeechEngine _nativeTts = DeviceSpeechEngine.hostFactory();
  StreamSubscription<NativeTtsEvent>? _nativeTtsSub;
  bool _nativeTtsAvailable = false;

  // Server TTS playback goes through the host's audio port.
  final AudioPlaybackPort _player = AudioPlaybackPort.hostFactory();
  bool _playerConfigured = false;
  StreamSubscription<AudioPlaybackState>? _playerStateSub;
  StreamSubscription<int?>? _playerIndexSub;

  /// Flag to suppress spurious TtsPaused events during chunk transitions.
  /// When true, the player is actively switching audio sources and pause
  /// events should not be emitted to listeners.
  bool _isTransitioningChunks = false;

  // The chat backend's speech, for server TTS (null when it has none)
  ServerSpeechProvider? _serverSpeech;

  // Configuration
  TtsConfig _config = const TtsConfig();
  bool _deviceEngineAvailable = false;
  bool _voiceConfigured = false;
  bool _voiceCallActive = false;

  // Session management
  int _sessionCounter = 0;
  TtsPlaybackSession? _activeSession;

  // Device TTS state
  int _currentChunkIndex = -1;

  /// Where in its chunk the text the device engine is saying begins: the
  /// rest of a chunk said again (at a new speed) reports words from there.
  int _deviceWordBase = 0;

  /// The start of the word the device engine said last, in its chunk.
  int _deviceWordStart = 0;

  /// Whether the device engine has begun to say this reading.
  bool _deviceStarted = false;

  /// Whether a live device reading is paused.
  bool _devicePaused = false;

  /// What a paused live device reading says on resuming, when it moved
  /// while paused: the chunk, and where in it.
  ({int index, int from})? _deviceResumeAt;

  // Server TTS state
  final List<_AudioChunk?> _serverAudioBuffer = [];
  final Map<int, Duration> _clipDurations = {};
  Future<void>? _prefetchDone;
  Completer<void>? _bufferProgress;
  bool _playbackRequested = false;
  int _serverCurrentIndex = -1;
  int _serverLastEnqueuedIndex = -1;
  bool _serverWaitingForNext = false;
  bool _serverRecoveringMissingChunk = false;
  String? _serverPlaybackVoice;
  Future<void> _serverPlaylistSerial = Future<void>.value();
  bool _isStreamingSession = false;
  bool _streamingFinalized = false;
  int _streamingFedChunkCount = 0;
  String _streamingSpokenText = '';
  Future<void> _streamingFeedSerial = Future<void>.value();

  /// Feeds queued or running on [_streamingFeedSerial].
  ///
  /// `finishStreaming` marks the response finalized before its own feed reaches
  /// the chain, so finalized alone does not mean every sentence has been
  /// appended. Playback finishing a chunk in that window would otherwise end
  /// the session and the queued feed would drop the rest of the answer.
  ///
  /// Counts feeds of the session playing now. A feed that outlives its session
  /// is left out of both ends, or the next session would wait on it.
  int _streamingFeedsPending = 0;
  bool _deviceWaitingForStreamingChunk = false;
  int _serverLastFetchScheduledIndex = -1;
  final Set<int> _serverFetchingIndices = <int>{};
  final List<File> _serverTempFiles = <File>[];
  final List<(TtsClipStore, Uri)> _storedClips = <(TtsClipStore, Uri)>[];
  String? _serverBackgroundLeaseId;

  // Event stream
  final _eventController = StreamController<TtsEvent>.broadcast();

  // Cached server default voice
  String? _serverDefaultVoice;

  /// Stream of TTS events.
  Stream<TtsEvent> get events => _eventController.stream;

  /// Whether device TTS is available.
  bool get deviceAvailable => _deviceEngineAvailable;

  /// Whether server TTS is available.
  bool get serverAvailable => _serverSpeech?.canSynthesize == true;

  /// Whether the user picks the server voice in Voice settings; see
  /// [ServerSpeechProvider.offersVoiceChoice].
  bool get serverOffersVoiceChoice => _serverSpeech?.offersVoiceChoice == true;

  /// Whether any TTS is available.
  bool get isAvailable => _deviceEngineAvailable || serverAvailable;

  /// Whether a session is currently active.
  bool get isPlaying => _activeSession != null;

  /// Whether the session now playing is the server's speech; null when
  /// nothing plays.
  bool? get activeUsesServer => _activeSession?.useServerTts;

  /// Current configuration.
  TtsConfig get config => _config;

  /// Sets the backend that synthesizes server TTS, or null for none.
  void setServerSpeech(ServerSpeechProvider? speech) {
    _serverSpeech = speech;
  }

  /// Swaps the device engine binding so tests can drive device playback
  /// without a platform channel. Pass null to restore the real engine.
  @visibleForTesting
  Future<void> debugSetNativeTtsService(DeviceSpeechEngine? service) async {
    await _nativeTtsSub?.cancel();
    _nativeTtsSub = null;
    _nativeTts = service ?? DeviceSpeechEngine.hostFactory();
    // The old engine's renders are not the new one's to wait for.
    _renderCancel = null;
    _ttsInitialized = false;
    _initCompleter = null;
    _nativeTtsAvailable = false;
    _deviceEngineAvailable = false;
    _voiceConfigured = false;
  }

  /// Marks playback as belonging to a voice call.
  ///
  /// Device TTS then speaks on the voice-communication stream instead of the
  /// media stream, which is what makes it follow the call route and keep
  /// playing while the app is in the background. Read-aloud outside a call must
  /// stay on the media stream or it lands on the earpiece at call volume.
  void setVoiceCallActive(bool active) {
    _voiceCallActive = active;
  }

  /// Updates the TTS configuration.
  Future<void> updateConfig(TtsConfig config) async {
    final voiceChanged = config.voice != _config.voice;
    final speedChanged = config.speed != _config.speed;
    _config = config;
    if (voiceChanged) {
      _voiceConfigured = false;
    }

    // Audio clips, from the server or rendered by the device, take the
    // speed as they play, so a change reaches the reading under way.
    if (_playerConfigured) {
      await _player.setSpeed(_config.speed);
    }

    // A device reading takes it from the word it has reached, where the
    // engine can say the rest again without ending the reading.
    if (voiceChanged || speedChanged) {
      await _respeakFromCurrentWord();
    }
  }

  /// Whether the reading can move to another chunk: audio clips once they
  /// are queued, a live device reading where its engine can replace what
  /// it is saying. A streaming session (a voice call) cannot.
  bool get canSeekChunks {
    final session = _activeSession;
    if (session == null || _isStreamingSession) return false;
    if (session.usesAudioPlayer) return canSeek;
    return _nativeTts.replacesOnSpeak && _currentChunkIndex >= 0;
  }

  /// The chunk the reading is at, or -1.
  int get currentChunkIndex {
    final session = _activeSession;
    if (session == null) return -1;
    if (session.usesAudioPlayer) {
      return _player.currentIndex ?? _serverCurrentIndex;
    }
    return _deviceResumeAt?.index ?? _currentChunkIndex;
  }

  /// Moves the reading to the start of chunk [index], staying paused when
  /// it is. Returns the chunk it moved to, or null when it cannot move
  /// ([canSeekChunks]).
  Future<int?> seekToChunk(int index) async {
    final session = _activeSession;
    if (session == null || !canSeekChunks || session.chunks.isEmpty) {
      return null;
    }
    final target = index.clamp(0, session.chunks.length - 1);
    if (session.usesAudioPlayer) {
      var start = Duration.zero;
      for (var i = 0; i < target; i++) {
        final duration = _clipDurations[i];
        if (duration == null) return null;
        start += duration;
      }
      final position = await seekTo(start);
      return position == null ? null : target;
    }
    _currentChunkIndex = target;
    if (_devicePaused) {
      // Said on resuming; the reading shows where it now is.
      _deviceResumeAt = (index: target, from: 0);
      _deviceWordStart = 0;
      _emitEvent(TtsChunkStarted(target, text: session.chunks[target]));
      return target;
    }
    _emitEvent(TtsChunkStarted(target, text: session.chunks[target]));
    try {
      await _speakDeviceChunk(session.chunks[target]);
    } catch (error) {
      _failDevicePlayback(session, error);
      return null;
    }
    return _activeSession?.id == session.id ? target : null;
  }

  Future<void> _respeakFromCurrentWord() async {
    final session = _activeSession;
    if (session == null ||
        session.usesAudioPlayer ||
        _isStreamingSession ||
        !_nativeTts.replacesOnSpeak ||
        _currentChunkIndex < 0 ||
        _currentChunkIndex >= session.chunks.length) {
      return;
    }
    final index = _deviceResumeAt?.index ?? _currentChunkIndex;
    final from = (_deviceResumeAt?.from ?? _deviceWordStart).clamp(
      0,
      session.chunks[index].length,
    );
    if (_devicePaused) {
      _deviceResumeAt = (index: index, from: from);
      return;
    }
    try {
      await _speakDeviceChunk(session.chunks[index], from: from);
    } catch (error) {
      _failDevicePlayback(session, error);
    }
  }

  /// Applies backend-provided TTS defaults cached in [BackendConfig].
  void applyBackendConfig(BackendConfig? config) {
    if (config == null) {
      return;
    }

    _serverDefaultVoice = config.ttsVoice?.trim();
    _config = _config.copyWith(splitOn: _normalizeSplitOn(config.ttsSplitOn));
  }

  /// Initializes the TTS engine.
  ///
  /// This must be called before any TTS operations.
  Future<bool> initialize({TtsConfig? config}) async {
    if (config != null) {
      _config = config;
    }

    // Initialize native device TTS.
    await _ensureTtsInitialized();

    // Configure the host audio player for all platforms.
    if (!_playerConfigured) {
      _playerStateSub = _player.stateChanges.listen((state) {
        final session = _activeSession;
        if (session == null || !session.usesAudioPlayer) return;
        if (state.processingState == AudioProcessingState.completed) {
          _onServerAudioComplete();
          return;
        }
        if (state.playing) {
          // Clear transition flag when playback actually starts.
          // This ensures pause events aren't emitted during the brief window
          // between play() returning and the player entering playing state.
          _isTransitioningChunks = false;
          _emitEvent(const TtsStarted());
        } else if (!state.playing &&
            state.processingState == AudioProcessingState.ready &&
            !_isTransitioningChunks) {
          // Only emit pause when actually paused, ready, and NOT transitioning
          // between chunks. During chunk transitions, the player briefly enters
          // a ready-but-not-playing state which should not emit pause events.
          _emitEvent(const TtsPaused());
        }
      });
      _playerIndexSub = _player.currentIndexChanges.listen((index) {
        final session = _activeSession;
        if (session == null || !session.usesAudioPlayer || index == null) {
          return;
        }
        if (index < 0 || index >= session.chunks.length) {
          return;
        }
        if (_serverCurrentIndex == index) {
          return;
        }
        _serverCurrentIndex = index;
        _emitEvent(TtsChunkStarted(index, text: session.chunks[index]));
      });
      await _player.setSpeed(_config.speed);
      _playerConfigured = true;
    }

    return isAvailable;
  }

  /// Speaks the given text.
  ///
  /// Returns the playback session. If another session is active, it will be
  /// cancelled first.
  Future<TtsPlaybackSession?> speak(
    String text, {
    bool? useServer,
    bool seekable = false,
    TtsVoiceSample? sample,
  }) async {
    if (text.trim().isEmpty) return null;
    // The one named for this text; another may be by the time it is said.
    final speech = _serverSpeech;
    final request = ++_readingRequests;

    // Cancel any existing session
    await _stopSession();

    // Ensure TTS is initialized
    await _ensureTtsInitialized();
    // Asked for again meanwhile: the later request plays, not this one.
    if (request != _readingRequests) return null;

    // Determine whether to use server or device TTS
    final shouldUseServer = useServer ?? _shouldUseServer(speech);

    // Split text into chunks
    final chunks = splitTextForSpeech(text, seekable: seekable);
    if (chunks.isEmpty) {
      return null;
    }

    // Create new session
    _sessionCounter++;
    final session = TtsPlaybackSession._(
      id: _sessionCounter,
      chunks: chunks,
      useServerTts: shouldUseServer,
      seekable: seekable,
      serverSpeech: shouldUseServer ? speech : null,
      sample: sample,
    );
    _activeSession = session;

    // Start playback
    try {
      if (shouldUseServer) {
        await _startServerPlayback(session);
      } else if (seekable) {
        await _startDeviceAudioPlayback(session);
      } else {
        await _startDevicePlayback(session);
      }
      return session;
    } catch (e) {
      if (_activeSession?.id != session.id) return null;
      // Try fallback to device TTS if server fails. Only emit a terminal
      // error when no fallback is possible or the fallback fails too, so a
      // successful fallback keeps the controller's active message (#709).
      DebugLogger.warning(
        'tts-playback-start-failed',
        scope: 'tts/manager',
        data: {
          'server': shouldUseServer,
          'errorType': e.runtimeType.toString(),
        },
      );
      // Not for a sample: it would be heard in another voice.
      if (shouldUseServer && _deviceEngineAvailable && sample == null) {
        // Each fallback owns its failures even if synthesis finishes late.
        final fallbackSession = TtsPlaybackSession._(
          id: ++_sessionCounter,
          chunks: session.chunks,
          useServerTts: false,
          seekable: seekable,
        );
        _activeSession = fallbackSession;
        try {
          if (seekable) {
            await _startDeviceAudioPlayback(fallbackSession);
          } else {
            await _startDevicePlayback(fallbackSession);
          }
          return fallbackSession;
        } catch (e2) {
          if (_activeSession?.id != fallbackSession.id) return null;
          _emitEvent(TtsError(e2.toString()));
        }
      } else {
        _emitEvent(TtsError(e.toString()));
      }

      _activeSession = null;
      _resetPlaybackState();
      return null;
    }
  }

  /// What spoke the last streaming session, for one begun again.
  ({bool useServer, ServerSpeechProvider? speech, String? voice})? _streamedBy;

  /// Starts a mutable TTS session that accepts accumulated assistant text.
  /// [again]: with the server and voice of the last one, whatever was chosen
  /// since, or not at all: its text never goes to another server.
  Future<TtsPlaybackSession?> startStreaming({
    bool? useServer,
    bool again = false,
  }) async {
    final (last, named) = (again ? _streamedBy : null, _serverSpeech);
    if (again &&
        (last == null ||
            last.useServer && last.speech?.canSynthesize != true)) {
      throw StateError('What spoke this reply is no longer available');
    }
    _streamedBy = last;
    final request = ++_readingRequests;
    await _stopSession();
    await _ensureTtsInitialized();
    // Asked for again meanwhile: the later request plays, not this one.
    if (request != _readingRequests) return null;

    final shouldUseServer =
        last?.useServer ?? useServer ?? _shouldUseServer(named);
    final speech = last != null
        ? last.speech
        : shouldUseServer
        ? named
        : null;
    _sessionCounter++;
    final session = TtsPlaybackSession._(
      id: _sessionCounter,
      chunks: <String>[],
      useServerTts: shouldUseServer,
      serverSpeech: speech,
    );
    _activeSession = session;
    _isStreamingSession = true;
    _streamingFinalized = false;
    _streamingFedChunkCount = 0;
    _streamingSpokenText = '';
    _streamingFeedSerial = Future<void>.value();
    _streamingFeedsPending = 0;
    _deviceWaitingForStreamingChunk = false;
    _serverLastFetchScheduledIndex = -1;
    _serverFetchingIndices.clear();
    final voice = last != null
        ? last.voice
        : shouldUseServer
        ? await _resolveServerVoice()
        : null;
    if (!_owns(session)) return null;
    _serverPlaybackVoice = voice;
    _streamedBy = (useServer: shouldUseServer, speech: speech, voice: voice);

    if (shouldUseServer) {
      await _startServerBackgroundLease(session.id);
      if (!_owns(session)) return null;
      await _onPlaylist(() => _owns(session), () async {
        await _player.stop();
        await _player.clearClips();
      });
      if (!_owns(session)) return null;
    } else {
      if (!_deviceEngineAvailable) {
        throw StateError('Device TTS is not available');
      }
      if (!_voiceConfigured) {
        await _configurePreferredVoice();
        if (!_owns(session)) return null;
      }
    }
    return session;
  }

  /// Feeds accumulated streaming response text and enqueues stable chunks.
  Future<void> feedStreamingText(String accumulatedText) async {
    final session = _activeSession;
    if (session == null || !_isStreamingSession || _streamingFinalized) {
      return;
    }
    await _enqueueStreamingText(session, accumulatedText, finalized: false);
  }

  /// Flushes any held trailing text and lets the active streaming session drain.
  Future<void> finishStreaming({String? finalText}) async {
    final session = _activeSession;
    if (session == null || !_isStreamingSession) {
      return;
    }

    _streamingFinalized = true;
    await _enqueueStreamingText(session, finalText ?? '', finalized: true);
    if (!_owns(session)) return;
    if (session.chunks.isEmpty) {
      _activeSession = null;
      _resetPlaybackState();
      _emitEvent(const TtsCompleted());
      return;
    }

    if (session.usesAudioPlayer) {
      await _enqueueBufferedServerChunks(session);
      if (!_owns(session)) return;
      final producerDone =
          _serverLastEnqueuedIndex >= session.chunks.length - 1 &&
          _serverFetchingIndices.isEmpty;
      final playerDone =
          _player.processingState == AudioProcessingState.completed;
      if (producerDone && playerDone) {
        _onServerAudioComplete();
      }
    } else if (_deviceWaitingForStreamingChunk) {
      _onDeviceChunkComplete();
    }
  }

  /// Cancels a mutable streaming TTS session.
  Future<void> stopStreaming() async {
    if (!_isStreamingSession) {
      return;
    }
    await stop();
  }

  bool get canSeek {
    if (_activeSession?.seekable != true || _serverLastEnqueuedIndex < 0) {
      return false;
    }
    for (var index = 0; index <= _serverLastEnqueuedIndex; index++) {
      if (!_clipDurations.containsKey(index)) return false;
    }
    return true;
  }

  Duration? get playbackPosition {
    if (!canSeek) return null;
    final index = _player.currentIndex ?? _serverCurrentIndex;
    if (index < 0) return null;
    var position = _player.position;
    for (var i = 0; i < index; i++) {
      final duration = _clipDurations[i];
      if (duration == null) return null;
      position += duration;
    }
    return position;
  }

  /// Where playback is in the clip now playing: its chunk, the position in
  /// it and its length. Null unless the session plays audio clips and the
  /// clip's length is known.
  ({int index, Duration position, Duration duration})? get chunkProgress {
    final session = _activeSession;
    if (session == null || !session.usesAudioPlayer) return null;
    final index = _player.currentIndex ?? _serverCurrentIndex;
    if (index < 0 || index >= session.chunks.length) return null;
    final duration = _clipDurations[index];
    if (duration == null || duration <= Duration.zero) return null;
    return (index: index, position: _player.position, duration: duration);
  }

  /// Whether the session reports each word as it is spoken. Only the device
  /// engine speaking live does; audio clips, from the server or rendered by
  /// the device for read-aloud, carry no word timings.
  bool get reportsSpokenWords {
    final session = _activeSession;
    return session != null && !session.usesAudioPlayer;
  }

  Duration? get playbackDuration {
    final session = _activeSession;
    if (session == null ||
        !session.seekable ||
        _clipDurations.length != session.chunks.length) {
      return null;
    }
    return _clipDurations.values.fold<Duration>(
      Duration.zero,
      (sum, value) => sum + value,
    );
  }

  Future<Duration?> seekRelative(Duration offset) async {
    final current = playbackPosition;
    if (_activeSession == null || current == null) return null;
    return seekTo(current + offset);
  }

  /// Moves playback to [position] in the whole reading, waiting for the
  /// audio to get there if it is still being prepared.
  Future<Duration?> seekTo(Duration position) async {
    final session = _activeSession;
    if (session == null || playbackPosition == null) return null;
    final target = position < Duration.zero ? Duration.zero : position;
    try {
      await _player.pause();
      // Wake as soon as the queue reaches the target, not after later clips.
      Duration available() {
        var duration = Duration.zero;
        for (
          var i = 0;
          i <= _serverLastEnqueuedIndex && _clipDurations.containsKey(i);
          i++
        ) {
          duration += _clipDurations[i]!;
        }
        return duration;
      }

      while (_activeSession?.id == session.id &&
          canSeek &&
          target >= available() &&
          _serverLastEnqueuedIndex < session.chunks.length - 1) {
        final pending = _prefetchDone;
        if (pending == null) break;
        final progress = _bufferProgress ??= Completer<void>();
        final more = await Future.any([
          progress.future.then((_) => true),
          pending.then((_) => false),
        ]);
        if (!more) break;
      }
      if (_activeSession?.id != session.id) return null;
      // A playable clip may not have duration metadata. Keep playback at its
      // current position instead of turning an unavailable seek into an error.
      if (!canSeek) {
        if (_playbackRequested) await _playQueuedAudio(session);
        return null;
      }
      var remaining = target;
      var index = 0;
      while (index < session.chunks.length - 1) {
        final duration = _clipDurations[index];
        if (duration == null) throw StateError('Speech audio is not ready');
        if (remaining < duration) break;
        remaining -= duration;
        index++;
      }
      final duration = _clipDurations[index];
      if (duration == null) throw StateError('Speech audio is not ready');
      if (remaining > duration) remaining = duration;
      // Progress is signalled only after the corresponding clip is enqueued.
      await _player.seek(remaining, index: index);
      if (_activeSession?.id != session.id) return null;
      if (_playbackRequested) await _playQueuedAudio(session);
      return playbackPosition;
    } catch (error) {
      _failAudioSession(session, error);
      return null;
    }
  }

  void _failAudioSession(TtsPlaybackSession session, Object error) {
    if (_activeSession?.id != session.id) return;
    _activeSession = null;
    // Its renders still under way are dropped now: the engine works through
    // renders in turn, so the next reading's would wait behind them, and a
    // later [stop] finds no reading to drop them for.
    if (!session.useServerTts) _cancelDeviceRenders().ignore();
    _isTransitioningChunks = false;
    _resetPlaybackState();
    // Through the playlist queue, dropped if another reading has started by
    // its turn: a slow stop must not stop that reading.
    final generation = _sessionCounter;
    unawaited(
      _onPlaylist(
        () => _sessionCounter == generation,
        _player.stop,
      ).then<void>((_) {}, onError: (Object _) {}),
    );
    _emitEvent(TtsError(error.toString()));
  }

  Future<void> _playQueuedAudio(TtsPlaybackSession session) async {
    _playbackRequested = true;
    final playback = _player.play();
    if (!session.seekable) {
      await playback;
      return;
    }
    // just_audio's play future completes at the end of the audio, not at start.
    unawaited(
      playback.catchError((Object error) {
        _failAudioSession(session, error);
      }),
    );
  }

  Future<void> _startDeviceAudioPlayback(TtsPlaybackSession session) async {
    _clipDurations.clear();
    _serverAudioBuffer.clear();
    _serverCurrentIndex = -1;
    _serverLastEnqueuedIndex = -1;
    _serverWaitingForNext = false;
    final first = await _synthesizeDeviceAudioChunk(session, 0);
    if (first == null) return;
    await _startServerBackgroundLease(session.id);
    if (_activeSession?.id != session.id) return;
    _isTransitioningChunks = true;
    try {
      await _onPlaylist(() => _owns(session), () => _player.setClips([first]));
      if (_activeSession?.id != session.id) return;
      _serverLastEnqueuedIndex = 0;
      await _playQueuedAudio(session);
    } catch (_) {
      if (_activeSession?.id == session.id) _isTransitioningChunks = false;
      rethrow;
    }
    if (_activeSession?.id != session.id) return;
    _prefetchDone = _prefetchDeviceAudio(session);
    unawaited(_prefetchDone);
  }

  Future<AudioClip?> _synthesizeDeviceAudioChunk(
    TtsPlaybackSession session,
    int index,
  ) async {
    // Asked for only once an ended reading's renders are dropped, so it is
    // not dropped with them.
    final dropping = _renderCancel;
    if (dropping != null) {
      await dropping;
      if (!_owns(session)) return null;
    }
    final audio = await _nativeTts.synthesize(
      text: session.chunks[index],
      voiceIdentifier: _deviceVoiceOf(session),
      // Rendered at the voice's own pace; the player applies the speed.
      rate: _deviceBaseRate,
      pitch: _config.pitch,
      volume: _config.volume,
    );
    final file = File(audio.path);
    if (_activeSession?.id != session.id) {
      await file.delete();
      return null;
    }
    _serverTempFiles.add(file);
    _clipDurations[index] = audio.duration;
    return AudioClip(uri: file.uri, tag: index);
  }

  Future<void> _prefetchDeviceAudio(TtsPlaybackSession session) async {
    final renders = <Future<AudioClip?>>[];
    var next = 1;
    void renderAhead() {
      while (next < session.chunks.length &&
          renders.length < _devicePrefetchDepth) {
        // Awaited in order below: one failing before its turn is reported
        // then, not as an unhandled error.
        renders.add(_synthesizeDeviceAudioChunk(session, next++)..ignore());
      }
    }

    try {
      renderAhead();
      for (var index = 1; renders.isNotEmpty; index++) {
        if (_activeSession?.id != session.id) return;
        final source = await renders.removeAt(0);
        if (source == null) return;
        renderAhead();
        // Queued behind any replacement's start: dropped if this reading is
        // over by its turn, so it never lands in another reading's list.
        await _onPlaylist(() => _owns(session), () => _player.addClip(source));
        if (_activeSession?.id != session.id) return;
        _serverLastEnqueuedIndex = index;
        _bufferProgress?.complete();
        _bufferProgress = null;
        if (_serverWaitingForNext) {
          await _resumeServerQueueFromCompleted(
            _player.currentIndex ?? _serverCurrentIndex,
          );
        }
      }
    } catch (error) {
      _failAudioSession(session, error);
    }
  }

  /// Pauses the current playback.
  Future<void> pause() async {
    _playbackRequested = false;
    final session = _activeSession;
    if (session == null) return;

    try {
      if (session.usesAudioPlayer) {
        await _player.pause();
        if (_activeSession?.id == session.id &&
            (_player.processingState != AudioProcessingState.ready ||
                _isTransitioningChunks)) {
          _emitEvent(const TtsPaused());
        }
      } else if (_nativeTts.replacesOnSpeak) {
        // Paused from the moment it is asked: a sentence that ends while the
        // engine is being asked holds the next one ([_onDeviceChunkComplete]).
        _devicePaused = true;
        final command = ++_deviceCommand;
        // Only the latest pause or resume of the reading applies what the
        // engine answers: an older one answering late changes nothing.
        bool latest() => _owns(session) && command == _deviceCommand;
        final bool paused;
        try {
          paused = await _nativeTts.pause();
        } catch (_) {
          if (latest()) await _undoDevicePause(session);
          rethrow;
        }
        if (!latest()) return;
        // Refused: the reading goes on, and nothing says it paused.
        if (!paused) {
          await _undoDevicePause(session);
          return;
        }
        // The engine answering is the pause. Its own report can come late
        // or never (the Mac's voice pausing a sentence it has only begun
        // says nothing), and the reading would show as speaking for good.
        if (_devicePaused) _emitEvent(const TtsPaused());
      } else {
        await _nativeTts.pause();
      }
    } catch (e) {
      if (_activeSession?.id != session.id) return;
      _emitEvent(TtsError(e.toString()));
    }
  }

  /// Counts the device pause and resume commands, so an older one answering
  /// late does not undo a newer one ([pause], [resume]).
  int _deviceCommand = 0;

  /// Takes back a pause the engine did not make: the reading is not paused,
  /// and a sentence held back meanwhile ([_onDeviceChunkComplete]) is said.
  Future<void> _undoDevicePause(TtsPlaybackSession session) async {
    _devicePaused = false;
    final at = _deviceResumeAt;
    if (at == null) return;
    _currentChunkIndex = at.index;
    try {
      await _speakDeviceChunk(session.chunks[at.index], from: at.from);
    } catch (error) {
      _failDevicePlayback(session, error);
    }
  }

  /// Resumes paused playback.
  Future<void> resume() async {
    _playbackRequested = true;
    final session = _activeSession;
    if (session == null) return;

    try {
      if (session.usesAudioPlayer) {
        if (_player.processingState == AudioProcessingState.completed) {
          await _resumeServerQueueFromCompleted(
            _player.currentIndex ?? _serverCurrentIndex,
          );
        } else {
          await _playQueuedAudio(session);
        }
        if (_activeSession?.id != session.id) return;
        _emitEvent(const TtsResumed());
      } else if (_deviceResumeAt case final at?) {
        ++_deviceCommand;
        // It moved while paused, or was paused between two sentences: say it
        // from there instead.
        _devicePaused = false;
        _currentChunkIndex = at.index;
        await _speakDeviceChunk(session.chunks[at.index], from: at.from);
        if (_activeSession?.id != session.id) return;
        _emitEvent(const TtsResumed());
      } else if (_nativeTts.replacesOnSpeak) {
        _devicePaused = false;
        final command = ++_deviceCommand;
        bool latest() => _owns(session) && command == _deviceCommand;
        final bool resumed;
        try {
          resumed = await _nativeTts.resume();
        } catch (_) {
          if (latest()) _devicePaused = true;
          rethrow;
        }
        if (!latest()) return;
        // Refused: still paused, and nothing says it resumed.
        if (!resumed) {
          _devicePaused = true;
          return;
        }
        // As with [pause]: the engine answering is the resume.
        if (!_devicePaused) _emitEvent(const TtsResumed());
      } else {
        await _nativeTts.resume();
      }
    } catch (e) {
      if (_activeSession?.id != session.id) return;
      _emitEvent(TtsError(e.toString()));
    }
  }

  /// Stops the current playback.
  Future<void> stop() {
    // Nor does one start that still waits for the reading before it.
    _readingRequests++;
    return _stopSession();
  }

  Future<void> _stopSession() async {
    final session = _activeSession;
    if (session == null) return;

    // Its state is let go before anything is awaited, so a reading started
    // meanwhile begins clean and is never reset by this stop. Any reading
    // started after this point, running or already over, is not this stop's:
    // it neither stops that reading's player nor reports to its listeners.
    final generation = _sessionCounter;
    bool superseded() => _sessionCounter != generation;
    _activeSession = null;
    _resetPlaybackState();

    try {
      if (session.usesAudioPlayer) {
        await _cancelDeviceRenders();
        await _onPlaylist(() => !superseded(), _player.stop);
      } else {
        await _nativeTts.stop();
      }
      if (superseded()) return;
      _emitEvent(const TtsCancelled());
    } catch (e) {
      if (superseded()) return;
      _emitEvent(TtsError(e.toString()));
    }
  }

  /// Asks the engine to drop every render it has not answered; both bridges
  /// fail them and delete their files. Until it answers, a reading's next
  /// render waits ([_synthesizeDeviceAudioChunk]): an engine that drops
  /// late would drop that render too.
  Future<bool> _cancelDeviceRenders() {
    final cancel = _nativeTts.cancelSynthesis();
    final dropped = cancel.then<void>((_) {}, onError: (Object _) {});
    _renderCancel = dropped;
    unawaited(
      dropped.whenComplete(() {
        if (identical(_renderCancel, dropped)) _renderCancel = null;
      }),
    );
    return cancel;
  }

  /// The last [_cancelDeviceRenders] until the engine answers it.
  Future<void>? _renderCancel;

  /// Whether [session] is still the reading playing. Every continuation of
  /// a reading asks this after each await, before it changes what is shared
  /// (the player, the engine, the buffers, the events): a reading replaced
  /// meanwhile leaves the new one alone.
  bool _owns(TtsPlaybackSession session) => _activeSession?.id == session.id;

  /// Counts the readings asked for ([speak], [startStreaming]). A request
  /// overtaken while it waited for the previous reading to stop starts
  /// nothing: only the latest one may create its session.
  int _readingRequests = 0;

  /// Changes to the player's playlist (stop, set, add, clear), one at a
  /// time in the order asked, across readings: a new reading's start waits
  /// for an old reading's teardown or append to end, and an op whose
  /// reading was replaced while it waited ([stillWanted] false) is dropped.
  /// Returns whether it ran. Ops are the player's own calls only, never
  /// another [_onPlaylist].
  Future<bool> _onPlaylist(
    bool Function() stillWanted,
    Future<void> Function() op,
  ) {
    final ran = Completer<bool>();
    _playlistTail = _playlistTail.then((_) async {
      if (!stillWanted()) {
        ran.complete(false);
        return;
      }
      try {
        await op();
        ran.complete(true);
      } catch (error, stackTrace) {
        ran.completeError(error, stackTrace);
      }
    });
    return ran.future;
  }

  Future<void> _playlistTail = Future<void>.value();

  /// Resets the manager state for a new session.
  ///
  /// Call this between voice calls to ensure clean state. This clears
  /// playback buffers and resets session tracking without destroying
  /// the singleton instance.
  Future<void> reset() async {
    await stop();

    // Reset playback state
    _resetPlaybackState();
    _activeSession = null;
    // _sessionCounter is deliberately left where it is. A feed queued on the
    // previous chain can still be waiting its turn here, and it only checks the
    // active session's id, so handing that id back out would let it append its
    // old text to the next session. The id also names the server chunk temp dir
    // and the background lease, which the same stale work tears down.

    // Whatever needed the call route is over; read-aloud belongs on the media
    // stream.
    _voiceCallActive = false;

    // Reset server audio buffer
    _serverAudioBuffer.clear();
    _serverWaitingForNext = false;

    _streamedBy = null;

    // Reset cached voice defaults so they're refetched if needed
    _serverDefaultVoice = null;
  }

  /// Disposes the manager and releases resources.
  Future<void> dispose() async {
    await stop();
    await _nativeTtsSub?.cancel();
    _nativeTtsSub = null;
    await _playerStateSub?.cancel();
    await _playerIndexSub?.cancel();
    await _player.dispose();
    await _eventController.close();
  }

  /// Splits text into chunks for TTS playback.
  ///
  /// This wraps [getMessageContentParts] using OpenWebUI's default split mode.
  List<String> splitTextForSpeech(String text, {bool seekable = false}) {
    final chunks = getMessageContentParts(text, splitOn: _config.splitOn);
    if (!seekable) return chunks;
    // Android's file synthesizer limits utterances to 4000 UTF-16 units.
    // Keep the same boundaries in the player and transcript highlighter.
    return [for (final chunk in chunks) ..._boundedSpeechChunks(chunk)];
  }

  Iterable<String> _boundedSpeechChunks(String text) sync* {
    while (text.length > 3500) {
      var end = text.lastIndexOf(' ', 3500);
      if (end <= 0) end = 3500;
      final unit = text.codeUnitAt(end - 1);
      if (unit >= 0xD800 && unit <= 0xDBFF) end--;
      yield text.substring(0, end).trim();
      text = text.substring(end).trimLeft();
    }
    if (text.isNotEmpty) yield text;
  }

  /// Mirrors OpenWebUI's `extractSentences`.
  List<String> extractSentences(String text) => speech.extractSentences(text);

  /// Mirrors OpenWebUI's `extractParagraphsForAudio`.
  List<String> extractParagraphsForAudio(String text) =>
      speech.extractParagraphsForAudio(text);

  /// Mirrors OpenWebUI's `extractSentencesForAudio`.
  List<String> extractSentencesForAudio(String text) =>
      speech.extractSentencesForAudio(text);

  /// Mirrors OpenWebUI's `getMessageContentParts`.
  List<String> getMessageContentParts(
    String content, {
    String splitOn = splitOnPunctuation,
  }) => speech.getMessageContentParts(content, splitOn: splitOn);

  /// Gets available voices from the device TTS engine.
  Future<List<Map<String, dynamic>>> getDeviceVoices() async {
    await _ensureTtsInitialized();
    final voices = await _nativeTts.getVoices();
    final engine = _nativeTts.engineName;
    return _mergeDeviceVoices([
      voices.map((voice) => {...voice, 'engine': engine}).toList(),
    ]);
  }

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

  String _normalizeSplitOn(String? splitOn) {
    return switch (splitOn?.trim()) {
      splitOnParagraphs => splitOnParagraphs,
      splitOnNone => splitOnNone,
      _ => splitOnPunctuation,
    };
  }

  /// Synthesizes a single text chunk to audio without playing it.
  ///
  /// This is used by [VoiceCallService] for its own audio playback pipeline.
  /// Returns the audio bytes and mime type.
  Future<({Uint8List bytes, String mimeType})> synthesizeChunk(
    String text,
  ) async {
    final speech = _serverSpeech;
    if (speech == null || !speech.canSynthesize) {
      throw StateError('Server TTS is not available');
    }
    if (text.trim().isEmpty) {
      throw ArgumentError('Cannot synthesize empty text');
    }

    final voice = await _resolveServerVoice();
    return speech.synthesize(text, preferredVoice: voice);
  }

  /// Chains feeds so a second one cannot append its chunks in between the ones
  /// an earlier feed is still handing to playback.
  ///
  /// Streamed text arrives faster than a chunk takes to reach the player, so
  /// two feeds do overlap. Without the chain the later feed's sentences can
  /// land first and the answer is spoken out of order.
  Future<void> _enqueueStreamingText(
    TtsPlaybackSession session,
    String accumulatedText, {
    required bool finalized,
  }) {
    _streamingFeedsPending++;
    final queued = _streamingFeedSerial
        .then(
          (_) => _feedStreamingChunks(
            session,
            accumulatedText,
            finalized: finalized,
          ),
        )
        .whenComplete(() {
          // A feed already inside the platform speak call when the next session
          // starts outlives its own session. The counter was zeroed with that
          // session, so decrementing here would take the new session's own feed
          // off the count and end it early.
          if (_activeSession?.id != session.id) {
            return;
          }
          _streamingFeedsPending--;
        });
    _streamingFeedSerial = queued.catchError((Object _) {});
    return queued;
  }

  Future<void> _feedStreamingChunks(
    TtsPlaybackSession session,
    String accumulatedText, {
    required bool finalized,
  }) async {
    if (_activeSession?.id != session.id) return;
    final advance = advanceStreamingSpeech(
      text: accumulatedText,
      splitOn: _config.splitOn,
      fedChunkCount: _streamingFedChunkCount,
      spokenText: _streamingSpokenText,
      finalized: finalized,
    );
    // Move the cursor before awaiting: a concurrent feed must not re-enqueue
    // the chunks this call is still handing to playback.
    _streamingFedChunkCount = advance.fedChunkCount;
    _streamingSpokenText = advance.spokenText;

    for (final chunk in advance.chunks) {
      await _appendStreamingChunk(session, chunk);
      if (_activeSession?.id != session.id) return;
    }
  }

  Future<void> _appendStreamingChunk(
    TtsPlaybackSession session,
    String chunk,
  ) async {
    if (_activeSession?.id != session.id) return;

    final index = session.chunks.length;
    session.chunks.add(chunk);

    if (session.usesAudioPlayer) {
      _scheduleServerStreamingFetch(session, index);
      return;
    }

    if (_currentChunkIndex < 0) {
      _currentChunkIndex = 0;
      _emitEvent(TtsChunkStarted(0, text: chunk));
      try {
        await _speakDeviceChunk(chunk);
      } catch (error) {
        _failDevicePlayback(session, error);
      }
      return;
    }

    if (_deviceWaitingForStreamingChunk) {
      _deviceWaitingForStreamingChunk = false;
      _onDeviceChunkComplete();
    }
  }

  void _scheduleServerStreamingFetch(TtsPlaybackSession session, int index) {
    if (_activeSession?.id != session.id) return;
    if (index <= _serverLastFetchScheduledIndex ||
        _serverFetchingIndices.contains(index)) {
      return;
    }

    _serverLastFetchScheduledIndex = index;
    _serverFetchingIndices.add(index);
    final voice = _serverPlaybackVoice ?? _config.serverVoice;
    unawaited(() async {
      try {
        final chunk = await _fetchServerAudioWithRetry(
          session.serverSpeech,
          session.chunks[index],
          voice,
        );
        if (_activeSession?.id != session.id) return;
        _setBufferedServerChunk(index, chunk);
        await _enqueueBufferedServerChunks(session);
      } catch (error) {
        // A fetch for a session that is over has nobody to report to, and the
        // listeners are all watching whatever is playing now.
        if (_activeSession?.id == session.id) {
          _emitEvent(TtsError(error.toString()));
        }
      } finally {
        // The set was emptied when this session ended, so a fetch that outlived
        // it would take the next session's marker for the same index instead of
        // its own.
        if (_activeSession?.id == session.id) {
          _serverFetchingIndices.remove(index);
          if (_streamingFinalized && _serverFetchingIndices.isEmpty) {
            _onServerAudioComplete();
          }
        }
      }
    }());
  }

  // ===========================================================================
  // Private: Initialization
  // ===========================================================================

  Future<void> _ensureTtsInitialized() async {
    if (_ttsInitialized) return;

    if (_initCompleter != null) {
      await _initCompleter!.future;
      return;
    }

    _initCompleter = Completer<void>();

    try {
      await _configureDeviceEngine();

      _ttsInitialized = true;
      _initCompleter!.complete();
    } catch (e) {
      _initCompleter!.completeError(e);
      _initCompleter = null;
      rethrow;
    }
  }

  Future<void> _configureDeviceEngine() async {
    _deviceEngineAvailable = false;
    _nativeTtsAvailable = await _nativeTts.isAvailable();
    if (_nativeTtsAvailable && _nativeTtsSub == null) {
      _nativeTtsSub = _nativeTts.events.listen(
        _handleNativeTtsEvent,
        onError: (Object error) {
          _emitEvent(TtsError(error.toString()));
        },
      );
    }

    _deviceEngineAvailable = _nativeTtsAvailable;
  }

  void _handleNativeTtsEvent(NativeTtsEvent event) {
    final session = _activeSession;
    if (session == null || session.usesAudioPlayer) {
      return;
    }

    switch (event.type) {
      case 'start':
        _deviceStarted = true;
        _emitEvent(const TtsStarted());
      case 'complete':
        _onDeviceChunkComplete();
      case 'cancel':
        // Told of the reading before: iOS answers a stop first. This one, if
        // it doesn't start, fails in [DeviceSpeechEngine.speak].
        if (!_deviceStarted) return;
        _activeSession = null;
        _resetPlaybackState();
        _emitEvent(const TtsCancelled());
      // An engine that replaces what it says is paused and resumed by
      // [pause] and [resume] alone, which say so: its own reports can come
      // after the reading moved on, or not at all.
      case 'pause':
        if (_nativeTts.replacesOnSpeak) return;
        _devicePaused = true;
        _emitEvent(const TtsPaused());
      case 'continue':
        if (_nativeTts.replacesOnSpeak) return;
        _devicePaused = false;
        _emitEvent(const TtsResumed());
      case 'progress':
        final start = event.start;
        final end = event.end;
        if (start != null && end != null) {
          _deviceWordStart = start + _deviceWordBase;
          _emitEvent(
            TtsWordProgress(start + _deviceWordBase, end + _deviceWordBase),
          );
        }
      case 'error':
        _activeSession = null;
        _resetPlaybackState();
        _emitEvent(TtsError(event.message ?? 'Native TTS failed'));
    }
  }

  // ===========================================================================
  // Private: Device TTS Playback
  // ===========================================================================

  Future<void> _startDevicePlayback(TtsPlaybackSession session) async {
    if (!_deviceEngineAvailable) {
      throw StateError('Device TTS is not available');
    }

    _currentChunkIndex = 0;

    // Configure voice if needed
    if (!_voiceConfigured) {
      await _configurePreferredVoice();
      if (!_owns(session)) return;
    }

    // Speak first chunk
    _emitEvent(TtsChunkStarted(0, text: session.chunks.first));
    await _speakDeviceChunk(session.chunks.first);
  }

  void _onDeviceChunkComplete() {
    final session = _activeSession;
    if (session == null || session.usesAudioPlayer) return;

    // Paused with a sentence already picked (moved to while paused): the
    // sentence that just ended was said before that pick, and the reading
    // resumes at the pick, not after it.
    if (_nativeTts.replacesOnSpeak &&
        _devicePaused &&
        _deviceResumeAt != null) {
      return;
    }

    final nextIndex = _currentChunkIndex + 1;

    // Check if there are more chunks
    if (nextIndex >= session.chunks.length) {
      if (_isStreamingSession &&
          (!_streamingFinalized || _streamingFeedsPending > 0)) {
        _deviceWaitingForStreamingChunk = true;
        return;
      }
      _activeSession = null;
      _resetPlaybackState();
      _emitEvent(const TtsCompleted());
      return;
    }

    // Play next chunk
    _currentChunkIndex = nextIndex;
    _emitEvent(TtsChunkStarted(nextIndex, text: session.chunks[nextIndex]));

    // Paused as the sentence ended: the next one is said on resuming, as a
    // move made while paused is.
    if (_nativeTts.replacesOnSpeak && _devicePaused) {
      _deviceResumeAt = (index: nextIndex, from: 0);
      _deviceWordStart = 0;
      return;
    }

    _speakDeviceChunk(session.chunks[nextIndex]).catchError((Object error) {
      _failDevicePlayback(session, error);
    });
  }

  Future<void> _speakDeviceChunk(String chunk, {int from = 0}) async {
    _deviceWordBase = from;
    _deviceWordStart = from;
    _deviceResumeAt = null;
    final started = await _nativeTts.speak(
      text: from == 0 ? chunk : chunk.substring(from),
      voiceIdentifier: _deviceVoiceOf(_activeSession),
      rate: _deviceBaseRate * _config.speed,
      pitch: _config.pitch,
      volume: _config.volume,
      voiceCall: _voiceCallActive,
    );
    if (!started) {
      throw StateError('Native TTS failed to start');
    }
  }

  void _failDevicePlayback(TtsPlaybackSession session, Object error) {
    if (!_owns(session)) return;
    _activeSession = null;
    _resetPlaybackState();
    _emitEvent(TtsError(error.toString()));
  }

  // ===========================================================================
  // Private: Server TTS Playback
  // ===========================================================================

  Future<void> _startServerPlayback(TtsPlaybackSession session) async {
    if (session.serverSpeech?.canSynthesize != true) {
      throw StateError('Server TTS is not available');
    }

    _serverCurrentIndex = -1;
    _serverLastEnqueuedIndex = -1;
    _serverAudioBuffer.clear();
    _serverWaitingForNext = false;

    final voice = await _resolveServerVoice(session.sample);
    if (!_owns(session)) return;
    _serverPlaybackVoice = voice;
    await _startServerBackgroundLease(session.id);

    // Fetch and play first chunk
    final firstChunk = await _fetchServerAudioWithRetry(
      session.serverSpeech,
      session.chunks.first,
      voice,
    );
    if (_activeSession?.id != session.id) return; // Cancelled

    _setBufferedServerChunk(0, firstChunk);
    _serverLastEnqueuedIndex = 0;
    final initialSources = <AudioClip>[
      await _audioSourceForServerChunk(session.id, 0, firstChunk),
    ];

    // Opportunistically prebuffer the second chunk before first play.
    // This reduces the most noticeable early boundary gap without changing
    // controller sequencing behavior.
    var prefetchStartIndex = 1;
    if (session.chunks.length > 1) {
      try {
        final secondChunk = await _fetchServerAudioWithRetry(
          session.serverSpeech,
          session.chunks[1],
          voice,
        ).timeout(_serverInitialLookaheadTimeout);
        if (_owns(session)) {
          _setBufferedServerChunk(1, secondChunk);
          initialSources.add(
            await _audioSourceForServerChunk(session.id, 1, secondChunk),
          );
          _serverLastEnqueuedIndex = 1;
          prefetchStartIndex = 2;
        }
      } on TimeoutException {
        // Continue immediately; the background prefetch will append it.
      } catch (_) {
        // Non-fatal here; regular prefetch/recovery path will handle it.
      }
    }

    if (!_owns(session)) return;
    _isTransitioningChunks = true;
    // Flag will be cleared by state listener when playing=true is received.
    // This prevents race condition where flag is cleared before state fires.
    try {
      await _onPlaylist(() => _owns(session), () async {
        await _player.stop();
        await _player.setClips(
          initialSources,
          initialIndex: 0,
          initialPosition: Duration.zero,
        );
      });
      if (!_owns(session)) return;
      await _playQueuedAudio(session);
    } catch (e) {
      // Reset flag on error to avoid suppressing future pause events
      _isTransitioningChunks = false;
      rethrow;
    }

    // Prefetch remaining chunks in background
    _prefetchDone = _prefetchServerChunks(session, voice, prefetchStartIndex);
    unawaited(_prefetchDone);
  }

  Future<void> _prefetchServerChunks(
    TtsPlaybackSession session,
    String? voice,
    int startIndex,
  ) async {
    var nextToFetch = startIndex;

    Future<void> worker() async {
      while (true) {
        if (_activeSession?.id != session.id) {
          return;
        }
        if (nextToFetch >= session.chunks.length) {
          return;
        }

        final i = nextToFetch;
        nextToFetch += 1;

        try {
          final chunk = await _fetchServerAudioWithRetry(
            session.serverSpeech,
            session.chunks[i],
            voice,
          );
          if (_activeSession?.id != session.id) {
            return;
          }

          _setBufferedServerChunk(i, chunk);
          await _enqueueBufferedServerChunks(session);
        } catch (e) {
          if (_activeSession?.id == session.id) {
            _emitEvent(TtsError(e.toString()));
          }
        }
      }
    }

    final workerCount = _serverPrefetchParallelism < 1
        ? 1
        : _serverPrefetchParallelism;
    await Future.wait(List.generate(workerCount, (_) => worker()));
  }

  Future<_AudioChunk> _fetchServerAudio(
    ServerSpeechProvider? speech,
    String text,
    String? voice, {
    double? speed,
  }) async {
    if (speech == null) throw StateError('Server TTS is not available');
    final result = await speech.synthesize(
      text,
      preferredVoice: voice,
      speed: speed,
    );
    return _AudioChunk(bytes: result.bytes, mimeType: result.mimeType);
  }

  Future<_AudioChunk> _fetchServerAudioWithRetry(
    ServerSpeechProvider? speech,
    String text,
    String? voice,
  ) async {
    const maxAttempts = 4;
    Object? lastError;
    var requestText = text.trim();
    var requestVoice = voice?.trim();
    if (requestVoice != null && requestVoice.isEmpty) {
      requestVoice = null;
    }

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        return await _fetchServerAudio(speech, requestText, requestVoice);
      } catch (error) {
        lastError = error;

        // Keep text exact: do not normalize/rewrite payload between attempts.
        // Only retry transient failures.
        if (error is DioException) {
          final statusCode = error.response?.statusCode;
          final isClientValidationError =
              statusCode != null &&
              statusCode >= 400 &&
              statusCode < 500 &&
              statusCode != 429;
          if (isClientValidationError) {
            break;
          }
        }

        if (attempt == maxAttempts) {
          break;
        }
        await Future<void>.delayed(Duration(milliseconds: 150 * attempt));
      }
    }

    throw StateError(
      'Server TTS synthesis failed after $maxAttempts attempts: $lastError',
    );
  }

  void _onServerAudioComplete() {
    final session = _activeSession;
    if (session == null || !session.usesAudioPlayer) return;

    final currentIndex = _player.currentIndex ?? _serverCurrentIndex;
    final lastChunkIndex = session.chunks.length - 1;

    // Complete only when the final session chunk has been enqueued and the
    // player reports that playlist playback has actually finished.
    if (_isServerTtsPlaybackComplete(
      processingState: _player.processingState,
      currentIndex: currentIndex,
      lastChunkIndex: lastChunkIndex,
      lastEnqueuedIndex: _serverLastEnqueuedIndex,
    )) {
      if (_isStreamingSession &&
          (!_streamingFinalized ||
              _serverFetchingIndices.isNotEmpty ||
              _streamingFeedsPending > 0)) {
        _serverWaitingForNext = true;
        return;
      }
      _activeSession = null;
      _resetPlaybackState();
      _emitEvent(const TtsCompleted());
      return;
    }

    if (_serverLastEnqueuedIndex > currentIndex) {
      _serverWaitingForNext = false;
      unawaited(_resumeServerQueueFromCompleted(currentIndex));
      return;
    }

    final nextIndex = currentIndex + 1;
    if (nextIndex >= session.chunks.length) {
      return;
    }

    if (!session.useServerTts) {
      _serverWaitingForNext = true;
      return;
    }

    if (_hasBufferedServerChunk(nextIndex)) {
      _serverWaitingForNext = true;
      unawaited(_enqueueBufferedServerChunks(session));
    } else {
      _serverWaitingForNext = true;
      final voice =
          _serverPlaybackVoice ??
          (session.sample == null ? _config.serverVoice : null);
      unawaited(_recoverMissingServerChunk(session, voice, nextIndex));
    }
  }

  Future<void> _recoverMissingServerChunk(
    TtsPlaybackSession session,
    String? voice,
    int index,
  ) async {
    if (_serverRecoveringMissingChunk ||
        _activeSession?.id != session.id ||
        index >= session.chunks.length) {
      return;
    }

    _serverRecoveringMissingChunk = true;
    try {
      if (_hasBufferedServerChunk(index)) {
        await _enqueueBufferedServerChunks(session);
        return;
      }

      final recovered = await _fetchServerAudioWithRetry(
        session.serverSpeech,
        session.chunks[index],
        voice,
      );
      if (_activeSession?.id != session.id) {
        return;
      }

      _setBufferedServerChunk(index, recovered);
      await _enqueueBufferedServerChunks(session);
    } catch (error) {
      // An ended reading reports nothing to the listeners of the next one.
      if (_owns(session)) {
        _activeSession = null;
        _resetPlaybackState();
        _emitEvent(TtsError(error.toString()));
      }
    } finally {
      _serverRecoveringMissingChunk = false;
    }
  }

  Future<void> _enqueueBufferedServerChunks(TtsPlaybackSession session) async {
    _serverPlaylistSerial = _serverPlaylistSerial
        .then((_) async {
          if (_activeSession?.id != session.id) {
            return;
          }

          while (true) {
            final nextIndex = _serverLastEnqueuedIndex + 1;
            if (nextIndex >= session.chunks.length) {
              break;
            }
            final chunk = _chunkAt(nextIndex);
            if (chunk == null) {
              break;
            }
            final source = await _audioSourceForServerChunk(
              session.id,
              nextIndex,
              chunk,
            );
            if (!_owns(session)) return;
            if (_isStreamingSession &&
                nextIndex == 0 &&
                _serverLastEnqueuedIndex < 0) {
              _isTransitioningChunks = true;
              try {
                await _onPlaylist(
                  () => _owns(session),
                  () => _player.setClips(
                    [source],
                    initialIndex: 0,
                    initialPosition: Duration.zero,
                  ),
                );
                if (!_owns(session)) return;
                await _player.play();
              } catch (_) {
                if (_owns(session)) _isTransitioningChunks = false;
                rethrow;
              }
            } else {
              // Dropped if this reading is over by its turn, so it never
              // lands in another reading's list.
              await _onPlaylist(
                () => _owns(session),
                () => _player.addClip(source),
              );
            }
            if (!_owns(session)) return;
            _serverLastEnqueuedIndex = nextIndex;
            _bufferProgress?.complete();
            _bufferProgress = null;
          }

          if (_serverWaitingForNext) {
            final currentIndex = _player.currentIndex ?? _serverCurrentIndex;
            if (_serverLastEnqueuedIndex > currentIndex) {
              _serverWaitingForNext = false;
              await _resumeServerQueueFromCompleted(currentIndex);
            }
          }
        })
        .catchError((Object error) {
          // Any audio reading, streaming or not, fails as a whole: one whose
          // first clip never lands would otherwise never end.
          _failAudioSession(session, error);
        });
    await _serverPlaylistSerial;
  }

  Future<void> _resumeServerQueueFromCompleted(int currentIndex) async {
    final session = _activeSession;
    if (session == null ||
        _player.processingState != AudioProcessingState.completed ||
        (session.seekable && !_playbackRequested)) {
      return;
    }
    final nextIndex = currentIndex + 1;
    if (nextIndex < 0 || nextIndex > _serverLastEnqueuedIndex) {
      return;
    }
    try {
      await _player.seek(Duration.zero, index: nextIndex);
      if (_activeSession?.id != session.id ||
          (session.seekable && !_playbackRequested)) {
        return;
      }
      _serverWaitingForNext = false;
      await _playQueuedAudio(session);
    } catch (error) {
      _failAudioSession(session, error);
    }
  }

  Future<AudioClip> _audioSourceForServerChunk(
    int sessionId,
    int index,
    _AudioChunk chunk,
  ) async {
    final store = clipStore;
    final uri = await store.store(
      sessionId,
      index,
      chunk.bytes,
      chunk.mimeType,
    );
    final source = AudioClip(uri: uri, tag: index);
    try {
      if (_activeSession?.seekable == true) {
        final duration = await _player.durationOf(source);
        if (_activeSession?.id == sessionId &&
            duration != null &&
            duration > Duration.zero) {
          _clipDurations[index] = duration;
        }
      }
      if (_activeSession?.id != sessionId) {
        throw StateError('Speech session ended');
      }
    } catch (_) {
      await store.release(uri);
      rethrow;
    }
    _storedClips.add((store, uri));
    return source;
  }

  Future<void> _startServerBackgroundLease(int sessionId) async {
    final leaseId = 'tts-server-$sessionId';
    _serverBackgroundLeaseId = leaseId;
    try {
      await beginBackgroundLease(leaseId);
    } catch (_) {}
  }

  Future<void> _stopServerBackgroundLease() async {
    final leaseId = _serverBackgroundLeaseId;
    _serverBackgroundLeaseId = null;
    if (leaseId == null) return;
    try {
      await endBackgroundLease(leaseId);
    } catch (_) {}
  }

  Future<void> _cleanupServerTempFiles() async {
    // Both taken before the first await: a reading that starts meanwhile
    // keeps its own files and clips.
    final files = List<File>.from(_serverTempFiles);
    _serverTempFiles.clear();
    final clips = List<(TtsClipStore, Uri)>.from(_storedClips);
    _storedClips.clear();
    for (final file in files) {
      try {
        await file.delete();
      } catch (_) {}
    }
    for (final (store, uri) in clips) {
      try {
        await store.release(uri);
      } catch (_) {}
    }
  }

  String? _deviceVoiceOf(TtsPlaybackSession? session) =>
      session?.sample == null ? _config.voice : session!.sample!.voice;

  Future<String?> _resolveServerVoice([TtsVoiceSample? sample]) async {
    final chosen = sample == null ? _config.serverVoice : sample.voice;
    final serverSelected = chosen?.trim();
    if (serverSelected != null && serverSelected.isNotEmpty) {
      return serverSelected;
    }
    final serverDefault = await _getServerDefaultVoice();
    if (serverDefault != null && serverDefault.isNotEmpty) {
      return serverDefault;
    }
    return null;
  }

  Future<String?> _getServerDefaultVoice() async => _serverDefaultVoice;

  // ===========================================================================
  // Private: Helpers
  // ===========================================================================

  bool _shouldUseServer(ServerSpeechProvider? speech) =>
      speech?.canSynthesize == true &&
      (_config.preferServer || !_deviceEngineAvailable);

  void _resetPlaybackState() {
    _currentChunkIndex = -1;
    _deviceWordBase = 0;
    _deviceWordStart = 0;
    _deviceStarted = false;
    _devicePaused = false;
    _deviceResumeAt = null;
    _serverCurrentIndex = -1;
    _serverLastEnqueuedIndex = -1;
    _serverAudioBuffer.clear();
    _clipDurations.clear();
    _prefetchDone = null;
    _bufferProgress?.complete();
    _bufferProgress = null;
    _playbackRequested = false;
    _serverWaitingForNext = false;
    _serverRecoveringMissingChunk = false;
    _serverPlaybackVoice = null;
    _serverPlaylistSerial = Future<void>.value();
    _isStreamingSession = false;
    _streamingFinalized = false;
    _streamingFedChunkCount = 0;
    _streamingSpokenText = '';
    _streamingFeedSerial = Future<void>.value();
    _streamingFeedsPending = 0;
    _deviceWaitingForStreamingChunk = false;
    _serverLastFetchScheduledIndex = -1;
    _serverFetchingIndices.clear();
    unawaited(_stopServerBackgroundLease());
    unawaited(_cleanupServerTempFiles());
  }

  void _setBufferedServerChunk(int index, _AudioChunk chunk) {
    while (_serverAudioBuffer.length <= index) {
      _serverAudioBuffer.add(null);
    }
    _serverAudioBuffer[index] = chunk;
  }

  bool _hasBufferedServerChunk(int index) {
    if (index < 0 || index >= _serverAudioBuffer.length) {
      return false;
    }
    return _serverAudioBuffer[index] != null;
  }

  _AudioChunk? _chunkAt(int index) {
    if (index < 0 || index >= _serverAudioBuffer.length) {
      return null;
    }
    return _serverAudioBuffer[index];
  }

  void _emitEvent(TtsEvent event) {
    if (!_eventController.isClosed) {
      _eventController.add(event);
    }
  }

  Future<void> _configurePreferredVoice() async {
    if (_voiceConfigured) return;
    _voiceConfigured = true;
  }
}

// =============================================================================
// Internal Types
// =============================================================================

class _AudioChunk {
  const _AudioChunk({required this.bytes, required this.mimeType});
  final Uint8List bytes;
  final String mimeType;
}

// =============================================================================
// Clip storage
// =============================================================================

/// Keeps synthesized speech where the host's player can open it.
abstract interface class TtsClipStore {
  /// Keeps [bytes] (of [mimeType]) as clip [index] of session [sessionId],
  /// and returns where the player finds it.
  Future<Uri> store(int sessionId, int index, Uint8List bytes, String mimeType);

  /// Forgets [uri], once its session is over or it failed to load.
  Future<void> release(Uri uri);
}

/// Each clip as a file under the host's temporary directory.
class TemporaryFileClipStore implements TtsClipStore {
  const TemporaryFileClipStore();

  /// The host's temporary directory: `path_provider`'s on the phone.
  static Future<Directory> Function() temporaryDirectory = () async =>
      Directory.systemTemp;

  @override
  Future<Uri> store(
    int sessionId,
    int index,
    Uint8List bytes,
    String mimeType,
  ) async {
    final tempDir = await temporaryDirectory();
    final dir = Directory(p.join(tempDir.path, 'conduit_tts', '$sessionId'));
    await dir.create(recursive: true);

    final extension = audioExtensionForMimeType(mimeType);
    final file = File(p.join(dir.path, 'chunk_$index.$extension'));
    await file.writeAsBytes(bytes, flush: true);
    return file.uri;
  }

  @override
  Future<void> release(Uri uri) => File.fromUri(uri).delete();
}

/// The file extension for speech of [mimeType].
String audioExtensionForMimeType(String mimeType) {
  final normalized = mimeType.toLowerCase();
  if (normalized.contains('mpeg') || normalized.contains('mp3')) {
    return 'mp3';
  }
  if (normalized.contains('wav')) {
    return 'wav';
  }
  if (normalized.contains('ogg')) {
    return 'ogg';
  }
  if (normalized.contains('aac')) {
    return 'aac';
  }
  if (normalized.contains('mp4') || normalized.contains('m4a')) {
    return 'm4a';
  }
  return 'audio';
}
