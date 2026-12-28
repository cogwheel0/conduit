import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:permission_handler/permission_handler.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:vad/vad.dart' show VadHandler;

import 'package:conduit_core/ports/audio_capture_port.dart';
import 'package:conduit_core/voice/voice_capture.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show dictationAllowedProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/voice/voice_events.dart'
    show VoiceInputSpeechRefusedException;
import 'package:conduit_core/voice/voice_routing.dart';

import 'native_stt_service.dart';
import 'voice_input_permissions.dart';

export 'package:conduit_core/voice/voice_capture.dart'
    show LocaleName, VoiceInputRecording;

export 'package:conduit_core/voice/voice_events.dart'
    show
        VoiceInputDeviceFailedException,
        VoiceInputLanguageMissingException,
        VoiceInputMicrophoneRefusedException,
        VoiceInputPowerSaveException,
        VoiceInputUnavailableException,
        VoiceProviderNotSetUpException,
        VoiceTranscriptEvent;

export 'voice_input_permissions.dart';

part 'voice_input_service.g.dart';

class VoiceInputService extends VoiceCapture {
  VoiceInputService({
    super.serverSpeech,
    super.ref,
    NativeSttService? nativeStt,
    @visibleForTesting super.serverVadRecorderFactory,
    @visibleForTesting VadHandler Function()? vadHandlerFactory,
    @visibleForTesting super.serverNoSpeechTimeout,
    @visibleForTesting super.serverRecordingMaxDuration,
    @visibleForTesting super.vadDisposeCooldown,
  }) : super(
         nativeStt: nativeStt ?? NativeSttService(),
         vadHandlerFactory: () =>
             _VadAdapter((vadHandlerFactory ?? VadHandler.create)()),
       );

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.forSystem(Platform.operatingSystem);
  @override
  bool get isSimulator =>
      Platform.isIOS &&
      Platform.environment.containsKey('SIMULATOR_DEVICE_NAME');
  @override
  String get deviceLocaleTag =>
      WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag();
  @override
  bool isDisposedRecorderError(Object error) =>
      error is PlatformException &&
      error.code == 'record' &&
      (error.message ?? '').contains(
        'Recorder has not yet been created or has already been disposed.',
      );
  @override
  Future<Object> nameStartFailure(Object error) async =>
      await refusal() == VoiceInputRefusal.speechRecognition
      ? VoiceInputSpeechRefusedException('$error')
      : error;
  @override
  void onCaptureStarted() => ConduitHaptics.heavyImpact();

  final transcribing = ValueNotifier<bool>(false);
  @override
  void onTranscribing(bool value) => transcribing.value = value;

  @override
  Future<void> dispose() async {
    await super.dispose();
    transcribing.dispose();
  }

  @override
  Future<bool> checkPermissions() => host == PhoneVoiceHost.ios
      ? _askThroughRecorder()
      : ensureMicrophonePermission();

  /// permission_handler for iOS refuses the microphone without asking when
  /// its build could not find the app's Info.plist, as in an Archive made in
  /// Xcode.app. The recorder always asks iOS.
  Future<bool> _askThroughRecorder() async {
    final recorder = AudioCapturePort.hostFactory();
    try {
      return await recorder.hasPermission();
    } catch (_) {
      return false;
    } finally {
      await recorder.dispose().catchError((Object _) {});
    }
  }

  /// Why listening could not start, where the person refused it for the
  /// app ([readVoiceInputRefusal]).
  Future<VoiceInputRefusal?> refusal() =>
      readVoiceInputRefusal(deviceRecognizer: willUseNativeLocalStt);

  /// Opens the app's own page in the system's Settings.
  Future<bool> openSystemSettings() => openAppSettings();

  @visibleForTesting
  static int silenceDurationToVadFrames(
    int milliseconds, {
    int frameSamples = 512,
  }) => VoiceCapture.silenceDurationToVadFrames(
    milliseconds,
    frameSamples: frameSamples,
  );

  @visibleForTesting
  static String? resolveServerLanguageHint({String? configuredLanguageCode}) =>
      VoiceCapture.resolveServerLanguageHint(
        configuredLanguageCode: configuredLanguageCode,
      );

  @visibleForTesting
  static bool shouldProcessServerSamplesForTesting({
    required bool hasTextConsumer,
    required bool hasTranscriptEventConsumer,
  }) {
    return transcribeCapture(
      cancelled: false,
      hasSamples: true,
      hasTextConsumer: hasTextConsumer,
      hasTranscriptEventConsumer: hasTranscriptEventConsumer,
    );
  }

  @visibleForTesting
  static bool shouldSettleNativeDictationForTesting({
    required bool isFinal,
    required bool nativeAccumulateResults,
    required bool usingServerStt,
  }) {
    return shouldSettleNativeDictation(
      isFinal: isFinal,
      nativeAccumulateResults: nativeAccumulateResults,
      usingServerStt: usingServerStt,
    );
  }
}

final class _VadAdapter implements VoiceActivityPort {
  _VadAdapter(this._vad);
  final VadHandler _vad;

