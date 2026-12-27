import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/read_aloud/device_speech_engine.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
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
  late _Config config;
  late _Call call;
  var selectedSpeaks = true;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('voice-sample');
    engine = _Engine(temp);
    server = _Server();
    config = _Config();
    call = _Call();
    selectedSpeaks = true;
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
        serverSpeechProviderProvider.overrideWithValue(
          selectedSpeaks ? server : null,
        ),
        backendConfigProvider.overrideWith(() => config),
        chatVoiceModeControllerProvider.overrideWith(() => call),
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
  final list = Object();

  test('is said by the device in its own voice, at the saved pitch and speed, '
      'and the next reading has the saved voice again', () async {
    final c = settings(TtsEngine.device);
    await speech(c).toggleVoiceSample(voiceId: 'heron', text: text, list: list);
    check(sample(c)).equals((playing: true, failed: false, voiceId: 'heron'));
    await speech(c).toggleVoiceSample(voiceId: null, text: text, list: list);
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
    final ended = manager.events.firstWhere((event) => event is TtsCancelled);
    await speech(c).toggleForMessage(messageId: 'second', text: text);
    await ended;
    check(shown()).equals('second');
    check(manager.isPlaying).isTrue();
  });

  test('an answer that is not in the open chat is said by the device, not by '
      'the selected model\'s server', () async {
    final c = settings(TtsEngine.server);
    await speech(c).toggleForMessage(messageId: 'answer', text: text);
    check(server.voices).isEmpty();
    check(engine.voices).deepEquals(['saved-voice']);
  });

  test(
    'with the device chosen, nobody waits to hear whose an answer is',
    () async {
      final c = settings(TtsEngine.device);
      final never = Completer<ServerSpeechProvider?>();
      await speech(c).readAloud(
        messageId: 'answer',
        text: text,
        chatId: 'chat',
        owner: _Owner(() => never.future),
      );
      check(engine.voices).deepEquals(['saved-voice']);
    },
  );

  for (final chosen in TtsEngine.values) {
    test('an answer whose account goes while it is on its way is read by '
        'nobody, a retry included, with ${chosen.name} chosen', () async {
      final c = settings(chosen);
      late final _Owner owner;
      owner = _Owner(() {
        owner.current = false;
        return server;
      });
      if (chosen == TtsEngine.device) owner.current = false;
      await speech(c).readAloud(
        messageId: 'answer',
        text: text,
        chatId: 'chat',
        owner: owner,
      );
      TextToSpeechState state() => c.read(textToSpeechControllerProvider);
      check(state().status).equals(TtsPlaybackStatus.error);
      check(state().errorMessage).equals('The account changed');
      await speech(c).retry();
      check(state().status).equals(TtsPlaybackStatus.error);
      check(server.voices).isEmpty();
      check(engine.voices).isEmpty();
    });
  }

  for (final chosen in TtsEngine.values) {
    test('an answer whose account goes while the reading before it stops is '
        'read by nobody, with ${chosen.name} chosen', () async {
      final c = settings(chosen);
      await speech(c).readAloud(
        messageId: 'first',
        text: text,
        chatId: 'chat',
        owner: _Owner(() => server),
      );
      final said = [...server.voices, ...engine.voices];
      final owner = _Owner(() => server);
      final stopping = engine.cancelGate = Completer<void>();
      final reading = speech(c).readAloud(
        messageId: 'second',
        text: text,
        chatId: 'chat',
        owner: owner,
      );
      await engine.cancelAsked.future;
      owner.current = false;
      stopping.complete();
      await reading;

      final state = c.read(textToSpeechControllerProvider);
      check(state.activeMessageId).equals('second');
      check(state.status).equals(TtsPlaybackStatus.error);
      check(state.errorMessage).equals('The account changed');
      check([...server.voices, ...engine.voices]).deepEquals(said);
      check(manager.isPlaying).isFalse();
    });
  }

  test('a reading by the answer\'s own server can be paused, though neither '
      'the device nor the selected model has a voice', () async {
    engine.missing = true;
    selectedSpeaks = false;
    final c = settings(TtsEngine.device);
    await speech(c).readAloud(
      messageId: 'answer',
      text: text,
      chatId: 'chat',
      owner: _Owner(() => server),
    );
    check(server.voices).isNotEmpty();
    check(c.read(textToSpeechControllerProvider).available).isTrue();
  });

  test('a server whose voice settings can\'t be read still reads its '
      'answer', () async {
    final c = settings(TtsEngine.server);
    config.fails = true;
    await speech(c).readAloud(
      messageId: 'answer',
      text: text,
      chatId: 'chat',
      owner: _Owner(() => server),
    );
    check(server.voices).isNotEmpty();
    check(engine.voices).isEmpty();
  });

  test(
    'with Server chosen, its voices are listed before anything was read',
    () async {
      config.config = const BackendConfig(
        ttsVoices: [BackendTtsVoice(id: 'heron', name: 'Heron')],
      );
      final c = settings(TtsEngine.server);
      await c.read(backendConfigProvider.future);
      final service = c.read(textToSpeechServiceProvider);
      await service.updateSettings(engine: TtsEngine.server);
      final voices = await service.getAvailableVoices();
      check(voices.map((voice) => voice['id'])).deepEquals(['heron']);
      check(service.serverEngineAvailable).isTrue();
      check(service.serverOffersVoiceChoice).isTrue();
    },
  );

  test('without a voice on the device, an answer nobody may say does not take '
      'Read Aloud away from the others', () async {
    engine.missing = true;
    final c = settings(TtsEngine.device);
    await speech(c).toggleForMessage(messageId: 'elsewhere', text: text);
    final state = c.read(textToSpeechControllerProvider);
    check(state.status).equals(TtsPlaybackStatus.error);
    check(state.available).isTrue();
    check(server.voices).isEmpty();
  });

  test('is asked of the server in its own voice, and only that', () async {
    final c = settings(TtsEngine.server);
    await speech(c).toggleVoiceSample(voiceId: 'heron', text: text, list: list);
    check(server.voices).deepEquals(['heron']);
    check(engine.voices).isEmpty();
    check(manager.config.serverVoice).equals('saved-voice');
  });

  for (final chosen in TtsEngine.values) {
    test('stops while it is on its way from the ${chosen.name}, by its own '
        'button, and never plays', () async {
      final c = settings(chosen);
      final gate = engine.gate = server.gate = Completer<void>();
      final asked = speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      await Future.any([engine.asked.future, server.asked.future]);
      check(sample(c)?.playing).equals(true);

      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      check(sample(c)).isNull();
      gate.complete();
      await asked;
      check(sample(c)).isNull();
      check(manager.isPlaying).isFalse();
    });
  }

  test(
    'ends with the voice list, which leaves another reading alone',
    () async {
      final c = settings(TtsEngine.device);
      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      await speech(c).stopVoiceSample(list);
      check(sample(c)).isNull();
      check(manager.isPlaying).isFalse();

      await speech(c).toggleForMessage(messageId: 'answer', text: text);
      await speech(c).stopVoiceSample(list);
      check(c.read(textToSpeechControllerProvider).activeMessageId)
          .equals('answer');
    },
  );

  test('on its way as the reading before it ends is still called off by its '
      'list', () async {
    final c = settings(TtsEngine.server);
    await speech(c).readAloud(
      messageId: 'answer',
      text: text,
      chatId: 'chat',
      owner: _Owner(() => server),
    );
    final gate = config.gate = Completer<void>();
    final asked = speech(c)
        .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
    await config.asked.future;
    final ended = manager.events.firstWhere((event) => event is TtsCancelled);
    await manager.stop();
    await ended;
    check(sample(c)).equals((playing: true, failed: false, voiceId: 'heron'));

    await speech(c).stopVoiceSample(list);
    gate.complete();
    await asked;
    check(sample(c)).isNull();
    check(server.voices).deepEquals(['saved-voice']);
  });

  test(
    'is ended by the list that asked for it, not by one closed before',
    () async {
      final c = settings(TtsEngine.device);
      final next = Object();
      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: next);
      await speech(c).stopVoiceSample(list);
      check(sample(c)?.playing).equals(true);
      await speech(c).stopVoiceSample(next);
      check(sample(c)).isNull();
    },
  );

  test('does not take the speech of a call', () async {
    final c = settings(TtsEngine.device);
    check(c.read(voiceSamplesAllowedProvider)).isTrue();
    call.begin();
    check(c.read(voiceSamplesAllowedProvider)).isFalse();
    await speech(c).toggleVoiceSample(voiceId: 'heron', text: text, list: list);
    check(sample(c)).isNull();
    check(engine.voices).isEmpty();
  });

  test(
    'that the server refuses is not said by the device, and says so until '
    'it is tried again',
    () => onFakeTime(() async {
      final c = settings(TtsEngine.server);
      server.fails = true;
      final failed = manager.events.firstWhere((event) => event is TtsError);
      await speech(c)
          .toggleVoiceSample(voiceId: 'heron', text: text, list: list);
      await failed;
      check(sample(c)).equals((playing: false, failed: true, voiceId: 'heron'));
      check(engine.voices).isEmpty();

      // The same voice of the same server then.
      server
        ..fails = false
        ..voices.clear()
        ..asked = Completer<void>()
        ..gate = Completer<void>();
      unawaited(speech(c).retry());
      await server.asked.future;
      check(server.voices).deepEquals(['heron']);
      check(engine.voices).isEmpty();
      check(sample(c)).equals((playing: true, failed: false, voiceId: 'heron'));
    }),
  );
}

