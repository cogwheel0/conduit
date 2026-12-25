import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/services/server_vad_recorder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'capture_ports.dart';
import 'recorder_ownership.dart';
import 'voice_routing.dart';

part 'native_recognition.dart';

/// Lightweight locale representation used across the UI.
class LocaleName {
  final String localeId;
  final String name;
  const LocaleName(this.localeId, this.name);
}

/// Optional recovery for composer dictation. Voice calls never install this sink.
class VoiceInputRecording {
  const VoiceInputRecording({
    required this.add,
    required this.close,
    this.prepare,
    this.capturesAudio = true,
  });

  final void Function(Uint8List pcm) add;
  final Future<void> Function() close;
  final Future<void> Function()? prepare;
  final bool capturesAudio;
}

abstract class VoiceCapture implements VoiceModeInput {
  static const int _vadSampleRate = 16000;
  static const int _vadFrameSamples = 512;
  static const int _minVadRedemptionFrames = 4;
  static const int _maxVadRedemptionFrames =
      ((SettingsService.maxVoiceSilenceDurationMs * _vadSampleRate) +
          (_vadFrameSamples * 1000) -
          1) ~/
      (_vadFrameSamples * 1000);
  static const int _vadPreSpeechPadFrames = 16;
  static const int _vadMinSpeechFrames = 8;
  // About half a second of audio after the last frame scored as speech, so
  // words trailing off quietly stay in the recording.
  static const int _vadEndSpeechPadFrames = 16;
  static const double _vadPositiveSpeechThreshold = 0.6;
  static const double _vadNegativeSpeechThreshold = 0.35;
  static const Duration _localeFetchTimeout = Duration(seconds: 2);
  static const Duration _defaultVadDisposeCooldown = Duration(
    milliseconds: 140,
  );
  static const Duration _localRecognitionMaxDuration = Duration(minutes: 5);

  /// How long a server listen waits without hearing speech before it ends.
  static const Duration _defaultServerNoSpeechTimeout = Duration(seconds: 90);

  /// The longest server recording. It bounds the audio held in memory, and
  /// ten minutes of 16 kHz WAV still fits Open WebUI's 20 MiB upload. What
  /// was said by then is transcribed, not dropped.
  static const Duration _defaultServerRecordingMaxDuration = Duration(
    minutes: 10,
  );
  static const Duration _nativeDictationFinalSettleDelay = Duration(
    milliseconds: 900,
  );
  VoiceActivityPort? _vadHandler;
  ServerVadRecorderSession? _serverVadRecorderSession;
  final NativeSpeechPort _nativeStt;
  VoiceInputRecording? _recording;
  final ServerSpeechProvider? Function() _serverSpeech;
  final Ref? _ref;
  final AudioCapturePort Function() _serverVadRecorderFactory;
  final VoiceActivityPort Function() _vadHandlerFactory;
  final Duration _serverNoSpeechTimeout;
  final Duration _serverRecordingMaxDuration;
  final Duration _vadDisposeCooldown;
  bool _isInitialized = false;
  bool _didAttemptLocalInitialization = false;
  bool _isListening = false;
  bool _localSttAvailable = false;
  bool _nativeLocalSttAvailable = false;
  bool _localSttActive = false;
  SttPreference _preference = SttPreference.deviceOnly;
  bool _usingServerStt = false;

  /// The server a listen chose to transcribe with, kept for all of it: a
  /// recording only ever goes to the chat it was made in.
  ServerSpeechProvider? _listeningSpeech;
  bool _usingNativeLocalStt = false;
  bool _nativeCaptureDetachedForResponseWait = false;
  bool _nativeAccumulateResultsForCurrentListen = true;
  bool _holdServerRecorderForResponseWait = false;
  int _listenGeneration = 0;
  String? _configuredLocaleId;
  String? _selectedLocaleId;
  List<LocaleName> _locales = const [];
  bool _usingFallbackLocales = false;
  Future<void>? _startingLocalStt;
  Future<Stream<String>>? _startListeningInFlight;

  /// Why the last start never listened ([_NativeRecognition._failStart]).
  Object? _startFailure;

  /// Counts stops asked for through [stopListening]. A start asked for
  /// before the latest of them is cancelled rather than opened.
  int _stopRequests = 0;

  /// [_stopRequests] when the start in flight was asked for.
  int _startListeningInFlightStopRequests = 0;

  /// Stops still ending a listen, server transcription included.
  final Set<Future<void>> _stopsInFlight = <Future<void>>{};
  StreamController<String>? _textStreamController;
  StreamController<VoiceTranscriptEvent>? _transcriptEventController;
  String _currentText = '';

  /// Whether this listen heard any words, though its caption may since have
  /// been cleared.
  bool _heardWords = false;
  bool _receivedFinalResult = false;
  bool _completedTranscriptIsSendable = false;

  /// Whether the last words of this listen came as final ones.
  bool _endsFinal = false;

  /// Whether this listen ran into its time limit, perhaps in mid-sentence.
  bool _cutOff = false;

  /// Whether a stop ended this listen: its recognizer finishes no more words.
  bool _stopAsked = false;
  StreamController<int>? _intensityController;
  final StreamController<Object> _responseCaptureFailureController =
      StreamController<Object>.broadcast();
  @override
  Stream<Object> get responseCaptureFailures =>
      _responseCaptureFailureController.stream;
  @override
  Stream<int> get intensityStream =>
      _intensityController?.stream ?? const Stream<int>.empty();
  int _lastIntensity = 0;
  Timer? _intensityDecayTimer;
  List<double>? _vadPendingSamples;

  Stream<String> get textStream =>
      _textStreamController?.stream ?? const Stream<String>.empty();
  Stream<VoiceTranscriptEvent> get transcriptEvents =>
      _transcriptEventController?.stream ??
      const Stream<VoiceTranscriptEvent>.empty();
  Timer? _autoStopTimer;

