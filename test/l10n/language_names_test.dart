import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// The App Language list names each language in that language, so that a person
/// finds theirs whatever the app is set to.
const _names = {
  'english': 'English',
  'czech': 'Čeština',
  'slovak': 'Slovenčina',
  'polish': 'Polski',
  'deutsch': 'Deutsch',
  'espanol': 'Español',
  'francais': 'Français',
  'italiano': 'Italiano',
  'nederlands': 'Nederlands',
  'russian': 'Русский',
  'chineseSimplified': '简体中文',
  'chineseTraditional': '繁體中文',
  'korean': '한국어',
  'japanese': '日本語',
};

void main() {
  test('every language has its own name in every language', () {
    check(_names).length.equals(AppLocalizations.supportedLocales.length);
    for (final locale in AppLocalizations.supportedLocales) {
      final file = 'lib/l10n/app_$locale.arb';
      final words = jsonDecode(File(file).readAsStringSync()) as Map;
      check(because: file, {
        for (final key in _names.keys) key: words[key],
      }).deepEquals(_names);
    }
  });
}
