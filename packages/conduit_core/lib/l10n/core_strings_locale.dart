import 'dart:io' show Platform;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/host_ports.dart';

import 'core_strings.dart';

/// The languages the device prefers, most wanted first, as BCP-47 tags.
///
/// The default knows only the process's own locale. A host that can read
/// the whole list binds it, as `main.dart` does, so a device whose first
/// language the app lacks gets its second, as the app's own strings do.
final systemLanguageTagsProvider = Provider<List<String>>(
  (ref) => <String>[Platform.localeName],
);

/// The locale of [CoreStrings] for the first of [tags] the app has a
/// language for; null when it has none of them.
///
/// The rule the app resolves its own localizations by (`lib/main.dart`),
/// kept the same so the core's text is in the language the rest of the app
/// is in: a tag with the `Hant` script is Traditional Chinese, and so is
/// Chinese or Cantonese with a Taiwan, Hong Kong or Macau region and no
/// `Hans` script; any other matches on its language alone.
String? coreStringsLocaleFor(Iterable<String> tags) {
  for (final tag in tags) {
    final parts = tag
        .split('.')
        .first
        .split('@')
        .first
        .replaceAll('_', '-')
        .split('-');
    final language = parts.first.toLowerCase();
    if (language.isEmpty) continue;
    String? script;
    String? region;
    for (final part in parts.skip(1)) {
      if (part.length == 4) {
        script = part.toLowerCase();
      } else if (part.length == 2 || part.length == 3) {
        region = part.toUpperCase();
      }
    }
    final traditional =
        script == 'hant' ||
        (script != 'hans' &&
            const {'zh', 'yue'}.contains(language) &&
            const {'TW', 'HK', 'MO'}.contains(region));
    if (traditional) return 'zh_Hant';
    if (CoreStrings.locales.contains(language)) return language;
  }
  return null;
}

/// The locale the core words its text in: the language chosen in the app
/// ([appLanguageTagProvider]), else the device's, else English.
final coreStringsLocaleProvider = Provider<String>((ref) {
  final chosen = ref.watch(appLanguageTagProvider);
  return (chosen == null ? null : coreStringsLocaleFor([chosen])) ??
      coreStringsLocaleFor(ref.watch(systemLanguageTagsProvider)) ??
      'en';
});

/// The core's strings in the app's language. A provider that watches it is
/// built again when the language changes.
final coreStringsProvider = Provider<CoreStrings>(
  (ref) => CoreStrings.of(ref.watch(coreStringsLocaleProvider)),
);