  /// Ends a server listen that has heard no speech for
  /// [_serverNoSpeechTimeout]; see [_armNoSpeechTimer].
  Timer? _noSpeechTimer;
  final Stopwatch _sinceServerSpeech = Stopwatch();
  StreamSubscription<List<double>>? _vadSpeechEndSub;
  StreamSubscription<({double isSpeech, double notSpeech, List<double> frame})>?
  _vadFrameSub;
  StreamSubscription<String>? _vadErrorSub;
  StreamSubscription<NativeSttEvent>? _nativeSttSub;
  Timer? _nativeDictationSettleTimer;

  PhoneVoiceHost get host;
  bool get isSupportedPlatform => host.supportsSpeech;
  @protected
  bool get usesAutomaticNativeLanguage => host.automaticLanguage;
  @protected
  bool get supportsNativeResponseWaitCapture => host.holdCaptureBetweenTurns;
  @protected
  bool get holdsServerRecorderForResponseWait => host.holdCaptureBetweenTurns;
  @protected
  String get deviceLocaleTag;
  bool get isSimulator;
  void onCaptureStarted();
  void onTranscribing(bool value);
  bool isDisposedRecorderError(Object error);

  /// [error] of the device's recognizer as it started, or what the host knows
  /// it to be ([VoiceInputSpeechRefusedException]).
  Future<Object> nameStartFailure(Object error) async => error;
  @override
  bool get hasServerStt => _serverSpeech()?.canTranscribe == true;
  bool get recordingRecoverySupported =>
      !_usingNativeLocalStt || _nativeStt.audioRecoverySupported;

  final Set<Future<void>> _activeTranscriptions = <Future<void>>{};
  SttPreference get preference => _preference;

  DictationRoute get _route => dictationRoute(
    preference: _preference,
    serverAvailable: hasServerStt,
    deviceAvailable: _localSttAvailable,
  );

  @override
  bool get prefersServerOnly => _route == DictationRoute.server;
  bool get prefersDeviceOnly => !prefersServerOnly;
  final RecorderOwnership _ownership;
  static ServerSpeechProvider? _noServerSpeech() => null;

  /// [serverSpeech] returns the selected chat's backend speech each time it
  /// is needed, so a change of model or backend applies to the next use.
  VoiceCapture({
    ServerSpeechProvider? Function()? serverSpeech,
    Ref? ref,
    required NativeSpeechPort nativeStt,
    AudioCapturePort Function()? serverVadRecorderFactory,
    required VoiceActivityPort Function() vadHandlerFactory,
    Duration serverNoSpeechTimeout = _defaultServerNoSpeechTimeout,
    Duration serverRecordingMaxDuration = _defaultServerRecordingMaxDuration,
    Duration vadDisposeCooldown = _defaultVadDisposeCooldown,
  }) : _serverSpeech = serverSpeech ?? _noServerSpeech,
       _ref = ref,
       _nativeStt = nativeStt,
       _ownership = ref?.read(recorderOwnershipProvider) ?? RecorderOwnership(),
       _serverVadRecorderFactory =
           serverVadRecorderFactory ?? AudioCapturePort.hostFactory,
       _vadHandlerFactory = vadHandlerFactory,
       _serverNoSpeechTimeout = serverNoSpeechTimeout,
       _serverRecordingMaxDuration = serverRecordingMaxDuration,
       _vadDisposeCooldown = vadDisposeCooldown;

  void updatePreference(SttPreference preference) {
    _preference = preference;
  }

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async {
    if (!isSupportedPlatform) return false;
    final deviceTag = deviceLocaleTag;
    _ensureFallbackLocale(deviceTag);
    _resolveSelectedLocale(deviceTag);

    if (isSimulator) {
      _localSttAvailable = false;
      _didAttemptLocalInitialization = true;
      _isInitialized = true;
      return true;
    }

    final shouldPrepareLocalStt = forceLocalStt || !prefersServerOnly;
    if (shouldPrepareLocalStt && !_didAttemptLocalInitialization) {
      await _loadLocales(deviceTag);
      await _initializeNativeLocalStt();
      _localSttAvailable = _nativeLocalSttAvailable;
      _didAttemptLocalInitialization = true;
    }

    _isInitialized = true;
    return true;
  }

  Future<void> _initializeNativeLocalStt() async {
    if (!_nativeStt.isSupportedPlatform) {
      _nativeLocalSttAvailable = false;
      return;
    }

    try {
      final availability = await _nativeStt.checkAvailability(
        // Android treats null as an automatic-language request when the
        // installed recognizer can prove that switching is supported. Other
        // platforms use the closest supported system locale selected below.
        localeId: _selectedLocaleId,
        allowOnlineFallback: false,
      );
      _nativeLocalSttAvailable = availability.available;
      if (availability.available) {
        DebugLogger.info(
          'native-stt-available',
          scope: 'voice/stt',
          data: {'engine': availability.engine ?? 'unknown'},
        );
      } else if (availability.reason != null) {
        DebugLogger.info(
          'native-stt-unavailable',
          scope: 'voice/stt',
          data: {'reason': availability.reason},
        );
      }
    } catch (error) {
      DebugLogger.warning(
        'native-stt-availability-failed',
        scope: 'voice/stt',
        data: {'error': error},
      );
      _nativeLocalSttAvailable = false;
    }
  }

  @override
  bool get isListening => _isListening;
  bool get isAvailable =>
      _isInitialized && _route != DictationRoute.unavailable;
  @override
  bool get hasLocalStt => _localSttAvailable;
  @override
  bool get isUsingNativeLocalStt => _usingNativeLocalStt;
  @override
  bool get willUseNativeLocalStt =>
      _nativeLocalSttAvailable && !prefersServerOnly;
  @override
  bool get isHoldingServerRecorderForResponse =>
      _serverVadRecorderSession?.isHoldingForResponse == true;
  @override
  bool get lastCompletedTranscriptSendable => _completedTranscriptIsSendable;

  /// Whether the last listen ended with all of its words: by a stop asked for,
  /// or with none still being recognized, and no time limit cut it off.
  bool get heardToTheEnd =>
      !_cutOff &&
      (_stopAsked && !_discardOnStop && _currentText.trim().isNotEmpty ||
          _completedTranscriptIsSendable && _endsFinal);
  bool get localeMetadataIncomplete => _usingFallbackLocales;

