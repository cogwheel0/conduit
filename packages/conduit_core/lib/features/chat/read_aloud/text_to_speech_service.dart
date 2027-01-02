import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart'
    show VoiceModeSpeech;
import 'package:conduit_core/models/backend_config.dart';

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show ConduitMarkdownPreprocessor;

import 'tts_manager.dart';

export 'tts_manager.dart'
    show
        TtsCancelled,
        TtsChunkStarted,
        TtsCompleted,
        TtsError,
        TtsEvent,
        TtsPaused,
        TtsPlaybackSession,
        TtsResumed,
        TtsStarted,
        TtsWordProgress;

/// Wrapper around [TtsManager] that provides a callback-based API.
///
/// This service is used by the [TextToSpeechController] and [VoiceCallService]
/// to interact with TTS. It translates [TtsEvent]s from the manager into
/// callbacks for backward compatibility.
class TextToSpeechService implements VoiceModeSpeech {
  /// [selectedSpeech] is the selected model's server: what Settings and the
  /// buttons go by, which are there before anything is read. It never decides
  /// who is given a text ([speakAs]).
  TextToSpeechService({
    this._selectedSpeech,
    BackendConfig? backendConfig,
    Future<BackendConfig?> Function()? loadBackendConfig,
  }) : _backendConfig = backendConfig,
       _loadBackendConfig = loadBackendConfig {
    // Each reading and reply names whose server speaks it ([speakAs]).
    TtsManager.instance.setServerSpeech(null);
    TtsManager.instance.applyBackendConfig(backendConfig);

    // Listen to TTS events and route to callbacks
    _eventSubscription = TtsManager.instance.events.listen(_handleEvent);
  }

  StreamSubscription<TtsEvent>? _eventSubscription;
  bool _initialized = false;
  BackendConfig? _backendConfig;
  final Future<BackendConfig?> Function()? _loadBackendConfig;
  final ServerSpeechProvider? Function()? _selectedSpeech;

  // Callbacks
  void Function()? _onStart;
  void Function()? _onComplete;
  void Function()? _onCancel;
  void Function()? _onPause;
  void Function()? _onContinue;
  void Function(String message)? _onError;
  void Function(int sentenceIndex)? _onSentenceIndex;
  void Function(int start, int end)? _onDeviceWordProgress;

  /// Whether the service has been initialized.
  bool get isInitialized => _initialized;

  /// Whether TTS is available.
  bool get isAvailable =>
      TtsManager.instance.isAvailable || serverEngineAvailable;

  /// Whether device TTS is available.
  bool get deviceEngineAvailable => TtsManager.instance.deviceAvailable;

  /// Whether server TTS is available.
  bool get serverEngineAvailable =>
      _selectedSpeech?.call()?.canSynthesize == true;

  /// Whether the server voice is picked in Voice settings.
  bool get serverOffersVoiceChoice =>
      _selectedSpeech?.call()?.offersVoiceChoice == true;

  /// Whether server TTS is preferred and available.
  bool get prefersServerEngine {
    final config = TtsManager.instance.config;
    if (config.preferServer && TtsManager.instance.serverAvailable) {
      return true;
    }
    return !TtsManager.instance.deviceAvailable &&
        TtsManager.instance.serverAvailable;
  }

  /// Whether a server is to speak if there is one for the text: it is chosen,
  /// or the device can't.
  bool get mayUseServer =>
      TtsManager.instance.config.preferServer || !deviceEngineAvailable;

  /// Raw TTS lifecycle events for consumers that should not replace callbacks.
  @override
  Stream<TtsEvent> get events => TtsManager.instance.events;

  /// Registers callbacks for TTS lifecycle events.
  void bindHandlers({
    void Function()? onStart,
    void Function()? onComplete,
    void Function()? onCancel,
    void Function()? onPause,
    void Function()? onContinue,
    void Function(String message)? onError,
    void Function(int sentenceIndex)? onSentenceIndex,
    void Function(int start, int end)? onDeviceWordProgress,
  }) {
    _onStart = onStart;
    _onComplete = onComplete;
    _onCancel = onCancel;
    _onPause = onPause;
    _onContinue = onContinue;
    _onError = onError;
    _onSentenceIndex = onSentenceIndex;
    _onDeviceWordProgress = onDeviceWordProgress;
  }

  /// Initializes the TTS engine.
  @override
  Future<bool> initialize({
    String? deviceVoice,
    String? serverVoice,
    double speed = 1.0,
    double pitch = 1.0,
    double volume = 1.0,
    TtsEngine engine = TtsEngine.device,
  }) async {
    if (_initialized) {
      // Update config if already initialized
      await TtsManager.instance.updateConfig(
        _buildConfig(
          voice: deviceVoice,
          serverVoice: serverVoice,
          speed: speed,
          pitch: pitch,
          volume: volume,
          engine: engine,
        ),
      );
      await reloadBackendConfig();
      return isAvailable;
    }

    await TtsManager.instance.initialize(
      config: _buildConfig(
        voice: deviceVoice,
        serverVoice: serverVoice,
        speed: speed,
        pitch: pitch,
        volume: volume,
        engine: engine,
      ),
    );

    await reloadBackendConfig();

    _initialized = true;
    return isAvailable;
  }

