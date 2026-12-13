import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';

import '../../tool/generate_core_strings.dart';

Map<String, Object?> _en(Map<String, Object?> messages) => {
  '@@locale': 'en',
  for (final MapEntry(:key, :value) in messages.entries) ...{
    key: value is (String, Map<String, Object?>) ? value.$1 : value,
    '@$key': {
      'description': 'Invented $key.',
      if (value is (String, Map<String, Object?>)) 'placeholders': value.$2,
    },
  },
};

/// The app's locale for one of the table's.
Locale _locale(String arbLocale) {
  final parts = arbLocale.split('_');
  return Locale.fromSubtags(
    languageCode: parts.first,
    scriptCode: parts.length > 1 ? parts[1] : null,
  );
}

void main() {
  test('a class per locale, a getter per key, escaped for Dart', () {
    final out = generateCoreStrings(
      {
        'en': _en({'note': 'It\'s \$5 \\ "done"\nnext'}),
        'pl': {'note': 'Gotowe'},
        'zh_Hant': {'note': '完成'},
      },
      ['note'],
    );
    check(out)
      ..contains(
        "static const List<String> locales = <String>['en', 'pl', 'zh_Hant'];",
      )
      ..contains("    'pl' => const _CoreStringsPl(),")
      ..contains("    'zh_Hant' => const _CoreStringsZhHant(),")
      ..contains('    _ => const _CoreStringsEn(),')
      ..contains(
        '  String get note => '
        "'It\\'s \\\$5 \\\\ \"done\"\\nnext';",
      )
      ..contains("  String get note => 'Gotowe';");
  });

  test('placeholders are parameters, and a plural is the call Flutter '
      'makes', () {
    final out = generateCoreStrings(
      {
        'en': _en({
          'boxes': (
            '{room}: {count, plural, =0{none} =1{# box} other{{count}boxes}} left',
            {
              'room': {'type': 'String'},
              'count': {'type': 'int'},
            },
          ),
        }),
        'pl': {
          'boxes': '{count, plural, one{# pudło} few{# pudła} many{# pudeł} other{# pudła}}',
        },
      },
      ['boxes'],
    );
    check(out)
      ..contains('  String boxes(Object room, int count);')
      // `#` stays a `#`, as Flutter's own localizations leave it; braces
      // only where the text after would join the name.
      ..contains(
        "  String boxes(Object room, int count) => '\$room: "
        '\${intl.Intl.pluralLogic(count, locale: localeName, '
        "zero: 'none', one: '# box', other: '\${count}boxes')} left';",
      )
      ..contains(
        '  String boxes(Object room, int count) => '
        'intl.Intl.pluralLogic(count, locale: localeName, '
        "one: '# pudło', few: '# pudła', "
        "many: '# pudeł', other: '# pudła');",
      );
  });

  test('what the table cannot read as Flutter does fails with the key', () {
    void fails(
      String why, {
      String message = 'Fine',
      Map<String, Object?>? ph,
      String key = 'odd',
      Map<String, Object?>? other,
    }) {
      check(
          because: why,
          () => generateCoreStrings(
            {
              'en': _en({key: ph == null ? message : (message, ph)}),
              'de': ?other,
            },
            [key],
          ),
        ).throws<StringsException>().has((e) => e.message, 'message')
        ..contains(key)
        ..contains(why);
    }

    fails('"select" arguments', message: '{who, select, a{A} other{B}}');
    fails('plural case "=3"', message: '{n, plural, =3{three} other{more}}');
    fails(
      'plural inside a plural',
      message: '{n, plural, other{{m, plural, other{x}}}}',
    );
    fails(
      'typed DateTime',
      message: 'On {d}',
      ph: {
        'd': {'type': 'DateTime'},
      },
    );
    fails(
      'has a format',
      message: '{n}',
      ph: {
        'n': {'type': 'int', 'format': 'compact'},
      },
    );
    // A translation missing, or using a placeholder the template lacks.
    fails('odd (de)', other: <String, Object?>{});
    fails('{name}', other: {'odd': 'Hallo {name}'});
    // Names the class cannot give a member or a parameter.
    fails('CoreStrings already has', key: 'localeName');
    fails('Dart getter', key: 'switch');
    fails('Dart parameter', message: '{intl}');
  });

  test('a string reads as the app\'s own localizations read it, in every '
      'language', () {
    check(CoreStrings.locales.toSet()).deepEquals({
      for (final locale in AppLocalizations.supportedLocales)
        lookupAppLocalizations(locale).localeName,
    });
    for (final arbLocale in CoreStrings.locales) {
      final core = CoreStrings.of(arbLocale);
      final app = lookupAppLocalizations(_locale(arbLocale));
      check(core.localeName).equals(app.localeName);
      check(
        because: arbLocale,
        core.settingsRowNotAvailable,
      ).equals(app.settingsRowNotAvailable);
      check(
        because: arbLocale,
        core.advancedFeaturesFooter,
      ).equals(app.advancedFeaturesFooter);
      // A name and a number, each put where the language puts it.
      check(
        because: arbLocale,
        core.modelSystemPromptTitle('Sample Model'),
      ).equals(app.modelSystemPromptTitle('Sample Model'));
      check(
        because: arbLocale,
        core.accessibleModelsCount(7),
      ).equals(app.accessibleModelsCount(7));
      // Every plural category a language has, and the counts on either side
      // of each.
      for (final count in [
        0,
        1,
        2,
        3,
        4,
        5,
        11,
        12,
        21,
        22,
        25,
        100,
        1000000,
      ]) {
        check(
          because: '$arbLocale, $count',
          core.quickActionsSelectedCount(count),
        ).equals(app.quickActionsSelectedCount(count));
      }
    }
  });
}
