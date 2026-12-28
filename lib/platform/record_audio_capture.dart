import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';
import 'package:record/record.dart';

import '../features/chat/services/voice_input_permissions.dart';
import 'android_voice_route.dart';

/// The mobile app's [AudioCapturePort], backed by `record`.
///
/// This is where the platform routing decisions live. The core asks for a
/// profile — dictation or a live call — and everything below is the
/// consequence of that choice on each platform. None of it is a preference a
/// caller should be expressing.
class RecordAudioCapture implements AudioCapturePort {
  RecordAudioCapture([
    AudioRecorder? recorder,
    @visibleForTesting AndroidDictationRoute? dictationRoute,
  ]) : _recorder = recorder ?? AudioRecorder(),
       _dictationRoute = dictationRoute ?? AndroidDictationRoute();

  final AudioRecorder _recorder;
  final AndroidDictationRoute _dictationRoute;

  /// Counts the stops, which can come while a start waits for the route.
  var _stops = 0;

  /// Whether the recorder has a handler, which outlives it unless taken away.
  var _hearsAdjustments = false;

  /// Asks for the microphone where it is not granted yet; the answer is
  /// noted for dictation to say why it could not listen.
  @override
  Future<bool> hasPermission() async {
    final granted = await _recorder.hasPermission();
    await noteMicrophoneAnswer(granted: granted, android: Platform.isAndroid);
    return granted;
  }

  @override
  Future<void> manageIosAudioSession(bool manage) async {
    await _recorder.ios?.manageAudioSession(manage);
  }

  @override
  Future<Stream<Uint8List>> startStream(AudioCaptureConfig config) async {
    // A call's route belongs to its audio session coordinator.
    final stops = _stops;
    final dictation = config.profile == AudioCaptureProfile.dictation;
    final bluetooth = dictation && await _dictationRoute.take();
    var given = config.channels;
    try {
      // Android records as many channels as the microphone lists, whatever was
      // asked for: a headset's can list two only. It says so before its first
      // sound.
      if (stops == _stops) {
        _hearsAdjustments = true;
        await _recorder.setOnConfigChanged((adjusted) {
          given = adjusted.numChannels;
          DebugLogger.log(
            'capture-adjusted',
            scope: 'voice/capture',
            data: {'channels': given, 'sampleRate': adjusted.sampleRate},
          );
        });
      }
      // A call may have the microphone by now.
      if (stops != _stops) {
        throw StateError('Dictation was stopped as it started');
      }
      final sound = await _recorder.startStream(
        recordConfigFor(
          config,
          bluetoothRoute: bluetooth,
          bluetoothFailed: dictation && _dictationRoute.linkFailed,
        ),
      );
      final mono = _MonoMix();
      return sound.map(
        (bytes) =>
            config.channels == 1 && given == 2 ? mono.convert(bytes) : bytes,
      );
    } catch (_) {
      // A stop gives the route back itself; by now it may be the next start's.
      if (stops == _stops) await _dictationRoute.release();
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    _stops++;
    try {
      await _recorder.stop();
    } finally {
      await _dictationRoute.release();
    }
  }

  @override
  Future<void> dispose() async {
    _stops++;
    try {
      if (_hearsAdjustments) await _recorder.setOnConfigChanged(null);
    } catch (error) {
      DebugLogger.warning(
        'capture-handler-kept',
        scope: 'voice/capture',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    try {
      await _recorder.dispose();
    } finally {
      await _dictationRoute.release();
    }
  }

  /// Maps a capture profile onto `record`'s platform configuration.
  /// [bluetoothRoute] says dictation holds an [AndroidDictationRoute], and
  /// [bluetoothFailed] that it tried and could not get the headset's link.
  ///
  /// Exposed because the mapping is the part worth pinning: it encodes routing
  /// and audio-focus bugs that were expensive to find.
  @visibleForTesting
  static RecordConfig recordConfigFor(
    AudioCaptureConfig config, {
    bool bluetoothRoute = false,
    bool bluetoothFailed = false,
  }) {
    final voiceCall = config.profile == AudioCaptureProfile.voiceCall;
    return RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: config.sampleRate,
      numChannels: config.channels,
      bitRate: config.bitRate,
      echoCancel: config.echoCancel,
      autoGain: config.autoGain,
      noiseSuppress: config.noiseSuppress,
      // During voice calls the audio session coordinator owns Android audio
      // focus (USAGE_VOICE_COMMUNICATION / AUDIOFOCUS_GAIN_TRANSIENT). Leaving
      // record_android on AudioInterruptionMode.pause makes it request a
      // competing permanent AUDIOFOCUS_GAIN (USAGE_MEDIA) and self-pause its
      // capture loop when the session activates for speaking (issue #1295).
      audioInterruption: voiceCall
          ? AudioInterruptionMode.none
          : AudioInterruptionMode.pause,
      androidConfig: androidConfigFor(
        voiceCallSession: voiceCall,
        bluetoothRoute: bluetoothRoute,
        bluetoothFailed: bluetoothFailed,
      ),
      iosConfig: const IosRecordConfig(categoryOptions: _iosCategoryOptions),
    );
  }

  @visibleForTesting
  static AndroidRecordConfig androidConfigFor({
    required bool voiceCallSession,
    bool bluetoothRoute = false,
    bool bluetoothFailed = false,
  }) => AndroidRecordConfig(
    audioSource: voiceCallSession || bluetoothRoute
        ? AndroidAudioSource.voiceCommunication
        : AndroidAudioSource.voiceRecognition,
    audioManagerMode: voiceCallSession
        ? AudioManagerMode.modeInCommunication
        : AudioManagerMode.modeNormal,
    speakerphone: false,
    // During voice calls the audio session coordinator owns SCO and
    // communication-device selection. Letting the record plugin manage
    // Bluetooth makes every recorder stop clear the communication device
    // (issue #716: the loudspeaker route is wiped right before TTS speaks).
    // Dictation on the Bluetooth route holds that, and the mode, the same way.
    manageBluetooth: !voiceCallSession && !bluetoothRoute && !bluetoothFailed,
    useLegacy: false,
  );

  // A2DP is output-only on iOS and can break duplex mic capture when the
  // recorder is trying to open a microphone stream.
  static const List<IosAudioCategoryOption> _iosCategoryOptions =
      <IosAudioCategoryOption>[
        IosAudioCategoryOption.defaultToSpeaker,
        IosAudioCategoryOption.allowBluetooth,
      ];
}

/// Two channels of 16-bit samples as one, the mean of both. A chunk may end
/// between the two samples of a moment: what is left goes before the next.
class _MonoMix {
  Uint8List _left = Uint8List(0);

  Uint8List convert(Uint8List chunk) {
    final bytes = _left.isEmpty
        ? chunk
        : (BytesBuilder(copy: false)
                ..add(_left)
                ..add(chunk))
              .takeBytes();
    final moments = bytes.length ~/ 4;
    final stereo = ByteData.sublistView(bytes);
    final mono = ByteData(moments * 2);
    for (var i = 0; i < moments; i++) {
      final sum =
          stereo.getInt16(i * 4, Endian.little) +
          stereo.getInt16(i * 4 + 2, Endian.little);
      mono.setInt16(i * 2, sum ~/ 2, Endian.little);
    }
    _left = Uint8List.fromList(Uint8List.sublistView(bytes, moments * 4));
    return Uint8List.sublistView(mono);
  }
}