  @override
  Stream<List<double>> get onSpeechEnd => _vad.onSpeechEnd;
  @override
  Stream<({double isSpeech, double notSpeech, List<double> frame})>
  get onFrameProcessed => _vad.onFrameProcessed;
  @override
  Stream<String> get onError => _vad.onError;
  @override
  Future<void> startListening({
    required int frameSamples,
    required int minSpeechFrames,
    required int preSpeechPadFrames,
    required int redemptionFrames,
    required int endSpeechPadFrames,
    required double positiveSpeechThreshold,
    required double negativeSpeechThreshold,
    required Stream<Uint8List> audioStream,
  }) => _vad.startListening(
    frameSamples: frameSamples,
    model: 'v5',
    baseAssetPath: 'assets/vad/',
    minSpeechFrames: minSpeechFrames,
    preSpeechPadFrames: preSpeechPadFrames,
    redemptionFrames: redemptionFrames,
    endSpeechPadFrames: endSpeechPadFrames,
    positiveSpeechThreshold: positiveSpeechThreshold,
    negativeSpeechThreshold: negativeSpeechThreshold,
    submitUserSpeechOnPause: true,
    audioStream: audioStream,
  );

  @override
  Future<void> stopListening() => _vad.stopListening();
  @override
  Future<void> dispose() => _vad.dispose();
}

/// The open chat's voice input: a dictation into it, and its calls.
final voiceInputServiceProvider = Provider<VoiceInputService>(
  (ref) => _voiceInput(ref, () => openChatSpeech(ref.read)),
);

/// The voice input of what the Open WebUI account keeps beside its chats: its
/// notes and channels. The model selected for a chat has no say in it.
final accountVoiceInputServiceProvider = Provider<VoiceInputService>(
  (ref) => _voiceInput(ref, () => accountSpeech(ref.read)),
);

/// The voice input of the message box this is read in.
final composerVoiceInputServiceProvider = Provider<VoiceInputService>(
  (ref) => ref.watch(voiceInputServiceProvider),
);

/// For a channel's or a thread's message box: its words go to the account's
/// server, not to the open chat's service.
List<Override> accountComposerSpeech(WidgetRef ref) {
  final container = ProviderScope.containerOf(ref.context, listen: false);
  return [
    composerVoiceInputServiceProvider.overrideWithValue(
      container.read(accountVoiceInputServiceProvider),
    ),
    composerSpeechProvider.overrideWithValue(
      () => accountSpeech(container.read),
    ),
  ];
}

VoiceInputService _voiceInput(
  Ref ref,
  ServerSpeechProvider? Function() serverSpeech,
) {
  final service = VoiceInputService(serverSpeech: serverSpeech, ref: ref);
  final currentSettings = ref.read(appSettingsProvider);
  service.updatePreference(currentSettings.sttPreference);
  service.setLocale(currentSettings.voiceLocaleId);
  ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
    if (previous?.sttPreference != next.sttPreference) {
      service.updatePreference(next.sttPreference);
    }
    if (previous?.voiceLocaleId != next.voiceLocaleId) {
      service.setLocale(next.voiceLocaleId);
    }
  });
  ref.onDispose(service.dispose);
  return service;
}

@Riverpod(keepAlive: true)
Future<bool> voiceInputAvailable(Ref ref) async {
  final service = ref.watch(voiceInputServiceProvider);
  if (!service.isSupportedPlatform) return false;
  if (!ref.watch(dictationAllowedProvider)) return false;

  // IMPORTANT:
  // Do NOT initialize STT or request microphone/speech permissions here.
  // This provider is watched by the chat UI during app startup; calling
  // initialize() or checkPermissions() would trigger permission dialogs
  // before the user explicitly opts into voice features.
  //
  // Instead, treat voice input as "available" based on platform support
  // and configuration only. The actual initialization + permission flow
  // happens on-demand via VoiceInputService.beginListening().

  // Server-only STT uses the device in a chat whose backend cannot
  // transcribe, so it never hides voice input. Watched so the answer follows
  // the selected model.
  ref.watch(serverSpeechProviderProvider);

  // For device-only (or mixed) preferences, assume voice input is
  // potentially available on supported platforms. Any missing
  // permissions or lack of local STT support will be handled when
  // beginListening() is called.
  return true;
}

final voiceInputStreamProvider = StreamProvider<String>((ref) {
  final service = ref.watch(voiceInputServiceProvider);
  return service.textStream;
});

/// Stream of crude voice intensity for waveform visuals
final voiceIntensityStreamProvider = StreamProvider<int>((ref) {
  final service = ref.watch(voiceInputServiceProvider);
  return service.intensityStream;
});

final localVoiceRecognitionAvailableProvider = FutureProvider<bool>((
  ref,
) async {
  final localeId = ref.watch(
    appSettingsProvider.select((settings) => settings.voiceLocaleId),
  );
  final service = ref.watch(voiceInputServiceProvider);
  // Keep this probe keyed to the selected recognition language. The service
  // itself is stable and mutates in place, so watching it alone would leave a
  // cached result after the user changes locale in Audio Settings.
  service.setLocale(localeId);
  final initialized = await service.initialize(forceLocalStt: true);
  if (!initialized) return false;
  if (service.hasLocalStt) return true;
  return service.checkOnDeviceSupport();
});

final serverVoiceRecognitionAvailableProvider = Provider<bool>((ref) {
  return ref.watch(serverSpeechProviderProvider)?.canTranscribe == true;
});
