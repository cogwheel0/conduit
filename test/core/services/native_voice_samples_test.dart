import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_voice_samples.dart';
import 'package:conduit/core/utils/tts_voice_utils.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reads aloud without an engine: what is asked for stays on its way.
final class _Speech extends TextToSpeechController {
  final said = <TtsVoiceSample?>[];
  int stops = 0;

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> toggleForMessage({
    required String messageId,
    required String text,
    TtsVoiceSample? sample,
  }) async {
    said.add(sample);
    state = TextToSpeechState(
      status: TtsPlaybackStatus.loading,
      activeMessageId: messageId,
    );
  }

  @override
  Future<void> stop() async {
    stops++;
    state = const TextToSpeechState();
  }

  void fail() => state = state.copyWith(status: TtsPlaybackStatus.error);
}

final class _Call extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  void become(ChatVoiceModePhase phase) =>
      state = ChatVoiceModeSnapshot(phase: phase);
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.updateOptionSamples',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  late _Speech speech;
  late _Call call;
  late NativeVoiceSamples samples;
  late ProviderContainer container;

  /// What the native list was told last: the row, the option that plays,
  /// whether its buttons are on, the Stop label and the notice.
  late List<Object?> shown;

  setUp(() {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.localeCode: 'en'}),
    );
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    shown = const [];
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      shown = message! as List<Object?>;
      return <Object?>[null];
    });
    speech = _Speech();
    call = _Call();
    container = ProviderContainer(
      overrides: [
        textToSpeechControllerProvider.overrideWith(() => speech),
        chatVoiceModeControllerProvider.overrideWith(() => call),
      ],
    );
    addTearDown(container.dispose);
    samples = NativeVoiceSamples(container);
    addTearDown(samples.close);
  });

  tearDown(() {
    messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    PreferencesStore.debugReset();
  });

  Future<void> send(String id, Object? value) {
    samples.handle(
      NativeSheetControlChanged(id: 'tts-voice-picker-$id', value: value),
    );
    return container.pump();
  }

  test(
    'the native list hears which voice plays, and that one failed',
    () async {
      await send('samples', true);
      check(shown).deepEquals(['tts-voice-picker', null, true, 'Stop', null]);

      await send('sample', 'heron');
      check(shown[1]).equals('heron');
      await send('sample', ttsSystemDefaultVoiceId);
      check(shown[1]).equals(ttsSystemDefaultVoiceId);
      check(speech.said).deepEquals([(voice: 'heron'), (voice: null)]);

      speech.fail();
      await container.pump();
      check(shown[1]).isNull();
      check(shown[4]).equals('This voice can’t be played right now.');
      await send('sample', 'heron');
      check(shown[4]).isNull();
      await send('sample', 'heron');
      check(shown[1]).isNull();
    },
  );

  for (final (how, end) in [
    ('the list is left', () => send('samples', false)),
    (
      'Settings is closed',
      () async => samples.handle(const NativeSheetDismissed()),
    ),
  ]) {
    test('its sample ends when $how, and a late tap plays nothing', () async {
      await send('samples', true);
      await send('sample', 'heron');
      await end();
      check(speech.stops).equals(1);
      await send('sample', 'egret');
      check(speech.said).length.equals(1);
    });
  }

  test('its buttons are off during a call, which ends the sample', () async {
    await send('samples', true);
    await send('sample', 'heron');
    call.become(ChatVoiceModePhase.starting);
    await container.pump();
    check(speech.stops).equals(1);
    check(shown[2]).equals(false);
    await send('sample', 'heron');
    check(speech.said).length.equals(1);

    call.become(ChatVoiceModePhase.idle);
    await container.pump();
    check(shown[2]).equals(true);
  });
}
