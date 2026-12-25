import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/read_aloud/device_speech_engine.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

/// A voice heard from the voice list, before it is chosen.
void main() {
  final manager = TtsManager.instance;
  late _Engine engine;
  late _Server server;
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('voice-sample');
    engine = _Engine(temp);
    server = _Server();
    await manager.debugSetNativeTtsService(engine);
  });

  tearDown(() async {
    await manager.reset();
    await manager.debugSetNativeTtsService(null);
    manager.setServerSpeech(null);
    temp.deleteSync(recursive: true);
  });

  ProviderContainer settings(TtsEngine chosen) {
    final container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(
          AppSettings(
            ttsEngine: chosen,
            ttsVoice: 'saved-voice',
            ttsServerVoiceId: 'saved-voice',
            ttsSpeed: 1.5,
            ttsPitch: 0.8,
          ),
        ),
        serverSpeechProviderProvider.overrideWithValue(server),
        backendConfigProvider.overrideWith(_NoConfig.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(voiceSampleProvider, (_, _) {});
    return container;
  }

  TextToSpeechController speech(ProviderContainer c) =>
      c.read(textToSpeechControllerProvider.notifier);
  VoiceSampleState? sample(ProviderContainer c) => c.read(voiceSampleProvider);
  const text = 'Two herons.';

  test('is said by the device in its own voice, at the saved pitch and speed, '
      'and the next reading has the saved voice again', () async {
    final c = settings(TtsEngine.device);
    await speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
    check(sample(c)).equals((playing: true, failed: false, voiceId: 'heron'));
    await speech(c).toggleVoiceSample(voiceId: null, text: text);
    check(sample(c)).equals((playing: true, failed: false, voiceId: null));
    await speech(c).toggleForMessage(messageId: 'answer', text: text);

    check(sample(c)).isNull();
    check(engine.voices).deepEquals(['heron', null, 'saved-voice']);
    check(engine.pitches.toSet()).deepEquals({0.8});
    check(manager.config.speed).equals(1.5);
    check(manager.config.voice).equals('saved-voice');
  });

  test('a reading that takes the place of another is the one shown', () async {
    final c = settings(TtsEngine.device);
    String? shown() => c.read(textToSpeechControllerProvider).activeMessageId;
    await speech(c).toggleForMessage(messageId: 'first', text: text);
    await speech(c).toggleForMessage(messageId: 'second', text: text);
    await pumpEventQueue();
    check(shown()).equals('second');
    check(manager.isPlaying).isTrue();
  });

  test('is asked of the server in its own voice, and only that', () async {
    final c = settings(TtsEngine.server);
    await speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
    check(server.voices).deepEquals(['heron']);
    check(engine.voices).isEmpty();
    check(manager.config.serverVoice).equals('saved-voice');
  });

  for (final chosen in TtsEngine.values) {
    test('stops while it is on its way from the ${chosen.name}, by its own '
        'button, and never plays', () async {
      final c = settings(chosen);
      final gate = engine.gate = server.gate = Completer<void>();
      final asked = speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
      await pumpEventQueue();
      check(sample(c)?.playing).equals(true);

      await speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
      check(sample(c)).isNull();
      gate.complete();
      await asked;
      await pumpEventQueue();
      check(sample(c)).isNull();
      check(manager.isPlaying).isFalse();
    });
  }

  test(
    'ends with the voice list, which leaves another reading alone',
    () async {
      final c = settings(TtsEngine.device);
      await speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
      await speech(c).stopVoiceSample();
      check(sample(c)).isNull();
      check(manager.isPlaying).isFalse();

      await speech(c).toggleForMessage(messageId: 'answer', text: text);
      await speech(c).stopVoiceSample();
      check(c.read(textToSpeechControllerProvider).activeMessageId)
          .equals('answer');
    },
  );

  test(
    'that the server refuses is not said by the device, and says so until '
    'the next one',
    () => onFakeTime(() async {
      final c = settings(TtsEngine.server);
      server.fails = true;
      await speech(c).toggleVoiceSample(voiceId: 'heron', text: text);
      await pumpEventQueue();
      check(sample(c)).equals((playing: false, failed: true, voiceId: 'heron'));
      check(engine.voices).isEmpty();

      server
        ..fails = false
        ..gate = Completer<void>();
      unawaited(speech(c).toggleVoiceSample(voiceId: 'egret', text: text));
      await pumpEventQueue();
      check(sample(c)).equals((playing: true, failed: false, voiceId: 'egret'));
    }),
  );
}

final class _NoConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async => null;
  @override
  Future<void> refresh() async {}
}

final class _Engine extends Fake implements DeviceSpeechEngine {
  _Engine(this.temp);
  final Directory temp;
  final voices = <String?>[];
  final pitches = <double>[];
  Completer<void>? gate;

  @override
  Stream<NativeTtsEvent> get events => const Stream.empty();
  @override
  String get engineName => 'test';
  @override
  bool get replacesOnSpeak => true;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> cancelSynthesis() async => true;
  @override
  Future<bool> stop() async => true;

  @override
  Future<NativeTtsAudio> synthesize({
    required String text,
    String? voiceIdentifier,
    required double rate,
    required double pitch,
    required double volume,
  }) async {
    voices.add(voiceIdentifier);
    pitches.add(pitch);
    await gate?.future;
    final file = File('${temp.path}/${voices.length}.wav')..createSync();
    return NativeTtsAudio(file.path, const Duration(seconds: 1));
  }
}

final class _Server extends Fake implements ServerSpeechProvider {
  final voices = <String?>[];
  bool fails = false;
  Completer<void>? gate;

  @override
  ServerSpeechSource get source => ServerSpeechSource.openWebUi;
  @override
  bool get canSynthesize => true;
  @override
  bool get offersVoiceChoice => true;

  @override
  Future<SynthesizedSpeech> synthesize(
    String text, {
    String? preferredVoice,
    double? speed,
  }) async {
    voices.add(preferredVoice);
    await gate?.future;
    if (fails) throw StateError('no such voice');
    return (bytes: Uint8List(4), mimeType: 'audio/wav');
  }
}
