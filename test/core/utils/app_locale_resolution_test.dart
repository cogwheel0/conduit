import 'dart:ui';

import 'package:checks/checks.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/main.dart';
import 'package:flutter_test/flutter_test.dart';

Locale _locale(String language, {String? script, String? region}) =>
    Locale.fromSubtags(
      languageCode: language,
      scriptCode: script,
      countryCode: region,
    );

void main() {
  test('the device\'s languages resolve to the first one the app has, and a '
      'region says Traditional Chinese only for Chinese', () {
    const traditional = 'zh-Hant';
    final cases = <(List<Locale>, String?)>[
      ([_locale('pl')], 'pl'),
      ([_locale('de', region: 'AT')], 'de'),
      ([_locale('zh')], 'zh'),
      ([_locale('zh', region: 'CN')], 'zh'),
      ([_locale('zh', script: 'Hans', region: 'CN')], 'zh'),
      ([_locale('zh', script: 'Hant')], traditional),
      ([_locale('zh', script: 'Hant', region: 'HK')], traditional),
      ([_locale('zh', region: 'TW')], traditional),
      ([_locale('zh', region: 'HK')], traditional),
      ([_locale('zh', region: 'MO')], traditional),
      // Cantonese is written in Chinese; the app has no other text for it.
      ([_locale('yue', region: 'HK')], traditional),
      ([_locale('yue', script: 'Hant', region: 'HK')], traditional),
      // A script that says Simplified wins over the region.
      ([_locale('zh', script: 'Hans', region: 'TW')], 'zh'),
      ([_locale('zh', script: 'Hans', region: 'HK')], 'zh'),
      // The region alone says nothing about a language that is not Chinese.
      ([_locale('en', region: 'TW')], 'en'),
      ([_locale('en', region: 'HK')], 'en'),
      ([_locale('en', region: 'MO')], 'en'),
      ([_locale('ja', region: 'TW')], 'ja'),
      ([_locale('pt', region: 'TW'), _locale('de')], 'de'),
      ([_locale('en', region: 'TW'), _locale('zh', region: 'TW')], 'en'),
      // The first language the app has, not the first listed.
      ([_locale('pt', region: 'BR'), _locale('sk'), _locale('en')], 'sk'),
      ([_locale('pt', region: 'BR')], null),
      ([], null),
    ];
    // Both of the app's copies of the rule, and every row each gets wrong.
    final wrong = <String>[
      for (final (device, tag) in cases) ...[
        if (resolveSupportedLocale(
              device,
              AppLocalizations.supportedLocales,
            )?.toLanguageTag()
            case final got when got != tag)
          'the widgets\' strings: $device gave $got, not $tag',
        if (resolveCurrentAppLocale(device)?.toLanguageTag() case final got
            when got != tag)
          'strings read outside the widgets: $device gave $got, not $tag',
      ],
    ];
    check(wrong).isEmpty();
  });
}
