import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/platform/android_voice_route.dart';
import 'package:conduit/platform/just_audio_playback.dart';
import 'package:conduit/platform/record_audio_capture.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';

/// Moved here from voice_input_service_test.dart along with the mapping
/// itself. The core now asks for a capture profile and this adapter
/// decides what that means on each platform, so this is where the decision
/// is worth pinning — both of these encode routing bugs that were expensive
/// to find.
void main() {
  group('the dictation route', () {
    late _Recorder recorder;
    late _Route route;
    late RecordAudioCapture capture;
    setUp(() {
      recorder = _Recorder();
      route = _Route();
      capture = RecordAudioCapture(recorder, route);
    });

    test('is taken for dictation only, and given back at the stop', () async {
      for (final profile in AudioCaptureProfile.values) {
        route.uses.clear();
        await capture.startStream(AudioCaptureConfig(profile: profile));
        final dictation = profile == AudioCaptureProfile.dictation;
        check(because: '$profile', route.uses)
            .deepEquals([if (dictation) 'take']);
        check(because: '$profile', recorder.started.last.androidConfig)
          ..has((c) => c.audioSource, 'source')
              .equals(AndroidAudioSource.voiceCommunication)
          ..has((c) => c.manageBluetooth, 'manageBluetooth').isFalse();
        await capture.stop();
        check(route.uses.last).equals('release');
      }
    });

    test('that failed is not tried for again by the recorder', () async {
      route
        ..taken = Future.value(false)
        ..linkFailed = true;
      await capture.startStream(
        const AudioCaptureConfig(profile: AudioCaptureProfile.dictation),
      );
      check(recorder.started.single.androidConfig)
        ..has((c) => c.audioSource, 'source')
            .equals(AndroidAudioSource.voiceRecognition)
        ..has((c) => c.manageBluetooth, 'manageBluetooth').isFalse();
    });

    test('records nothing when it is stopped while it waits', () async {
      final taken = Completer<bool>();
      route.taken = taken.future;
      final starting = capture.startStream(
        const AudioCaptureConfig(profile: AudioCaptureProfile.dictation),
      );
      final refused = check(starting).throws<StateError>();
      await capture.stop();
      taken.complete(true);
      await refused;
      check(recorder.started).isEmpty();
      check(route.uses.last).equals('release');
    });

    test('of the next dictation is not given back by the one stopped before '
        'it', () async {
      const config = AudioCaptureConfig(
        profile: AudioCaptureProfile.dictation,
      );
      final first = Completer<bool>();
      route.taken = first.future;
      final refused = check(capture.startStream(config)).throws<StateError>();
      await capture.stop();
      route.taken = Future.value(true);
      await capture.startStream(config);
      first.complete(false);
      await refused;
      check(route.uses).deepEquals(['take', 'release', 'take']);
    });
  });

  // A headset's microphone can list two channels only, and record_android then
  // records two.
  group('two channels where one was asked for', () {
    const words = [100, -200, 300, 32767, -32768, 7];
    Uint8List pcm(Iterable<int> samples) =>
        Uint8List.sublistView(Int16List.fromList(samples.toList()));
    List<int> samples(List<Uint8List> chunks) =>
        Int16List.sublistView(
          Uint8List.fromList([for (final chunk in chunks) ...chunk]),
        ).toList();

    Future<List<int>> heard(
      List<Uint8List> chunks, {
      int? given,
      AudioCaptureProfile profile = AudioCaptureProfile.voiceCall,
    }) async {
      final recorder = _Recorder()
        ..sound = chunks
        ..given = given;
      final capture = RecordAudioCapture(recorder, _Route());
      final stream = await capture.startStream(
        AudioCaptureConfig(profile: profile),
      );
      final sound = samples(await stream.toList());
      await capture.dispose();
      check(because: 'handler after dispose', recorder._changed).isNull();
      return sound;
    }

    test('are one with each sample once, in a call and in a dictation, wherever '
        'the sound is cut', () async {
      final both = pcm([for (final word in words) ...[word, word]]);
      for (final profile in AudioCaptureProfile.values) {
        for (var at = 0; at <= both.length; at++) {
          final cut = [both.sublist(0, at), both.sublist(at)];
          check(
            because: '$profile, cut at $at',
            await heard(cut, given: 2, profile: profile),
          ).deepEquals(words);
        }
      }
    });

    test('are their mean where they differ', () async {
      check(
        await heard([
          pcm([100, 300, 0, -400, 32767, 32767]),
        ], given: 2),
      ).deepEquals([200, -200, 32767]);
    });

    test('are not made of one', () async {
      check(await heard([pcm(words)])).deepEquals(words);
    });
  });

  group('android routing', () {
    test('uses speech recognition routing outside voice calls', () {
      final config = RecordAudioCapture.androidConfigFor(
        voiceCallSession: false,
      );

      check(config.audioSource).equals(AndroidAudioSource.voiceRecognition);
      check(config.audioManagerMode).equals(AudioManagerMode.modeNormal);
      check(config.manageBluetooth).isTrue();
    });

    test('records as a call does on the Bluetooth route', () {
      final config = RecordAudioCapture.androidConfigFor(
        voiceCallSession: false,
        bluetoothRoute: true,
      );

      // AndroidDictationRoute holds the mode and the Bluetooth link; the
      // plugin's own Bluetooth manager would clear the link under it.
      check(config.audioSource).equals(AndroidAudioSource.voiceCommunication);
      check(config.audioManagerMode).equals(AudioManagerMode.modeNormal);
      check(config.manageBluetooth).isFalse();
    });

    test('uses communication routing during voice calls', () {
      final config = RecordAudioCapture.androidConfigFor(
        voiceCallSession: true,
      );

      check(config.audioSource).equals(AndroidAudioSource.voiceCommunication);
      check(config.audioManagerMode)
          .equals(AudioManagerMode.modeInCommunication);
      // The coordinator owns SCO/communication-device routing during calls.
      // record_android's Bluetooth manager clears the communication device on
      // every recorder stop, which knocked device TTS back to the earpiece
      // (issue #716), so the plugin must not manage Bluetooth here.
      check(config.manageBluetooth).isFalse();
    });
  });

  group('profile mapping', () {
    test('a voice call profile takes the communication route', () {
      final config = RecordAudioCapture.recordConfigFor(
        const AudioCaptureConfig(profile: AudioCaptureProfile.voiceCall),
      );

      check(config.androidConfig.audioSource)
          .equals(AndroidAudioSource.voiceCommunication);
      check(config.androidConfig.manageBluetooth).isFalse();
      check(config.audioInterruption).equals(AudioInterruptionMode.none);
    });

    test('a dictation profile does not', () {
      final config = RecordAudioCapture.recordConfigFor(
        const AudioCaptureConfig(profile: AudioCaptureProfile.dictation),
      );

      check(config.androidConfig.audioSource)
          .equals(AndroidAudioSource.voiceRecognition);
      check(config.androidConfig.manageBluetooth).isTrue();
      check(config.audioInterruption).equals(AudioInterruptionMode.pause);
    });

    test('the signal settings the recogniser needs survive the mapping', () {
      final config = RecordAudioCapture.recordConfigFor(
        const AudioCaptureConfig(
          profile: AudioCaptureProfile.dictation,
          sampleRate: 16000,
        ),
      );

      // PCM at the VAD's sample rate, mono. Echo cancellation is what stops
      // the assistant's own voice reading as the user interrupting.
      check(config.encoder).equals(AudioEncoder.pcm16bits);
      check(config.sampleRate).equals(16000);
      check(config.numChannels).equals(1);
      check(config.echoCancel).isTrue();
      check(config.noiseSuppress).isTrue();
      check(config.autoGain).isFalse();
    });

    test('iOS keeps the speaker default and allows bluetooth', () {
      final config = RecordAudioCapture.recordConfigFor(
        const AudioCaptureConfig(profile: AudioCaptureProfile.voiceCall),
      );

      check(config.iosConfig.categoryOptions).deepEquals(const [
        IosAudioCategoryOption.defaultToSpeaker,
        IosAudioCategoryOption.allowBluetooth,
      ]);
    });
  });

  group('host installation', () {
    test('the suite runs with the real audio hosts installed', () {
      // Neither audio binding is reachable from the voice tests -- they
      // inject their own fakes -- so without this the lines in
      // flutter_test_config.dart could be deleted and nothing would fail.
      // They still matter: the core's defaults report no microphone and no
      // output, which is not the code path the app takes.
      // Compares the factories rather than calling them: constructing the
      // real recorder or player asserts without a plugin behind it, and the
      // binding is what is under test, not the plugin.
      check(AudioCapturePort.hostFactory).equals(RecordAudioCapture.new);
      check(AudioPlaybackPort.hostFactory).equals(JustAudioPlayback.new);
    });
  });
}

class _Route extends Fake implements AndroidDictationRoute {
  final uses = <String>[];
  Future<bool> taken = Future.value(true);

  @override
  bool linkFailed = false;

  @override
  Future<bool> take() {
    uses.add('take');
    return taken;
  }

  @override
  Future<void> release() async => uses.add('release');
}

class _Recorder extends Fake implements AudioRecorder {
  final started = <RecordConfig>[];
  List<Uint8List> sound = const [];

  /// How many channels the platform records in place of those asked for.
  int? given;
  void Function(RecordConfig config)? _changed;

  @override
  Future<void> setOnConfigChanged(
    void Function(RecordConfig config)? callback,
  ) async => _changed = callback;

  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    started.add(config);
    if (given case final channels?) {
      _changed?.call(config.copyWith(numChannels: channels));
    }
    return Stream.fromIterable(sound);
  }

  @override
  Future<String?> stop() async => null;

  @override
  Future<void> dispose() async {}
}