  /// Checks if on-device STT is properly supported.
  Future<bool> checkOnDeviceSupport() async {
    if (!isSupportedPlatform) return false;
    if (!_isInitialized || !_didAttemptLocalInitialization) {
      final initialized = await initialize(forceLocalStt: true);
      if (!initialized) return false;
    }
    return _nativeLocalSttAvailable;
  }

  /// Test method to verify on-device STT functionality.
  Future<String> testOnDeviceStt() async {
    final owner = Object();
    if (!_ownership.acquire(RecorderUse.dictation, owner)) {
      return 'Microphone already in use';
    }
    try {
      await initialize(forceLocalStt: true);

      if (!_localSttAvailable) {
        return 'Local STT not available. Available: $_localSttAvailable';
      }

      final hasMic = await checkPermissions();
      if (!hasMic) {
        return 'Microphone permission not granted';
      }

      final availability = await _nativeStt.checkAvailability(
        localeId: _selectedLocaleId,
        allowOnlineFallback: false,
      );
      if (!availability.available) {
        return 'Native on-device STT unavailable: '
            '${availability.reason ?? 'unknown reason'}';
      }

      await _nativeStt.startListening(
        localeId: _selectedLocaleId,
        emitPartialResults: false,
        accumulateResults: false,
        allowOnlineFallback: false,
      );
      await Future.delayed(const Duration(milliseconds: 100));
      await _nativeStt.stopListening();

      return 'On-device STT test completed successfully. '
          'Engine: ${availability.engine ?? 'unknown'}, '
          'Selected locale: $_selectedLocaleId';
    } catch (e) {
      return 'On-device STT test failed: $e';
    } finally {
      _ownership.release(owner);
    }
  }

  String? get selectedLocaleId => _selectedLocaleId;
  List<LocaleName> get locales => _locales;

  void setLocale(String? localeId) {
    final normalized = SettingsService.normalizeVoiceLocaleId(localeId);
    if (_configuredLocaleId == normalized) {
      return;
    }

    _configuredLocaleId = normalized;
    _resolveSelectedLocale(deviceLocaleTag);
    _didAttemptLocalInitialization = false;
    _isInitialized = false;
    _nativeLocalSttAvailable = false;
    _localSttAvailable = false;
  }

  void _resolveSelectedLocale(
    String deviceTag, {
    String? nativeSystemLocaleId,
  }) {
    if (_configuredLocaleId == SettingsService.voiceLocaleSystemDefault) {
      _selectedLocaleId =
          SettingsService.normalizeVoiceLocaleId(deviceTag) ??
          deviceTag.replaceAll('_', '-');
      return;
    }
    if (_configuredLocaleId != null || usesAutomaticNativeLanguage) {
      _selectedLocaleId = _configuredLocaleId;
      return;
    }

    final systemTag = nativeSystemLocaleId?.trim();
    _selectedLocaleId = _matchLocale(
      systemTag == null || systemTag.isEmpty ? deviceTag : systemTag,
    ).localeId;
  }

  Future<void> _loadLocales(String deviceTag) async {
    _ensureFallbackLocale(deviceTag);
    try {
      final nativeLocales = await _nativeStt
          .getLocales(deviceLocaleId: deviceTag)
          .timeout(
            _localeFetchTimeout,
            onTimeout: () =>
                const NativeSttLocales(locales: <NativeSttLocale>[]),
          );
      if (nativeLocales.locales.isEmpty) {
        return;
      }

      _locales = nativeLocales.locales
          .map((loc) => LocaleName(loc.localeId, loc.name))
          .toList();
      _usingFallbackLocales = false;
      _resolveSelectedLocale(
        deviceTag,
        nativeSystemLocaleId: nativeLocales.systemLocaleId,
      );

      DebugLogger.info(
        'native-stt-locales-loaded',
        scope: 'voice/stt',
        data: {
          'deviceLocale': deviceTag,
          'systemLocale': nativeLocales.systemLocaleId,
          'localeCount': _locales.length,
          'automaticLanguage': _selectedLocaleId == null,
        },
      );
    } catch (_) {
      // Some engines may not support locale listing
    }
  }

  void _ensureFallbackLocale(String deviceTag) {
    if (_locales.isNotEmpty) {
      return;
    }
    _usingFallbackLocales = true;
    if (deviceTag.isEmpty) {
      _locales = const [LocaleName('en_US', 'en_US')];
      return;
    }
    _locales = [LocaleName(deviceTag, deviceTag)];
  }

  LocaleName _matchLocale(String deviceTag) {
    if (_locales.isEmpty) {
      return const LocaleName('en_US', 'en_US');
    }
    final normalizedDevice = deviceTag.toLowerCase();
    for (final locale in _locales) {
      if (locale.localeId.toLowerCase() == normalizedDevice) {
        return locale;
      }
    }
    final parts = normalizedDevice.split(RegExp('[-_]'));
    final primary = parts.isNotEmpty ? parts.first : normalizedDevice;
    for (final locale in _locales) {
      final normalizedLocale = locale.localeId.toLowerCase();
      if (normalizedLocale == primary ||
          normalizedLocale.startsWith('$primary-') ||
          normalizedLocale.startsWith('${primary}_')) {
        return locale;
      }
    }
    return _locales.first;
  }

  void _reportRecognitionError(Object error) {
    if (_discardOnStop) return;
    final textController = _textStreamController;
    if (textController != null && !textController.isClosed) {
      textController.addError(error);
    }
    final transcriptController = _transcriptEventController;
    if (transcriptController != null && !transcriptController.isClosed) {
      transcriptController.addError(error);
    }
  }

  VoiceInputRecording? _composer;

  /// Bind the Stop and Cancel actions to this sink. A stale editor or
  /// lock-screen activity must never stop another owner's microphone.
  Future<Stream<String>> beginComposer(VoiceInputRecording sink) async {
    if (_ownership.use != null) {
      throw const RecorderBusy();
    }
    _composer = sink;
    try {
      return await beginListening(recording: sink);
    } catch (_) {
      if (identical(_composer, sink)) _composer = null;
      rethrow;
    }
  }

  Future<void> endComposer(
    VoiceInputRecording sink, {
    bool cancel = false,
  }) async {
    if (!identical(_composer, sink)) return;
    try {
      if (cancel) {
        await cancelListening();
      } else {
        await stopListening();
      }
    } finally {
      if (identical(_composer, sink)) _composer = null;
    }
  }

