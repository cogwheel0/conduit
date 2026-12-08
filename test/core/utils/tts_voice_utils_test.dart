import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit/core/utils/tts_voice_utils.dart';
import 'package:conduit/l10n/app_localizations_en.dart';

void main() {
  final l10n = AppLocalizationsEn();

  group('TTS voice utils', () {
    const catalog = <Map<String, dynamic>>[
      {
        'id': 'maple',
        'name': 'Maple',
        'locale': 'en_US',
        'languageName': 'English (US)',
      },
      {
        'id': 'willow',
        'name': 'Willow',
        'locale': 'EN-us',
        'languageName': 'English (US)',
      },
      {
        'id': 'iris',
        'name': 'Iris',
        'language': 'fr-FR',
        'languageName': 'French',
      },
      {'id': 'plain', 'name': 'Plain'},
    ];

    test('language filters normalize locales and remove duplicate groups', () {
      expect(buildTtsVoiceLanguageOptions(catalog), [
        (code: 'en-us', label: 'English (US)'),
        (code: 'fr-fr', label: 'French'),
      ]);
    });

    test('a language filter keeps only matching voices', () {
      final voices = buildTtsVoiceOptions(
        l10n,
        TtsEngine.server,
        catalog,
        languageCode: 'EN_us',
      );
      expect(voices.map((v) => v.id), ['maple', 'willow']);
    });

    test('all languages retains voices without language metadata', () {
      expect(
        buildTtsVoiceOptions(l10n, TtsEngine.server, catalog),
        hasLength(4),
      );
    });

    test('device voice ids prefer native identifiers', () {
      final voice = {
        'id': 'com.apple.voice.compact.en-US.Samantha',
        'identifier': 'com.apple.voice.enhanced.en-US.Samantha',
        'name': 'Samantha',
      };

      check(ttsVoiceIdFor(TtsEngine.device, voice))
          .equals('com.apple.voice.enhanced.en-US.Samantha');
    });

    test('selected option resolves legacy saved names to native ids', () {
      final voices = [
        {
          'id': 'com.apple.voice.compact.en-US.Samantha',
          'identifier': 'com.apple.voice.enhanced.en-US.Samantha',
          'name': 'Samantha',
          'locale': 'en-US',
        },
      ];
      final settings = const AppSettings().copyWith(ttsVoice: 'Samantha');

      check(selectedTtsVoiceOptionId(settings, voices))
          .equals('com.apple.voice.enhanced.en-US.Samantha');
      check(ttsVoiceMatchesSettings(settings, voices.single)).isTrue();
    });

    test('builds display labels and subtitles consistently', () {
      final options = buildTtsVoiceOptions(l10n, TtsEngine.device, [
        {
          'identifier': 'com.apple.voice.enhanced.en-US.Samantha',
          'name': 'Samantha',
          'displayName': 'Samantha',
          'locale': 'en-US',
          'qualityName': 'Enhanced',
        },
      ]);

      check(options).length.equals(1);
      check(options.single.label).equals('Samantha');
      check(options.single.subtitle).equals('en-US · Enhanced');
    });

    test('includes native iOS voice metadata in subtitles', () {
      final options = buildTtsVoiceOptions(l10n, TtsEngine.device, [
        {
          'identifier': 'com.apple.voice.personal.en-US.Example',
          'name': 'Example',
          'displayName': 'Example (Personal Voice)',
          'locale': 'en-US',
          'languageName': 'English (United States)',
          'qualityName': 'Premium',
          'isPersonalVoice': true,
        },
      ]);

      check(options).length.equals(1);
      check(options.single.label).equals('Example (Personal Voice)');
      check(options.single.subtitle)
          .equals('English (United States) · Premium · Personal Voice');
    });

    test('distinguishes on-device and network Android voices in subtitles', () {
      final options = buildTtsVoiceOptions(l10n, TtsEngine.device, [
        {
          'identifier': 'en-us-x-iob-local',
          'name': 'en-us-x-iob-local',
          'locale': 'en-US',
          'qualityName': 'High',
          'requiresNetwork': false,
        },
        {
          'identifier': 'en-us-x-iob-network',
          'name': 'en-us-x-iob-network',
          'locale': 'en-US',
          'qualityName': 'High',
          'requiresNetwork': true,
        },
      ]);

      check(options).length.equals(2);
      check(options[0].id).equals('en-us-x-iob-local');
      check(options[0].label).equals('EN-US (IOB)');
      check(options[0].subtitle).equals('en-US · High · On device');
      check(options[1].id).equals('en-us-x-iob-network');
      check(options[1].label).equals('EN-US (IOB)');
      check(options[1].subtitle).equals('en-US · High · Requires network');
    });
  });
}
