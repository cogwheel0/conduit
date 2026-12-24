import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/generate_android_strings.dart';

Map<String, Object?> _en(
  String text, {
  Map<String, Object?> placeholders = const {},
}) => {
  'note': text,
  '@note': {'description': 'Invented.', 'placeholders': placeholders},
};

Map<String, String> _generate(Map<String, Map<String, Object?>> arbs) =>
    generateAndroidStrings(arbs, const {'app_note': 'note'});

void main() {
  test('each locale goes to the folder Android looks for it in', () {
    final files = _generate({
      'zh_Hant': {'note': '你好'},
      'zh': {'note': '你好'},
      'de': {'note': 'Hallo'},
      'en': _en('Hello'),
    });
    check(files.keys).deepEquals([
      'values/strings.xml',
      'values-de/strings.xml',
      'values-zh/strings.xml',
      'values-b+zh+Hant/strings.xml',
    ]);
    check(files['values-de/strings.xml']!)
        .contains('<string name="app_note">Hallo</string>');
  });

  test('what the resource compiler would read as markup is escaped', () {
    String value(String text) => _generate({'en': _en(text)}).values.single;
    check(value('It\'s "A & B" <\\\n100%'))
        .contains(r'''>It\'s \"A &amp; B\" &lt;\\\n100%</string>''');
    check(value('@home')).contains(r'>\@home</string>');
    check(value('?')).contains(r'>\?</string>');
  });

  test('placeholders keep their number where a locale reorders them', () {
    final files = _generate({
      'en': _en(
        '{name} is 100% of {count}',
        placeholders: {
          'name': {'type': 'String'},
          'count': {'type': 'int'},
        },
      ),
      'de': {'note': '{count}: {name}'},
    });
    check(files['values/strings.xml']!)
        .contains(r'>%1$s is 100%% of %2$d</string>');
    check(files['values-de/strings.xml']!).contains(r'>%2$d: %1$s</string>');
  });

  test('a plural and a missing translation stop the run', () {
    check(
          () =>
              _generate({'en': _en('{n, plural, one{# file} other{# files}}')}),
        )
        .throws<StringsException>()
        .has((error) => error.message, 'message')
        .contains('note (en): a plural');
    check(() => _generate({'en': _en('Hello'), 'de': {}}))
        .throws<StringsException>()
        .has((error) => error.message, 'message')
        .contains('note (de)');
  });
}