/// Whose an answer is, as the test says.
final class _Owner extends Fake implements AnswerOwner {
  _Owner(this._speech);
  final FutureOr<ServerSpeechProvider?> Function() _speech;
  bool current = true;

  @override
  bool isCurrent(ServerSpeechRead read) => current;
  @override
  Future<ServerSpeechProvider?> speech(ProviderContainer container) async =>
      _speech();
}

final class _Config extends BackendConfigNotifier {
  final asked = Completer<void>();

  /// Holds the next [refresh].
  Completer<void>? gate;

  BackendConfig? config;
  bool fails = false;

  @override
  Future<BackendConfig?> build() async => config;
  @override
  Future<void> refresh({bool firstWillDo = false}) async {
    if (fails) throw StateError('no settings');
    if (gate == null) return;
    if (!asked.isCompleted) asked.complete();
    await gate!.future;
  }
}

final class _Call extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  void begin() =>
      state = const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.starting);
}

final class _Engine extends Fake implements DeviceSpeechEngine {
  _Engine(this.temp);
  final Directory temp;
  final voices = <String?>[];
  final pitches = <double>[];
  final asked = Completer<void>();
  Completer<void>? gate;

  @override
  Stream<NativeTtsEvent> get events => const Stream.empty();
  @override
  String get engineName => 'test';
  @override
  bool get replacesOnSpeak => true;
  bool missing = false;

  @override
  Future<bool> isAvailable() async => !missing;

  /// Holds the next stop of a reading.
  Completer<void>? cancelGate;
  final cancelAsked = Completer<void>();

  @override
  Future<bool> cancelSynthesis() async {
    if (cancelGate case final gate?) {
      if (!cancelAsked.isCompleted) cancelAsked.complete();
      await gate.future;
    }
    return true;
  }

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
    if (!asked.isCompleted) asked.complete();
    await gate?.future;
    final file = File('${temp.path}/${voices.length}.wav')..createSync();
    return NativeTtsAudio(file.path, const Duration(seconds: 1));
  }
}

final class _Server extends Fake implements ServerSpeechProvider {
  final voices = <String?>[];
  bool fails = false;
  Completer<void> asked = Completer<void>();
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
    if (!asked.isCompleted) asked.complete();
    await gate?.future;
    if (fails) throw StateError('no such voice');
    return (bytes: Uint8List(4), mimeType: 'audio/wav');
  }
}
