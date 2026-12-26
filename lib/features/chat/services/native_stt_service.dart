import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/voice/voice_routing.dart';
import 'package:conduit_core/voice/capture_ports.dart';
import 'package:flutter/services.dart';
import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';

import '../../../platform/android_voice_route.dart';

export 'package:conduit_core/voice/capture_ports.dart';

class NativeSttService implements NativeSpeechPort {
  NativeSttService({@visibleForTesting AndroidDictationRoute? dictationRoute})
    : _dictationRoute = dictationRoute ?? AndroidDictationRoute();

  bool _audioRecoverySupported = true;
  @override
  bool get audioRecoverySupported => _audioRecoverySupported;
  String? _recordingRequestId;
  static const MethodChannel _methodChannel = MethodChannel(
    'app.cogwheel.conduit/native_stt',
  );
  static const EventChannel _eventChannel = EventChannel(
    'app.cogwheel.conduit/native_stt/events',
  );

  StreamSubscription<dynamic>? _eventSub;
  StreamController<NativeSttEvent>? _eventController;
  bool _eventsDetachedWithoutStop = false;
  final AndroidDictationRoute _dictationRoute;

  /// Counts the stops, which can come while a start waits for the route.
  var _stops = 0;

  @override
  bool get isSupportedPlatform =>
      PhoneVoiceHost.forSystem(Platform.operatingSystem).supportsSpeech;

  @override
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback = true,
  }) async {
    if (!isSupportedPlatform) {
      return const NativeSttAvailability(
        available: false,
        reason: 'Unsupported platform',
      );
    }

    try {
      final response = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'checkAvailability',
        <String, Object?>{
          'localeId': localeId,
          'allowOnlineFallback': allowOnlineFallback,
        },
      );
      return NativeSttAvailability.fromMap(response);
    } on MissingPluginException {
      return const NativeSttAvailability(
        available: false,
        reason: 'Native STT bridge is not registered',
      );
    } on PlatformException catch (error) {
      return NativeSttAvailability(
        available: false,
        reason: error.message ?? error.code,
      );
    }
  }

  @override
  Future<NativeSttLocales> getLocales({String? deviceLocaleId}) async {
    if (!isSupportedPlatform) {
      return const NativeSttLocales(locales: <NativeSttLocale>[]);
    }

    try {
      final response = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'getLocales',
        <String, Object?>{'deviceLocaleId': deviceLocaleId},
      );
      return NativeSttLocales.fromMap(response);
    } on MissingPluginException {
      return const NativeSttLocales(locales: <NativeSttLocale>[]);
    } on PlatformException {
      return const NativeSttLocales(locales: <NativeSttLocale>[]);
    }
  }

  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = true,
    bool emitAudio = false,
  }) async {
    if (!isSupportedPlatform) {
      throw const NativeSttException('Unsupported platform');
    }

    final Future<void> cleared;
    if (_eventsDetachedWithoutStop) {
      _eventsDetachedWithoutStop = false;
      cleared = _closeEventDelivery();
    } else {
      cleared = stopListening();
    }
    // From here on a stop is meant for this start.
    final stops = _stops;
    await cleared;
    final controller = StreamController<NativeSttEvent>.broadcast();
    _eventController = controller;
    _eventSub = _eventChannel.receiveBroadcastStream().listen(
      (event) {
        if (event is Map) {
          controller.add(NativeSttEvent.fromMap(event));
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        controller.addError(error, stackTrace);
      },
      onDone: () {
        controller.close();
      },
    );

    try {
      // A call's route belongs to its audio session coordinator.
      final bluetoothRoute =
          !preserveAudioSession &&
          stops == _stops &&
          await _dictationRoute.take();
      if (stops != _stops) {
        throw const NativeSttException('Stopped as it started');
      }
      final response = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'start',
        <String, Object?>{
          'localeId': localeId,
          'preserveAudioSession': preserveAudioSession,
          'emitPartialResults': emitPartialResults,
          'accumulateResults': accumulateResults,
          'emitAudio': emitAudio,
          if (bluetoothRoute) 'bluetoothRoute': true,
          'allowOnlineFallback': allowOnlineFallback,
        },
      );
      final availability = NativeSttAvailability.fromMap(response);
      _audioRecoverySupported = availability.audioRecoverySupported ?? true;
      if (!availability.available) {
        throw NativeSttException(
          availability.reason ?? 'Native STT unavailable',
          code: availability.code ?? availability.engine,
        );
      }
      return controller.stream;
    } catch (_) {
      if (stops == _stops) {
        await stopListening();
      } else if (identical(_eventController, controller)) {
        // The stop ended the rest, which may be the next start's by now.
        await _closeEventDelivery();
      }
      rethrow;
    }
  }

  /// Why saved audio cannot be transcribed on this device now, as the
  /// bridge names it (`notInThisBuild`, `needsNewerSystem`,
  /// `languageNotSupported`, `permissionDenied`), or null when it can. Only
  /// the device's own recognizer is asked: [transcribeRecording] has no
  /// server mode on either platform.
  Future<String?> recordingTranscriptionUnavailable({String? localeId}) async {
    if (!isSupportedPlatform) return 'notInThisBuild';
    try {
      final response = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'recordingTranscriptionAvailability',
        <String, Object?>{'localeId': localeId},
      );
      if (response?['available'] == true) return null;
      return response?['reason'] as String? ?? 'notInThisBuild';
    } on MissingPluginException {
      return 'notInThisBuild';
    } on PlatformException {
      return 'notInThisBuild';
    }
  }

  Future<String> transcribeRecording(Uint8List pcm, {String? localeId}) async {
    if (_recordingRequestId != null) {
      throw const NativeSttException(
        'A recording transcription is already in progress',
      );
    }
    final id = _recordingRequestId = const Uuid().v4();
    try {
      final text = await _methodChannel.invokeMethod<String>(
        'transcribeRecording',
        {'pcm': pcm, 'localeId': localeId, 'requestId': id},
      );
      if (text == null || text.trim().isEmpty) {
        throw const NativeSttException('No speech was recognized');
      }
      return text.trim();
    } finally {
      if (_recordingRequestId == id) _recordingRequestId = null;
    }
  }

  Future<void> cancelRecordingTranscription() async {
    final id = _recordingRequestId;
    if (id == null) return;
    _recordingRequestId = null;
    try {
      await _methodChannel.invokeMethod<void>('cancelRecordingTranscription', {
        'requestId': id,
      });
    } on MissingPluginException {
      // Saved-audio transcription is optional on older hosts.
    } on PlatformException {
      // The owning request may already have finished.
    }
  }

  @override
  Future<void> stopListening() async {
    _stops++;
    _eventsDetachedWithoutStop = false;
    try {
      await _methodChannel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Ignore; the bridge is optional and only present on mobile targets.
    } on PlatformException {
      // Stop is best-effort because callers may already be unwinding errors.
    }
    await _dictationRoute.release();

    await _closeEventDelivery();
  }

  /// Detaches Dart delivery while leaving native capture alive for an
  /// immediate native response-wait ownership transfer.
  @override
  Future<void> detachListeningEvents() async {
    _eventsDetachedWithoutStop = true;
    await _closeEventDelivery();
  }

  Future<void> _closeEventDelivery() async {
    await _eventSub?.cancel();
    _eventSub = null;
    final controller = _eventController;
    _eventController = null;
    if (controller != null && !controller.isClosed) {
      await controller.close();
    }
  }
}
