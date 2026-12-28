import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart'
    show
        buildNativeAutoSendItem,
        buildNativeReadFinishedItem,
        nativeAccountAutoSendId,
        nativeAccountReadFinishedId;
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit/l10n/app_localizations_de.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/app_localizations_ja.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final l10n = AppLocalizationsEn();

  test('voice picker contains an All languages filter without a separate language row', () {
    const voices = <Map<String, dynamic>>[
      {
        'id': 'maple',
        'name': 'Maple',
        'locale': 'en-US',
        'languageName': 'English (US)',
      },
      {
        'id': 'iris',
        'name': 'Iris',
        'locale': 'fr-FR',
        'languageName': 'French',
      },
    ];
    final parts = buildNativeAudioSheetParts(
      l10n,
      const AppSettings(ttsEngine: TtsEngine.server, ttsServerVoiceId: 'maple'),
      ttsVoices: voices,
    );
    final rows = parts.mainSections.expand((section) => section.items);
    expect(rows.where((item) => item.id == 'tts-voice-language'), isEmpty);
    final picker = rows.singleWhere((item) => item.id == 'tts-voice-picker');
    expect(picker.filterAllLabel, 'All Languages');
    expect(picker.options.map((option) => option.label), [
      l10n.ttsSystemDefault,
      'Maple',
      'Iris',
    ]);
    expect(picker.options.map((option) => option.filterGroup), [
      '',
      'English (US)',
      'French',
    ]);
    expect(picker.value, 'maple');
    expect(picker.options.map((option) => option.sampleLabel), [
      'Play a sample of System Default',
      'Play a sample of Maple',
      'Play a sample of Iris',
    ]);
  });

  test('Auto-Send is there for either engine, off and dimmed while its state '
      'is not known', () {
    for (final engine in SttPreference.values) {
      for (final on in [null, false, true]) {
        final row = buildNativeAudioSheetParts(
          l10n,
          AppSettings(sttPreference: engine),
          autoSend: buildNativeAutoSendItem(l10n, (on: on, account: true)),
        ).mainSections
            .expand((section) => section.items)
            .singleWhere((item) => item.id == nativeAccountAutoSendId);
        expect((row.value, row.disabled), (on ?? false, on == null));
      }
    }
  });

  test('Auto-Playback Response is the last row under Text to Speech, dimmed '
      'while its state is not known', () {
    for (final on in [null, false, true]) {
      final row = buildNativeAudioSheetParts(
        l10n,
        const AppSettings(),
        readFinished: buildNativeReadFinishedItem(l10n, (
          on: on,
          account: true,
        )),
      ).mainSections
          .singleWhere(
            (section) => section.items.any((item) => item.id == 'tts-preview'),
          )
          .items
          .last;
      expect(
        (row.id, row.value, row.disabled),
        (nativeAccountReadFinishedId, on ?? false, on == null),
      );
    }
  });

  test('the native About page links the open source licenses', () {
    final items = buildNativeAboutItems(
      l10n,
      appVersion: '4.1.8 (149)',
      serverName: 'Open WebUI',
      serverVersion: '0.11.4',
    );

    final licenses = items.singleWhere(
      (item) => item.id == NativeSheetRoutes.openSourceLicenses,
    );
    check(licenses.title).equals('Open Source Licenses');
    check(items.map((item) => item.id)).contains('server-version');
  });

  test('the Hermes-only About page has no server rows', () {
    final ids = buildNativeAboutItems(
      l10n,
      appVersion: '4.1.8',
    ).map((item) => item.id);

    check(ids).not((it) => it.contains('server-name'));
    check(ids).contains(NativeSheetRoutes.openSourceLicenses);
  });

  test('native Settings titles follow the app language', () {
    final de = AppLocalizationsDe();
    check(nativeSettingsTitle(de)).equals('Einstellungen');
    check(nativeProfileTitle(de)).equals('Profil');
    check(nativeAiMemoryTitle(de)).equals('KI und Erinnerung');

    final ja = AppLocalizationsJa();
    check(nativeSettingsTitle(ja)).equals('設定');
    check(nativeChatsTitle(ja)).equals('チャット');
    check(nativeAiMemoryTitle(ja)).equals('AIとメモリ');

    check(nativeSettingsTitle(l10n)).equals('Settings');
  });

  test('OpenRouter image model item is exposed for the native Chats sheet', () {
    final item = buildNativeOpenRouterImageGenerationModelItem(
      l10n,
      models: const [
        Model(
          id: 'direct:openrouter:model',
          name: 'OpenRouter model',
          capabilities: {'openrouter': true, 'image_generation': true},
        ),
      ],
      selectedModelId: 'openai/gpt-5-image-mini',
    );

    check(item).isNotNull();
    check(item!.id).equals('default-image-generation-model');
    check(item.subtitle).equals('openai/gpt-5-image-mini');
  });

  test('native image model item stays hidden without the OpenRouter tool', () {
    final item = buildNativeOpenRouterImageGenerationModelItem(
      l10n,
      models: const [
        Model(
          id: 'openwebui:model',
          name: 'OpenWebUI model',
          capabilities: {'openrouter': false, 'image_generation': true},
        ),
      ],
      selectedModelId: null,
    );

    check(item).isNull();
  });

  test('an engine that cannot work now is greyed, and says so when chosen', () {
    final parts = buildNativeAudioSheetParts(
      l10n,
      const AppSettings(ttsEngine: TtsEngine.server),
      availability: const NativeVoiceEngineAvailability(
        serverRecognition: false,
        serverSpeech: false,
      ),
    );
    final sections = parts.mainSections;
    NativeSheetItemConfig row(String id) => sections
        .expand((section) => section.items)
        .singleWhere((item) => item.id == id);
    bool enabled(String rowId, String option) =>
        row(rowId).options.singleWhere((o) => o.id == option).enabled;

    check(enabled('stt-engine', 'serverOnly')).isFalse();
    check(enabled('stt-engine', 'deviceOnly')).isTrue();
    check(enabled('tts-engine', 'server')).isFalse();
    // Device recognition is chosen and works: no warning under it.
    final stt = sections.singleWhere(
      (section) => section.items.any((item) => item.id == 'stt-engine'),
    );
    check(stt.footer).isNull();
    final tts = sections.singleWhere(
      (section) => section.items.any((item) => item.id == 'tts-engine'),
    );
    check(tts.footer).equals(l10n.ttsServerUnavailableWarning);
  });

  for (final lacks in [true, false]) {
    test('Server chosen where it cannot listen names ${lacks ? 'the missing '
              'Voice Provider' : 'no Voice Provider'}', () {
      final parts = buildNativeAudioSheetParts(
        l10n,
        const AppSettings(sttPreference: SttPreference.serverOnly),
        availability: NativeVoiceEngineAvailability(
          serverRecognition: false,
          lacksVoiceProvider: lacks,
        ),
      );
      final stt = parts.mainSections.singleWhere(
        (section) => section.items.any((item) => item.id == 'stt-engine'),
      );
      check(stt.footer).equals(
        lacks ? l10n.voiceProviderNotSetUp : l10n.sttServerUnavailableWarning,
      );
    });
  }

  test('native barge-in toggle is off by default', () {
    final parts = buildNativeAudioSheetParts(l10n, const AppSettings());
    final bargeIn = parts.mainSections
        .expand((section) => section.items)
        .singleWhere((item) => item.id == 'voice-barge-in');

    check(bargeIn.kind).equals(NativeSheetItemKind.toggle);
    check(bargeIn.title).equals(l10n.voiceBargeIn);
    check(bargeIn.subtitle).equals(l10n.voiceBargeInDescription);
    check(bargeIn.value).equals(false);
  });

  for (final stt in SttPreference.values) {
    for (final tts in TtsEngine.values) {
      for (final enabled in [false, true]) {
        test('native barge-in reflects $enabled with $stt and $tts', () {
          final parts = buildNativeAudioSheetParts(
            l10n,
            AppSettings(
              sttPreference: stt,
              ttsEngine: tts,
              voiceBargeInEnabled: enabled,
            ),
          );
          final bargeIn = parts.mainSections
              .expand((section) => section.items)
              .singleWhere((item) => item.id == 'voice-barge-in');

          check(bargeIn.kind).equals(NativeSheetItemKind.toggle);
          if (stt == SttPreference.serverOnly) {
            check(bargeIn.disabled).isTrue();
            check(bargeIn.value).equals(false);
            check(bargeIn.subtitle)
                .equals(l10n.voiceBargeInDeviceOnlyDescription);
          } else {
            check(bargeIn.disabled).isFalse();
            check(bargeIn.value).equals(enabled);
            check(bargeIn.subtitle).equals(l10n.voiceBargeInDescription);
          }
        });
      }
    }
  }

  group('native Voice provider', () {
    final openAi = DirectConnectionProfile(
      id: 'voice',
      name: 'OpenAI',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://api.openai.com/v1',
    );

    Iterable<NativeSheetItemConfig> items(NativeSheetDetailConfig detail) =>
        detail.sections.expand((section) => section.items);

    test('shows its model fields only once a connection is chosen', () {
      final none = buildNativeAudioSheetParts(
        l10n,
        const AppSettings(),
        voiceProviderCandidates: [openAi],
      );
      check(items(none.voiceProviderDetail).map((item) => item.id))
          .deepEquals(['voice-provider-connection']);

      final chosen = buildNativeAudioSheetParts(
        l10n,
        AppSettings(
          directVoiceProvider: DirectVoiceProviderSettings.forConnection(
            openAi,
          ),
        ),
        voiceProviderCandidates: [openAi],
      );
      final fields = {
        for (final item in items(chosen.voiceProviderDetail))
          item.id: item.value,
      };
      check(fields).deepEquals({
        'voice-provider-connection': 'voice',
        'voice-provider-transcription-model': 'whisper-1',
        'voice-provider-speech-model': 'tts-1',
        'voice-provider-speech-voice': 'alloy',
        'voice-provider-realtime-model': 'gpt-realtime-2.1-mini',
        'voice-provider-realtime-voice': 'marin',
        'voice-provider-realtime-instructions': '',
      });
      check(nativeVoiceProviderFieldIds.keys.toSet())
          .deepEquals(fields.keys.toSet()..remove('voice-provider-connection'));
    });

    test('a removed connection reads as none', () {
      final parts = buildNativeAudioSheetParts(
        l10n,
        const AppSettings(
          directVoiceProvider: DirectVoiceProviderSettings(profileId: 'gone'),
        ),
        voiceProviderCandidates: [openAi],
      );

      final row = parts.mainSections
          .expand((section) => section.items)
          .singleWhere((item) => item.id == NativeSheetRoutes.voiceProvider);
      check(row.subtitle).equals(l10n.voiceProviderNone);
      check(items(parts.voiceProviderDetail).map((item) => item.id))
          .deepEquals(['voice-provider-connection']);
    });

    test('server voices are offered only where the backend lists them', () {
      bool offersPicker({required bool serverOffersVoiceChoice}) =>
          buildNativeAudioSheetParts(
                l10n,
                const AppSettings(ttsEngine: TtsEngine.server),
                serverOffersVoiceChoice: serverOffersVoiceChoice,
              ).mainSections
              .expand((section) => section.items)
              .any((item) => item.id == 'tts-voice-picker');

      check(offersPicker(serverOffersVoiceChoice: true)).isTrue();
      check(offersPicker(serverOffersVoiceChoice: false)).isFalse();
    });
  });

  test('cloud and device voices share one speed, offered in its steps', () {
    for (final engine in TtsEngine.values) {
      final parts = buildNativeAudioSheetParts(
        l10n,
        AppSettings(ttsEngine: engine, ttsSpeed: 1.25),
      );
      final speed = parts.mainSections
          .expand((section) => section.items)
          .singleWhere((item) => item.id == 'tts-speed');

      check(speed.value).equals('1.25');
      check(speed.options.map((option) => option.label)).deepEquals([
        '0.25×',
        '0.5×',
        '0.75×',
        '1×',
        '1.25×',
        '1.5×',
        '1.75×',
        '2×',
      ]);
      check(speed.subtitle).isNull();
    }
  });

  test('speech to text says what the chosen engine does', () {
    for (final (preference, description) in [
      (SttPreference.deviceOnly, l10n.sttEngineDeviceDescription),
      (SttPreference.serverOnly, l10n.sttEngineServerDescription),
    ]) {
      final row = buildNativeAudioSheetParts(
        l10n,
        AppSettings(sttPreference: preference),
      ).mainSections.expand((section) => section.items).singleWhere(
        (item) => item.id == 'stt-engine',
      );
      check(row.value).equals(preference.name);
      check(row.subtitle).equals(description);
    }
  });

  test('the call mode is a one-line choice; its group\'s footer says what '
      'the chosen mode does', () {
    for (final (mode, description) in [
      (VoiceCallMode.auto, l10n.voiceCallModeRealtimeDescription),
      (VoiceCallMode.standard, l10n.voiceCallModeStandardDescription),
    ]) {
      final parts = buildNativeAudioSheetParts(
        l10n,
        AppSettings(voiceCallMode: mode),
      );
      final section = parts.mainSections.singleWhere(
        (section) => section.items.any((item) => item.id == 'voice-call-mode'),
      );
      final row = section.items.single;

      check(row.kind).equals(NativeSheetItemKind.segment);
      check(row.value).equals(mode.name);
      check(row.subtitle).isNull();
      check(section.footer).equals(description);
    }
  });
}
