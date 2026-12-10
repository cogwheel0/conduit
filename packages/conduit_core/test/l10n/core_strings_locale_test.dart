import 'package:checks/checks.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('a language resolves as the app resolves its own strings', () {
    final cases = <(List<String>, String?)>[
      (['pl'], 'pl'),
      (['pl-PL'], 'pl'),
      (['de_AT'], 'de'),
      // A process locale, as `Platform.localeName` can give it.
      (['fr_CA.UTF-8'], 'fr'),
      (['zh'], 'zh'),
      (['zh-Hans-CN'], 'zh'),
      (['zh-Hant'], 'zh_Hant'),
      (['zh-TW'], 'zh_Hant'),
      (['zh_Hant_HK'], 'zh_Hant'),
      // The app's rule, kept: one of these regions is Traditional Chinese
      // whatever the script or the language.
      (['zh-Hans-TW'], 'zh_Hant'),
      (['en-HK'], 'zh_Hant'),
      // The first language the app has, not the first listed.
      (['pt-BR', 'sk', 'en'], 'sk'),
      (['pt-BR'], null),
      ([''], null),
      ([], null),
    ];
    for (final (tags, locale) in cases) {
      check(because: '$tags', coreStringsLocaleFor(tags)).equals(locale);
    }
  });

  test('the chosen language wins over the device\'s, which wins over '
      'English', () {
    String resolve({String? chosen, List<String> device = const []}) {
      final container = ProviderContainer(
        overrides: [
          appLanguageTagProvider.overrideWithValue(chosen),
          systemLanguageTagsProvider.overrideWithValue(device),
        ],
      );
      addTearDown(container.dispose);
      return container.read(coreStringsProvider).localeName;
    }

    check(resolve(chosen: 'ja', device: ['de-DE'])).equals('ja');
    check(resolve(device: ['de-DE'])).equals('de');
    // A chosen language the app lacks falls to the device's.
    check(resolve(chosen: 'pt', device: ['de-DE'])).equals('de');
    check(resolve(device: ['pt-BR'])).equals('en');
  });
}
