import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/generate_ios_app_strings.dart';

Map<String, Object?> _en(
  String text, {
  Map<String, String> placeholders = const {},
}) => {
  'note': text,
  '@note': {
    'description': 'Invented.',
    'placeholders': {
      for (final MapEntry(:key, :value) in placeholders.entries)
        key: {'type': value},
    },
  },
};

Map<String, String> _generate(
  Map<String, Map<String, Object?>> arbs, {
  String name = 'app.note',
}) => generateIosAppStrings(arbs, {name: 'note'});

void main() {
  test('each locale goes to the folder iOS looks for it in, escaped', () {
    final files = _generate({
      'zh_Hant': {'note': '你好'},
      'zh': {'note': '你好'},
      'en': _en('Say "hi" \\ 100%\nnext'),
    });
    check(files.keys).deepEquals([
      'en.lproj/Localizable.strings',
      'zh-Hans.lproj/Localizable.strings',
      'zh-Hant.lproj/Localizable.strings',
    ]);
    check(files.values.first)
        .contains(r'"app.note" = "Say \"hi\" \\ 100%\nnext";');
  });

  test('one placeholder is written as SwiftUI looks it up, several keep '
      'their number', () {
    final one = _generate({
      'en': _en('{n} of 100%', placeholders: {'n': 'int'}),
    }, name: '%ld of 100%%');
    check(one.values.single).contains('"%ld of 100%%" = "%ld of 100%%";');

    final two = _generate({
      'en': _en('{name}: {n}', placeholders: {'name': 'String', 'n': 'int'}),
      'de': {'note': '{n} – {name}'},
    });
    check(two['en.lproj/Localizable.strings']!)
        .contains(r'"app.note" = "%1$@: %2$ld";');
    check(two['de.lproj/Localizable.strings']!)
        .contains(r'"app.note" = "%2$ld – %1$@";');
  });

  test('a plural and a missing translation stop the run', () {
    for (final (arbs, why) in [
      (
        {'en': _en('{n, plural, one{# file} other{# files}}')},
        'note (en): a plural',
      ),
      ({'en': _en('Hello'), 'de': <String, Object?>{}}, 'note (de)'),
    ]) {
      check(() => _generate(arbs))
          .throws<StringsException>()
          .has((error) => error.message, 'message')
          .contains(why);
    }
  });

  test('a phrase has the place of the app\'s name iOS looks for', () {
    final files = generateIosShortcutPhrases({
      'en': _en(
        'Ask {applicationName}',
        placeholders: {'applicationName': 'String'},
      ),
      'de': {'note': '{applicationName} fragen'},
    }, {r'Ask with ${applicationName}': 'note'});
    check(files['de.lproj/AppShortcuts.strings']!).contains(
      r'"Ask with ${applicationName}" = "${applicationName} fragen";',
    );
    for (final wrong in ['Fragen', '{applicationName}, {applicationName}']) {
      check(
        () => generateIosShortcutPhrases({
          'en': _en(
            'Ask {applicationName}',
            placeholders: {'applicationName': 'String'},
          ),
          'de': {'note': wrong},
        }, {'Ask': 'note'}),
      ).throws<StringsException>();
    }
  });

  // One missing is said and shown in English in every language.
  test('every word of the shortcuts is in the lists', () {
    final source = File('ios/Runner/ConduitAppIntents.swift')
        .readAsStringSync();
    final phrases = {
      for (final m in RegExp(r'"([^"]*\\\(\.applicationName\)[^"]*)"')
          .allMatches(source))
        m[1]!.replaceAll(r'\(.applicationName)', r'${applicationName}'),
    };
    check(phrases).deepEquals(iosShortcutPhrases.keys.toSet());
    final words = {
      for (final m in RegExp(
        r'(?:LocalizedStringResource = |IntentDescription\(\s*|title: '
        r'|IntentDialog\()"([^"]+)"',
      ).allMatches(source))
        m[1]!,
    };
    check(words.length).equals(18);
    check(words.difference(iosAppStrings.keys.toSet())).isEmpty();
  });

  // Shortcuts shows it as it is: a text of its own would be English in every
  // language, and an error's own text can quote what was sent.
  test('a failed shortcut says a sentence of the lists', () {
    final said = <String>{};
    final thrown = <String>{};
    for (final name in [
      'AppIntentBridge',
      'AppIntentInvocationStore',
      'ConduitAppIntents',
    ]) {
      final source = File('ios/Runner/$name.swift').readAsStringSync();
      for (final m in RegExp(
        r'("error"\s*:|\["error"\]\s*=|throw AppIntentError\.\w+\()'
        r'\s*([\w.]+\(?|\S)',
      ).allMatches(source)) {
        (m[1]!.startsWith('throw') ? thrown : said).add(m[2]!);
      }
      for (final m in RegExp(
        r'let message = ([^\n]*)\n(\s*\?\?[^\n]*)?',
      ).allMatches(source)) {
        check('${m[1]}${m[2] ?? ''}'.replaceAll(RegExp(r'\s+'), ' '))
            .startsWith('result["error"] as? String ?? appLocalized(');
      }
    }
    // `response.error` is Dart's sentence, `message` the one read above.
    check(said).deepEquals({'appLocalized(', 'response.error'});
    check(thrown).deepEquals({'appLocalized(', 'message'});
  });

  // A key looked up by its English and gone from the list, or reworded,
  // shows English in every language without a word.
  test('every text Swift asks for is in the list', () {
    final asked = <String>{};
    final byKey = RegExp(r'\b[a-z]\w*Localized\(\s*"([^"]+)"');
    final byEnglish = RegExp(
      r'(?:LocalizedStringResource = |Text\(|accessibilityLabel\(|name: )'
      r'"([^"\\]+)"',
    );
    for (final path in [
      'ios/Runner',
      'ios/ShareExtension',
      'ios/ConduitWidget',
    ]) {
      for (final file in Directory(path).listSync().whereType<File>()) {
        if (!file.path.endsWith('.swift')) continue;
        final source = file.readAsStringSync();
        asked.addAll([for (final m in byKey.allMatches(source)) m[1]!]);
        if (path == 'ios/ConduitWidget') {
          asked.addAll([for (final m in byEnglish.allMatches(source)) m[1]!]);
        }
      }
    }
    check(asked.length).isGreaterThan(60);
    check(asked.difference(iosAppStrings.keys.toSet())).isEmpty();
  });
}