  void _releaseIfIdle() {
    if (_isListening ||
        _startListeningInFlight != null ||
        _stopsInFlight.isNotEmpty ||
        isHoldingServerRecorderForResponse ||
        _nativeCaptureDetachedForResponseWait) {
      return;
    }
    if (_ownership.owns(this)) _composer = null;
    _ownership.release(this);
  }

  @visibleForTesting
  Future<Stream<String>> startListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    if (!_ownership.owns(this) &&
        !_ownership.acquire(
          recording == null ? RecorderUse.dictation : RecorderUse.composer,
          this,
        )) {
      throw const RecorderBusy();
    }
    return _startListening(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: nativeAccumulateResults,
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
      recording: recording,
    );
  }

  Future<Stream<String>> _startListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    final stopRequests = _stopRequests;
    var inFlight = _startListeningInFlight;
    while (inFlight != null) {
      if (_startListeningInFlightStopRequests == stopRequests) {
        return inFlight;
      }
      // A stop has cancelled that start, so it will come back empty; start
      // afresh once it has.
      await inFlight;
      inFlight = _startListeningInFlight;
    }

    final startFuture = _startListeningInternal(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: nativeAccumulateResults,
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
      stopRequests: stopRequests,
      recording: recording,
    );
    _startListeningInFlight = startFuture;
    _startListeningInFlightStopRequests = stopRequests;
    try {
      return await startFuture;
    } finally {
      if (identical(_startListeningInFlight, startFuture)) {
        _startListeningInFlight = null;
        _releaseIfIdle();
      }
    }
  }

  Future<Stream<String>> _startListeningInternal({
    required bool iosAudioSessionManagedExternally,
    required bool nativeAccumulateResults,
    required bool holdServerRecorderForResponseWait,
    required int stopRequests,
    required VoiceInputRecording? recording,
  }) async {
    if (!_isInitialized) {
      throw Exception('Voice input not initialized');
    }
    // The chat may now be one whose backend cannot transcribe, which needs
    // the device recognition a server-only start skipped.
    if (!prefersServerOnly && !_didAttemptLocalInitialization) {
      await initialize();
    }

    if (_startingLocalStt != null) {
      try {
        await _startingLocalStt;
      } catch (_) {}
    }

    final speech = _serverSpeech();
    final route = dictationRoute(
      preference: _preference,
      serverAvailable: speech?.canTranscribe == true,
      deviceAvailable: _localSttAvailable,
    );
    final shouldUseLocal = route == DictationRoute.device;
    final shouldUseServer = route == DictationRoute.server;

    if (_isListening) {
      await _stopListening();
    }
    // A stop still waiting for the server writes its transcript to the
    // streams and then closes them; let it finish before this listen opens
    // new ones.
    if (_stopsInFlight.isNotEmpty) {
      await Future.wait(_stopsInFlight.toList());
    }
    final resumeHeldServerRecorder =
        shouldUseServer && isHoldingServerRecorderForResponse;
    if (!resumeHeldServerRecorder && isHoldingServerRecorderForResponse) {
      await _stopListening();
    }
    if (!shouldUseLocal && _nativeCaptureDetachedForResponseWait) {
      await _stopNativeLocalStt();
    }
    // A stop asked for while this start waited cancels it.
    if (stopRequests != _stopRequests) {
      return const Stream<String>.empty();
    }
    final listenGeneration = ++_listenGeneration;
    _startFailure = null;
    _discardOnStop = false;
    _recording = recording;

    _textStreamController = StreamController<String>.broadcast();
    _transcriptEventController =
        StreamController<VoiceTranscriptEvent>.broadcast();
    _currentText = '';
    _heardWords = false;
    _isListening = true;
    _receivedFinalResult = false;
    _completedTranscriptIsSendable = false;
    _endsFinal = _cutOff = _stopAsked = false;
    _cancelNativeDictationSettle();
    _intensityController = StreamController<int>.broadcast();
    _lastIntensity = 0;
    _usingServerStt = false;
    _nativeAccumulateResultsForCurrentListen = nativeAccumulateResults;
    _holdServerRecorderForResponseWait = holdServerRecorderForResponseWait;

    try {
      await recording?.prepare?.call();
    } catch (_) {
      await _stopListening();
      rethrow;
    }
    if (listenGeneration != _listenGeneration || !_isListening) {
      await recording?.close();
      return const Stream<String>.empty();
    }

    // Android may first wait for a headset. iOS mutes haptics once it records.
    if (host != PhoneVoiceHost.android) onCaptureStarted();
    _startIntensityDecayTimer();

    if (shouldUseLocal) {
      _autoStopTimer?.cancel();
      _autoStopTimer = Timer(_localRecognitionMaxDuration, () {
        if (!_isListening) return;
        _cutOff = true;
        unawaited(_stopListening());
      });
      try {
        await _startLocalRecognition(
          allowOnlineFallback: !prefersDeviceOnly,
          iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
          nativeAccumulateResults: nativeAccumulateResults,
        );
      } catch (error) {
        // A stop is still waiting for this start, which did not fail.
        if (listenGeneration != _listenGeneration) {
          return _textStreamController?.stream ?? const Stream<String>.empty();
        }
        return _failStart(await nameStartFailure(_nameNativeFailure(error)));
      }
    } else if (shouldUseServer) {
      _usingServerStt = true;
      _listeningSpeech = speech;
      _autoStopTimer?.cancel();
      // Speech still in progress at the cap is transcribed with the rest. A
      // call holds its recorder, as it does when a pause ends speech.
      _autoStopTimer = Timer(_serverRecordingMaxDuration, () {
        if (_isListening) {
          _cutOff = true;
          unawaited(
            _stopListening(
              holdServerRecorderForResponseWait:
                  _holdServerRecorderForResponseWait,
            ),
          );
        }
      });
      Future(() async {
        try {
          final resumed =
              resumeHeldServerRecorder &&
              await _resumeHeldServerRecording(
                listenGeneration: listenGeneration,
              );
          if (!resumed) {
            await _startServerRecording(
              iosAudioSessionManagedExternally:
                  iosAudioSessionManagedExternally,
              listenGeneration: listenGeneration,
            );
          }
        } catch (error) {
          if (!_isListening || listenGeneration != _listenGeneration) return;
          _reportRecognitionError(error);
          await _stopListening();
        }
      });
    } else {
      return _failStart(
        VoiceInputUnavailableException(
          prefersServerOnly
              ? 'Server speech-to-text is not configured'
              : 'On-device speech recognition required but unavailable',
        ),
      );
    }

    return _textStreamController?.stream ?? const Stream<String>.empty();
  }

  /// Centralized entry point to begin voice recognition.
  /// Ensures initialization and microphone permission before starting.
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    return _begin(
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: nativeAccumulateResults,
      holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
      recording: recording,
      use: recording == null ? RecorderUse.dictation : RecorderUse.composer,
    );
  }

  Future<Stream<String>> _begin({
    required bool iosAudioSessionManagedExternally,
    required bool nativeAccumulateResults,
    required bool holdServerRecorderForResponseWait,
    required RecorderUse use,
    VoiceInputRecording? recording,
  }) async {
    final borrowedCall =
        use == RecorderUse.call && _ownership.use == RecorderUse.call;
    if (!borrowedCall &&
        (_ownership.use != null || !_ownership.acquire(use, this))) {
      throw const RecorderBusy();
    }
    final request = _stopRequests;
    try {
      await initialize();
      if (request != _stopRequests) return const Stream.empty();
      // For on-device STT we preflight the microphone permission so we can
      // fail fast with a clear error before starting any recognition.
      //
      // For server-only STT we skip the preflight check and let the VAD /
      // recording pipeline request or validate permissions as needed. This
      // avoids false negatives from the lightweight probe and prevents
      // blocking server STT when the platform would otherwise allow it.
      if (!prefersServerOnly) {
        final hasMic = await checkPermissions();
        if (!hasMic) {
          throw const VoiceInputMicrophoneRefusedException();
        }
      }
      if (request != _stopRequests) return const Stream.empty();
      return await _startListening(
        iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
        nativeAccumulateResults: nativeAccumulateResults,
        holdServerRecorderForResponseWait: holdServerRecorderForResponseWait,
        recording: recording,
      );
    } finally {
      if (request == _stopRequests) _releaseIfIdle();
    }
  }

  @override
  Future<Stream<VoiceTranscriptEvent>> beginListeningEvents({
    bool iosAudioSessionManagedExternally = false,
  }) async {
    final request = _stopRequests;
    await _begin(
      use: RecorderUse.call,
      iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
      nativeAccumulateResults: false,
      holdServerRecorderForResponseWait: holdsServerRecorderForResponseWait,
    );
    // A start that was cancelled never failed: the failure is an earlier one's.
    if (_startFailure case final error? when request == _stopRequests) {
      throw error;
    }
    return transcriptEvents;
  }

  @override
  Future<void> stopListening() async {
    ++_stopRequests;
    if (_isListening && _stopsInFlight.isEmpty) _stopAsked = true;
    await _stopListening();
    _releaseIfIdle();
  }

  /// Whether the stop under way keeps nothing of what was heard.
  bool _discardOnStop = false;

  /// Stops listening and keeps nothing of what was heard: the server
  /// engine's audio is not sent to be transcribed, and no words come,
  /// whoever listens for them.
  Future<void> cancelListening() async {
    _discardOnStop = true;
    await stopListening();
  }

  /// Prepares the current recognizer for a response-wait handoff. Returns true
  /// when the live server recorder already owns discard-only capture.
  @override
  Future<bool> prepareResponseWaitHandoff() async {
    final handoff = responseCapture(
      serverHeld: isHoldingServerRecorderForResponse,
      nativeDetached: _nativeCaptureDetachedForResponseWait,
      nativeActive: _usingNativeLocalStt,
      supportsHandoff: supportsNativeResponseWaitCapture,
    );
    if (handoff == ResponseCapture.heldServer) return true;
    if (handoff == ResponseCapture.detachedNative) return false;
    if (handoff == ResponseCapture.detachNative) {
      ++_listenGeneration;
      _autoStopTimer?.cancel();
      _autoStopTimer = null;
      _cancelNativeDictationSettle();
      _intensityDecayTimer?.cancel();
      _intensityDecayTimer = null;
      _isListening = false;
      // With no wait in between: a stop during the ones below must still find
      // a recognizer to stop.
      _nativeCaptureDetachedForResponseWait = true;
      _localSttActive = false;
      _usingNativeLocalStt = false;
      _completedTranscriptIsSendable =
          !_discardOnStop &&
          _currentText.trim().isNotEmpty &&
          _receivedFinalResult;
      final nativeSubscription = _nativeSttSub;
      _nativeSttSub = null;
      await nativeSubscription?.cancel();
      if (_nativeCaptureDetachedForResponseWait) {
        await _nativeStt.detachListeningEvents();
      }
      await _closeControllers();
      return false;
    }

    await stopListening();
    return false;
  }

  Future<void> _stopListening({
    bool holdServerRecorderForResponseWait = false,
  }) async {
    final generation = ++_listenGeneration;
    if (!_isListening) {
      // Earlier stops may still be waiting for the server's transcript.
      // Closing the streams under them would lose the text (#822), so wait
      // for them while anything still listens for that text.
      if (_stopsInFlight.isNotEmpty && _hasTranscriptConsumer) {
        await Future.wait(_stopsInFlight.toList());
        // A listen started or stopped meanwhile is not this stop's to end.
        if (generation != _listenGeneration) return;
      }
      if (_nativeCaptureDetachedForResponseWait) {
        _nativeCaptureDetachedForResponseWait = false;
        // Once stopped it closes its events, which must not be a new listen's.
        await _inFlight(_nativeStt.stopListening());
      }
      if (_usingServerStt ||
          _serverVadRecorderSession?.isHoldingForResponse == true) {
        await _stopVadRecording();
        _usingServerStt = false;
        _holdServerRecorderForResponseWait = false;
        await _closeControllers();
      }
      return;
    }

    final hold = holdServerRecorderForResponseWait;
    await _inFlight(
      _stopActiveListening(holdServerRecorderForResponseWait: hold),
    );
  }

  /// Waits for [stop], as does every listen that starts meanwhile.
  Future<void> _inFlight(Future<void> stop) async {
    _stopsInFlight.add(stop);
    try {
      await stop;
    } finally {
      _stopsInFlight.remove(stop);
      _releaseIfIdle();
    }
  }

  Future<void> _stopActiveListening({
    required bool holdServerRecorderForResponseWait,
  }) async {
    _autoStopTimer?.cancel();
    _autoStopTimer = null;
    _cancelNativeDictationSettle();

    if (_usingServerStt) {
      _isListening = false;
      await _stopVadRecording(
        holdRecorderForResponse: holdServerRecorderForResponseWait,
      );
      await _closeRecording();
      final samples = _vadPendingSamples;
      _vadPendingSamples = null;
      if (transcribeCapture(
        cancelled: _discardOnStop,
        hasSamples: samples != null && samples.isNotEmpty,
        hasTextConsumer: _textStreamController?.hasListener ?? false,
        hasTranscriptEventConsumer:
            _transcriptEventController?.hasListener ?? false,
      )) {
        await _transcribeWithStatus(samples!);
      }
    } else {
      final wasUsingNativeLocalStt = _usingNativeLocalStt;
      await _stopNativeLocalStt();
      await _closeRecording();
      _completedTranscriptIsSendable =
          !_discardOnStop &&
          _currentText.trim().isNotEmpty &&
          _receivedFinalResult;
      _isListening = false;
      if (!(_textStreamController?.isClosed ?? true) &&
          !_discardOnStop &&
          _currentText.isNotEmpty &&
          (!wasUsingNativeLocalStt || !_receivedFinalResult)) {
        _textStreamController?.add(_currentText);
      }
    }

    _intensityDecayTimer?.cancel();
    _intensityDecayTimer = null;
    _lastIntensity = 0;

    await _closeControllers();

    if (_serverVadRecorderSession?.isHoldingForResponse != true) {
      _usingServerStt = false;
      _holdServerRecorderForResponseWait = false;
    }
  }

  Future<void> _closeRecording() async {
    final recording = _recording;
    _recording = null;
    try {
      await recording?.close();
    } catch (_) {
      // The draft writer retains failed chunks and reports its own save/retry
      // UI. A storage failure must not discard the recognition result.
    }
  }

  Future<void> _ensureLocalSttReset() async {
    _cancelNativeDictationSettle();
    _localSttActive = false;
    _usingNativeLocalStt = false;
    _nativeCaptureDetachedForResponseWait = false;
    final subscription = _nativeSttSub;
    _nativeSttSub = null;
    await subscription?.cancel();
    try {
      await _nativeStt.stopListening();
    } catch (_) {}
  }

  Future<bool> _resumeHeldServerRecording({
    required int listenGeneration,
  }) async {
    bool lostOwnership() =>
        listenGeneration != _listenGeneration ||
        !_isListening ||
        !_usingServerStt;

    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    if (lostOwnership() ||
        vad == null ||
        recorderSession == null ||
        !recorderSession.isHoldingForResponse) {
      return false;
    }

    _vadPendingSamples = null;
    await _setupVadStreams(vad);
    if (lostOwnership()) return false;
    final resumed = await recorderSession.resumeForwarding(
      connectVad: (audioStream) => _connectServerVad(vad, audioStream),
    );
    if (resumed && !lostOwnership()) _armNoSpeechTimer(listenGeneration);
    return resumed;
  }

  Future<void> _startServerRecording({
    required bool iosAudioSessionManagedExternally,
    required int listenGeneration,
  }) async {
    bool lostOwnership() =>
        listenGeneration != _listenGeneration ||
        !_isListening ||
        !_usingServerStt;

    // Make sure any previous recorder session is fully stopped before we
    // dispose/create handlers. This avoids Android VAD races where internal
    // frame callbacks outlive immediate dispose().
    if (lostOwnership()) return;
    await _stopVadRecording();
    if (lostOwnership()) return;
    await _disposeVadHandler();
    if (lostOwnership()) return;
    _vadPendingSamples = null;

    // Create fresh native resources for every session so audio-focus failures
    // cannot poison the next recording attempt.
    final vad = _vadHandlerFactory();
    final recorderSession = ServerVadRecorderSession(
      _serverVadRecorderFactory(),
    );
    _vadHandler = vad;
    _serverVadRecorderSession = recorderSession;
    await _setupVadStreams(vad);

    try {
      await recorderSession.start(
        iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
        // The platform routing that used to be spelled out here now follows
        // from the profile; see RecordAudioCapture.
        config: AudioCaptureConfig(
          profile:
              host == PhoneVoiceHost.android && iosAudioSessionManagedExternally
              ? AudioCaptureProfile.voiceCall
              : AudioCaptureProfile.dictation,
          sampleRate: _vadSampleRate,
        ),
        connectVad: (audioStream) => _connectServerVad(vad, audioStream),
        onAudioCaptured: _recording?.add,
        onRecorderError: (error, stackTrace) {
          if (!identical(_serverVadRecorderSession, recorderSession) ||
              !_usingServerStt) {
            return;
          }
          if (!_isListening && !_responseCaptureFailureController.isClosed) {
            _responseCaptureFailureController.add(error);
          }
          _reportRecognitionError(error);
          unawaited(_stopListening());
        },
      );
      if (lostOwnership()) return;
      _armNoSpeechTimer(listenGeneration);
      if (host == PhoneVoiceHost.android) onCaptureStarted();
    } catch (error) {
      // If starting the audio stream fails (e.g. recorder disposed),
      // drop this handler so the next session gets a clean instance.
      if (identical(_vadHandler, vad)) {
        _vadHandler = null;
        if (identical(_serverVadRecorderSession, recorderSession)) {
          _serverVadRecorderSession = null;
        }
        try {
          await vad.dispose();
        } catch (_) {}
      }

      // Known Android issue: the underlying AudioRecorder can be in a bad
      // state after audio focus changes triggered by TTS playback. When
      // this happens and local STT is available, transparently fall back
      // to on-device STT instead of failing the entire voice turn.
      final canFallbackToLocal = _localSttAvailable && !prefersServerOnly;
      if (isDisposedRecorderError(error) &&
          canFallbackToLocal &&
          _isListening) {
        _usingServerStt = false;
        try {
          await _stopVadRecording();
        } catch (_) {}
        await _startLocalRecognition(
          allowOnlineFallback: !prefersDeviceOnly,
          iosAudioSessionManagedExternally: iosAudioSessionManagedExternally,
          nativeAccumulateResults: _nativeAccumulateResultsForCurrentListen,
        );
        return;
      }

      rethrow;
    }
  }

  Future<void> _connectServerVad(
    VoiceActivityPort vad,
    Stream<Uint8List> audioStream,
  ) {
    final settings = _ref?.read(appSettingsProvider);
    final silenceMs =
        settings?.voiceSilenceDuration ??
        SettingsService.defaultVoiceSilenceDurationMs;
    final redemptionFrames = silenceDurationToVadFrames(
      silenceMs,
      frameSamples: _vadFrameSamples,
    );
    return vad.startListening(
      frameSamples: _vadFrameSamples,
      minSpeechFrames: _vadMinSpeechFrames,
      preSpeechPadFrames: _vadPreSpeechPadFrames,
      redemptionFrames: redemptionFrames,
      endSpeechPadFrames: _vadEndSpeechPadFrames,
      positiveSpeechThreshold: _vadPositiveSpeechThreshold,
      negativeSpeechThreshold: _vadNegativeSpeechThreshold,
      audioStream: audioStream,
    );
  }

  Future<void> _setupVadStreams(VoiceActivityPort vad) async {
    await _vadSpeechEndSub?.cancel();
    _vadSpeechEndSub = vad.onSpeechEnd.listen((samples) {
      if (!_usingServerStt) return;
      if (samples.isEmpty) return;
      // Taken even once listening has stopped: stopping the VAD hands over
      // the speech still in progress (submitUserSpeechOnPause), and that
      // arrives after a stop has set _isListening to false (#752, #853).
      final pending = _vadPendingSamples;
      _vadPendingSamples = pending == null
          ? samples
          : (Float64List(pending.length + samples.length)
              ..setAll(0, pending)
              ..setAll(pending.length, samples));
      if (_isListening) {
        unawaited(
          _stopListening(
            holdServerRecorderForResponseWait:
                _holdServerRecorderForResponseWait,
          ),
        );
      }
    });

    await _vadFrameSub?.cancel();
    _vadFrameSub = vad.onFrameProcessed.listen((frameData) {
      if (!_isListening) return;
      // Measured against the threshold that keeps speech going, not the one
      // that starts it, so quiet speakers are not taken for silence.
      if (frameData.isSpeech >= _vadNegativeSpeechThreshold) {
        _sinceServerSpeech.reset();
      }
      final intensity = _intensityFromVadFrame(frameData.frame);
      _lastIntensity = intensity;
      try {
        _intensityController?.add(_lastIntensity);
      } catch (_) {}
    });

    await _vadErrorSub?.cancel();
    _vadErrorSub = vad.onError.listen((message) {
      _reportRecognitionError(Exception(message));
      if (_isListening) {
        unawaited(_stopListening());
      }
    });
  }

  /// Waits [_serverNoSpeechTimeout] from now, restarted by every frame scored
  /// as speech, and then ends the listen. It never cuts speech short: once
  /// speech has started, the VAD's silence window ends it first.
  void _armNoSpeechTimer(int listenGeneration) {
    _sinceServerSpeech
      ..reset()
      ..start();
    _scheduleNoSpeechCheck(_serverNoSpeechTimeout, listenGeneration);
  }

  void _scheduleNoSpeechCheck(Duration delay, int listenGeneration) {
    _noSpeechTimer?.cancel();
    _noSpeechTimer = Timer(delay, () {
      final remaining = _serverNoSpeechTimeout - _sinceServerSpeech.elapsed;
      if (remaining > Duration.zero) {
        _scheduleNoSpeechCheck(remaining, listenGeneration);
        return;
      }
      _noSpeechTimer = null;
      if (!_isListening ||
          !_usingServerStt ||
          listenGeneration != _listenGeneration) {
        return;
      }
      unawaited(_stopListening());
    });
  }

  void _cancelNoSpeechTimer() {
    _noSpeechTimer?.cancel();
    _noSpeechTimer = null;
    _sinceServerSpeech.stop();
  }

  Future<void> _stopVadRecording({bool holdRecorderForResponse = false}) async {
    _cancelNoSpeechTimer();
    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    var recorderHeld = false;
    if (holdRecorderForResponse) {
      try {
        recorderHeld = await recorderSession?.holdForResponse() ?? false;
      } catch (_) {}
    } else {
      try {
        await recorderSession?.stopForwarding();
      } catch (_) {}
    }
    if (vad != null) {
      // Let the VAD score the audio it was already handed, so the speech it
      // hands over on stop runs to where the recording ended.
      await Future<void>.delayed(Duration.zero);
      try {
        await vad.stopListening();
      } catch (_) {}
    }
    if (!recorderHeld) {
      try {
        await recorderSession?.stopRecorder();
      } catch (_) {}
    }
    await _vadSpeechEndSub?.cancel();
    _vadSpeechEndSub = null;
    await _vadFrameSub?.cancel();
    _vadFrameSub = null;
    await _vadErrorSub?.cancel();
    _vadErrorSub = null;
  }

  Future<void> _disposeVadHandler() async {
    final vad = _vadHandler;
    final recorderSession = _serverVadRecorderSession;
    _vadHandler = null;
    _serverVadRecorderSession = null;
    if (vad != null || recorderSession != null) {
      try {
        // Give the recorder callback loop a brief window to quiesce before
        // disposing internal stream controllers.
        if (_vadDisposeCooldown > Duration.zero) {
          await Future<void>.delayed(_vadDisposeCooldown);
        }
        await vad?.dispose();
      } catch (_) {}
      try {
        await recorderSession?.dispose();
      } catch (_) {}
    }
  }

  /// Runs one transcription while keeping the host informed for as long as
  /// any transcription is still in flight; VAD stops can overlap.
  Future<void> _transcribeWithStatus(List<double> samples) {
    late final Future<void> task;
    task = () async {
      try {
        await _processVadSamples(samples);
      } finally {
        _activeTranscriptions.remove(task);
        onTranscribing(_activeTranscriptions.isNotEmpty);
      }
    }();
    _activeTranscriptions.add(task);
    onTranscribing(true);
    return task;
  }

  Future<void> _processVadSamples(List<double> samples) async {
    final speech = _listeningSpeech;
    if (speech == null || !speech.canTranscribe) return;

    try {
      final wavBytes = _samplesToWav(samples);
      final fileName =
          'conduit_voice_${DateTime.now().millisecondsSinceEpoch}.wav';

      final transcript = await speech.transcribe(
        wavBytes,
        fileName: fileName,
        mimeType: 'audio/wav',
        language: _languageForServer(),
      );

      if (_discardOnStop) return;
      if (transcript.trim().isNotEmpty) {
        _currentText = transcript.trim();
        _completedTranscriptIsSendable = _endsFinal = true;
        _textStreamController?.add(_currentText);
        _transcriptEventController?.add(
          VoiceTranscriptEvent(text: _currentText, isFinal: true),
        );
      } else {
        throw StateError('Empty transcription result');
      }
    } catch (error) {
      _reportRecognitionError(error);
    }
  }

  /// Converts a silence timeout into VAD frames without shortening the pause.
  static int silenceDurationToVadFrames(
    int milliseconds, {
    int frameSamples = _vadFrameSamples,
  }) {
    final frameDurationMs = (frameSamples / _vadSampleRate) * 1000;
    final frames = (milliseconds / frameDurationMs).ceil();
    return frames.clamp(_minVadRedemptionFrames, _maxVadRedemptionFrames);
  }

  bool get _hasTranscriptConsumer =>
      (_textStreamController?.hasListener ?? false) ||
      (_transcriptEventController?.hasListener ?? false);

  static String? resolveServerLanguageHint({String? configuredLanguageCode}) {
    // Open WebUI auto-detects speech language only when the language form
    // field is omitted. A null setting must therefore stay null.
    return SettingsService.normalizeSttLanguageCode(configuredLanguageCode);
  }

  int _intensityFromVadFrame(List<double> frame) {
    if (frame.isEmpty) return 0;
    double peak = 0;
    for (final sample in frame) {
      final value = sample.abs();
      if (value > peak) {
        peak = value;
      }
    }
    final scaled = (peak * 12).round();
    return scaled.clamp(0, 10);
  }

  Uint8List _samplesToWav(List<double> samples) {
    if (samples.isEmpty) {
      return Uint8List(0);
    }
    final dataLength = samples.length * 2; // 2 bytes per sample (16-bit)
    final bytesPerSample = 2;
    final numChannels = 1;
    final byteRate = _vadSampleRate * numChannels * bytesPerSample;
    final blockAlign = numChannels * bytesPerSample;
    const headerSize = 44;

    final totalSize = headerSize + dataLength;
    final buffer = Uint8List(totalSize);
    final view = ByteData.view(buffer.buffer);

    // RIFF chunk
    buffer.setRange(0, 4, ascii.encode('RIFF'));
    view.setUint32(4, 36 + dataLength, Endian.little);
    buffer.setRange(8, 12, ascii.encode('WAVE'));

    // fmt chunk
    buffer.setRange(12, 16, ascii.encode('fmt '));
    view.setUint32(16, 16, Endian.little); // PCM chunk size
    view.setUint16(20, 1, Endian.little); // AudioFormat (1 = PCM)
    view.setUint16(22, numChannels, Endian.little);
    view.setUint32(24, _vadSampleRate, Endian.little);
    view.setUint32(28, byteRate, Endian.little);
    view.setUint16(32, blockAlign, Endian.little);
    view.setUint16(34, 16, Endian.little); // BitsPerSample

    // data chunk
    buffer.setRange(36, 40, ascii.encode('data'));
    view.setUint32(40, dataLength, Endian.little);

    // Write samples
    var offset = 44;
    for (var i = 0; i < samples.length; i++) {
      final clamped = samples[i].clamp(-1.0, 1.0);
      // Convert float to 16-bit PCM
      final pcm = (clamped * 32767).round().clamp(-32768, 32767);
      view.setInt16(offset, pcm, Endian.little);
      offset += 2;
    }

    return buffer;
  }

  String? _languageForServer() {
    final settings = _ref?.read(appSettingsProvider);
    return resolveServerLanguageHint(
      configuredLanguageCode: settings?.sttLanguageCode,
    );
  }

  Future<void> _closeControllers() async {
    if (_textStreamController != null) {
      try {
        await _textStreamController?.close();
      } catch (_) {}
      _textStreamController = null;
    }
    if (_transcriptEventController != null) {
      try {
        await _transcriptEventController?.close();
      } catch (_) {}
      _transcriptEventController = null;
    }
    if (_intensityController != null) {
      try {
        await _intensityController?.close();
      } catch (_) {}
      _intensityController = null;
    }
  }

  void _startIntensityDecayTimer() {
    _intensityDecayTimer?.cancel();
    _intensityDecayTimer = Timer.periodic(const Duration(milliseconds: 120), (
      _,
    ) {
      if (!_isListening) return;
      if (_lastIntensity <= 0) return;
      _lastIntensity = (_lastIntensity - 1).clamp(0, 10);
      try {
        _intensityController?.add(_lastIntensity);
      } catch (_) {}
    });
  }

  Future<void> dispose() async {
    await stopListening();
    _cancelNativeDictationSettle();
    _cancelNoSpeechTimer();
    await _disposeVadHandler();
    await _nativeSttSub?.cancel();
    _nativeSttSub = null;
    try {
      await _nativeStt.stopListening();
    } catch (_) {}
    if (!_responseCaptureFailureController.isClosed) {
      await _responseCaptureFailureController.close();
    }
    // A transcription started by an earlier stop may still be in flight; let
    // it clear the notifier before the notifier goes away.
    await Future.wait(_activeTranscriptions.toList());
  }
}