  /// Marks playback as belonging to a voice call so device TTS uses the
  /// call's audio route instead of the media stream.
  @override
  void setVoiceCallActive(bool active) {
    TtsManager.instance.setVoiceCallActive(active);
  }

  /// Whose server says the text given to [speak] next, in the same step; the
  /// device does for none.
  void speakAs(ServerSpeechProvider? speech) =>
      TtsManager.instance.setServerSpeech(speech);

  /// Speaks the given text.
  Future<void> speak(
    String text, {
    bool seekable = false,
    TtsVoiceSample? sample,
  }) async {
    if (text.trim().isEmpty) {
      throw ArgumentError('Cannot speak empty text');
    }

    if (!_initialized) {
      await initialize();
    }

    await TtsManager.instance.speak(text, seekable: seekable, sample: sample);
  }

  bool get canSeek => TtsManager.instance.canSeek;
  Duration? get playbackPosition => TtsManager.instance.playbackPosition;
  Duration? get playbackDuration => TtsManager.instance.playbackDuration;
  ({int index, Duration position, Duration duration})? get chunkProgress =>
      TtsManager.instance.chunkProgress;
  bool get reportsSpokenWords => TtsManager.instance.reportsSpokenWords;
  Future<Duration?> seekRelative(Duration offset) =>
      TtsManager.instance.seekRelative(offset);
  Future<Duration?> seekTo(Duration position) =>
      TtsManager.instance.seekTo(position);

  /// Whether the reading can move from sentence to sentence; see
  /// [TtsManager.canSeekChunks].
  bool get canSeekChunks => TtsManager.instance.canSeekChunks;

  /// The sentence the reading is at, or -1.
  int get currentChunkIndex => TtsManager.instance.currentChunkIndex;

  /// Moves the reading to the start of sentence [index].
  Future<int?> seekToChunk(int index) => TtsManager.instance.seekToChunk(index);

  /// Starts an incremental TTS session for streaming assistant responses.
  @override
  Future<void> startStreamingTts({
    bool again = false,
    ServerSpeechProvider? speaker,
  }) async {
    if (!_initialized) {
      await initialize();
    }
    // The manager takes it with the call right after.
    if (!again) TtsManager.instance.setServerSpeech(speaker);
    // How that server speaks. The message this answers waits for nothing.
    if (speaker != null && _backendConfig == null) {
      unawaited(reloadBackendConfig().catchError((Object _) {}));
    }
    await TtsManager.instance.startStreaming(again: again);
  }

  /// Feeds the accumulated assistant response into the active streaming TTS.
  @override
  Future<void> feedStreamingText(String accumulatedText) async {
    if (!_initialized) {
      await initialize();
    }
    await TtsManager.instance.feedStreamingText(
      ConduitMarkdownPreprocessor.replyToSpeak(accumulatedText, growing: true),
    );
  }

  @override
  Future<void> sayAside(String text) => TtsManager.instance.sayAside(text);

  /// Finalizes the active streaming TTS session with all of the reply.
  @override
  Future<void> finishStreamingTts({required String finalText}) async {
    await TtsManager.instance.finishStreaming(
      finalText: ConduitMarkdownPreprocessor.replyToSpeak(
        finalText,
        growing: false,
      ),
    );
  }

  /// Cancels an active streaming TTS session.
  @override
  Future<void> stopStreamingTts() async {
    await TtsManager.instance.stopStreaming();
  }

  /// Pauses the current playback.
  @override
  Future<void> pause() async {
    await TtsManager.instance.pause();
  }

  /// Resumes paused playback.
  @override
  Future<void> resume() async {
    await TtsManager.instance.resume();
  }

  /// Stops the current playback.
  @override
  Future<void> stop() async {
    await TtsManager.instance.stop();
  }

  /// Disposes the service.
  Future<void> dispose() async {
    await _eventSubscription?.cancel();
    _eventSubscription = null;

    // Reset the singleton state for next session
    await TtsManager.instance.reset();
  }

  /// Updates TTS settings.
  Future<void> updateSettings({
    Object? voice = const _NotProvided(),
    Object? serverVoice = const _NotProvided(),
    double? speed,
    double? pitch,
    double? volume,
    TtsEngine? engine,
  }) async {
    final current = TtsManager.instance.config;

    await TtsManager.instance.updateConfig(
      _buildConfig(
        voice: voice is _NotProvided ? current.voice : voice as String?,
        serverVoice: serverVoice is _NotProvided
            ? current.serverVoice
            : serverVoice as String?,
        speed: speed ?? current.speed,
        pitch: pitch ?? current.pitch,
        volume: volume ?? current.volume,
        engine: engine != null
            ? (engine == TtsEngine.server ? TtsEngine.server : TtsEngine.device)
            : (current.preferServer ? TtsEngine.server : TtsEngine.device),
      ),
    );
  }

  /// Gets available voices from the device TTS engine.
  Future<List<Map<String, dynamic>>> getAvailableVoices() async {
    final config = TtsManager.instance.config;
    if (!_initialized) {
      await initialize(
        deviceVoice: config.voice,
        serverVoice: config.serverVoice,
        speed: config.speed,
        pitch: config.pitch,
        volume: config.volume,
        engine: config.preferServer ? TtsEngine.server : TtsEngine.device,
      );
    }

    if (config.preferServer && serverEngineAvailable) {
      return _getServerVoices();
    }

    return TtsManager.instance.getDeviceVoices();
  }

  @override
  List<String> splitReplyForSpeech(String text) => splitTextForSpeech(
    ConduitMarkdownPreprocessor.replyToSpeak(text, growing: false),
  );

  /// Splits text into chunks for TTS playback.
  List<String> splitTextForSpeech(String text, {bool seekable = false}) {
    return TtsManager.instance.splitTextForSpeech(text, seekable: seekable);
  }

  /// Applies updated backend defaults from cached backend config.
  void setBackendConfig(BackendConfig? config) {
    _backendConfig = config;
    TtsManager.instance.applyBackendConfig(config);
  }

  /// Reloads backend config so TTS uses current server audio settings.
  Future<void> reloadBackendConfig({bool forSettings = false}) async {
    if (!_shouldLoadBackendConfig(forSettings: forSettings)) {
      return;
    }

    final loader = _loadBackendConfig;
    final config = loader != null ? await loader() : null;
    if (config != null) {
      setBackendConfig(config);
    }
  }

  /// Synthesizes a single chunk of text to audio (server TTS only).
  Future<SpeechAudioChunk> synthesizeServerSpeechChunk(String text) async {
    final result = await TtsManager.instance.synthesizeChunk(text);
    return SpeechAudioChunk(bytes: result.bytes, mimeType: result.mimeType);
  }

  void _handleEvent(TtsEvent event) {
    switch (event) {
      case TtsStarted():
        _onStart?.call();
      case TtsChunkStarted(:final chunkIndex):
        _onSentenceIndex?.call(chunkIndex);
      case TtsWordProgress(:final start, :final end):
        _onDeviceWordProgress?.call(start, end);
      case TtsCompleted():
        _onComplete?.call();
      case TtsCancelled():
        _onCancel?.call();
      case TtsPaused():
        _onPause?.call();
      case TtsResumed():
        _onContinue?.call();
      case TtsError(:final message):
        _onError?.call(message);
    }
  }

  TtsConfig _buildConfig({
    required String? voice,
    required String? serverVoice,
    required double speed,
    required double pitch,
    required double volume,
    required TtsEngine engine,
  }) {
    final current = TtsManager.instance.config;
    return TtsConfig(
      voice: voice,
      serverVoice: serverVoice,
      splitOn: _resolveSplitOn(current.splitOn),
      speed: speed,
      pitch: pitch,
      volume: volume,
      preferServer: engine == TtsEngine.server,
    );
  }

  String _resolveSplitOn(String fallback) {
    return switch (_backendConfig?.ttsSplitOn?.trim()) {
      TtsManager.splitOnParagraphs => TtsManager.splitOnParagraphs,
      TtsManager.splitOnNone => TtsManager.splitOnNone,
      null || '' => fallback,
      _ => TtsManager.splitOnPunctuation,
    };
  }

  Future<List<Map<String, dynamic>>> _getServerVoices() async {
    final voices = _backendConfig?.ttsVoices ?? const <BackendTtsVoice>[];
    if (voices.isNotEmpty) {
      return voices
          .map(
            (voice) => {
              'id': voice.id,
              'name': voice.name,
              if (voice.locale != null) 'locale': voice.locale,
            },
          )
          .toList(growable: false);
    }

    await reloadBackendConfig(forSettings: true);
    final reloadedVoices =
        _backendConfig?.ttsVoices ?? const <BackendTtsVoice>[];
    return reloadedVoices
        .map(
          (voice) => {
            'id': voice.id,
            'name': voice.name,
            if (voice.locale != null) 'locale': voice.locale,
          },
        )
        .toList(growable: false);
  }

  bool _shouldLoadBackendConfig({required bool forSettings}) =>
      forSettings || prefersServerEngine;
}

/// Marker class to distinguish "not provided" from null.
class _NotProvided {
  const _NotProvided();
}

/// Audio chunk for server TTS synthesis.
class SpeechAudioChunk {
  const SpeechAudioChunk({required this.bytes, required this.mimeType});

  final Uint8List bytes;
  final String mimeType;
}
