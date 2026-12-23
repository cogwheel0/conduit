import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/l10n/core_strings_locale.dart'
    show systemLanguageTagsProvider;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_providers.dart'
    show appLocaleProvider;

/// The app's strings in its language now, for what asks once, as something
/// happens. It reads the choice as saved, which a language just chosen
/// reaches a moment later: what follows the language uses
/// [appLocalizationsProvider].
AppLocalizations currentAppLocalizations() => _localizationsFor(
  _configuredAppLocale(),
  () => ui.PlatformDispatcher.instance.locales,
);

/// The app's strings in its language, given again when another is chosen in
/// the app or, with System chosen, the device changes its own.
final appLocalizationsProvider = Provider<AppLocalizations>(
  (ref) => _localizationsFor(
    ref.watch(appLocaleProvider),
    () => [
      for (final tag in ref.watch(systemLanguageTagsProvider))
        ?_parseLocaleTag(tag),
    ],
  ),
);

/// Calls [changed] when [appLocalizationsProvider] gives other strings, for
/// as long as [ref]'s provider lives. Through the container, as Riverpod
/// pauses what a provider listens to while nobody listens to it, and one that
/// is only read would never hear of the change.
void listenToAppLanguage(Ref ref, void Function() changed) => ref.onDispose(
  ref.container.listen(appLocalizationsProvider, (_, _) => changed()).close,
);

AppLocalizations _localizationsFor(
  Locale? chosen,
  List<Locale> Function() device,
) => lookupAppLocalizations(
  (chosen == null ? null : resolveCurrentAppLocale([chosen])) ??
      resolveCurrentAppLocale(device()) ??
      const Locale('en'),
);

Locale? _configuredAppLocale() {
  try {
    if (!PreferencesStore.isReady) return null;
    final code = PreferencesStore.getString(PreferenceKeys.localeCode);
    if (code == null || code.isEmpty) return null;
    return _parseLocaleTag(code);
  } catch (_) {
    return null;
  }
}

Locale? _parseLocaleTag(String code) {
  final normalized = code.replaceAll('_', '-');
  final parts = normalized.split('-');
  if (parts.isEmpty || parts.first.isEmpty) return null;

  final language = parts.first;
  String? script;
  String? country;

  for (var i = 1; i < parts.length; i++) {
    final part = parts[i];
    if (part.length == 4) {
      script = '${part[0].toUpperCase()}${part.substring(1).toLowerCase()}';
    } else if (part.length == 2 || part.length == 3) {
      country = part.toUpperCase();
    }
  }

  return Locale.fromSubtags(
    languageCode: language,
    scriptCode: script,
    countryCode: country,
  );
}

@visibleForTesting
Locale? resolveCurrentAppLocale(List<Locale>? locales) {
  if (locales == null || locales.isEmpty) return null;
  final supported = AppLocalizations.supportedLocales;

  for (final device in locales) {
    final prefersTraditional = _prefersTraditionalChinese(device);
    final deviceLanguage = device.languageCode.toLowerCase();
    final deviceScript = device.scriptCode?.toLowerCase();
    final deviceCountry = device.countryCode?.toUpperCase();

    for (final loc in supported) {
      if (loc.languageCode.toLowerCase() != deviceLanguage) continue;
      final locScript = loc.scriptCode?.toLowerCase();
      final scriptMatches =
          locScript != null &&
          locScript.isNotEmpty &&
          (locScript == deviceScript ||
              (loc.languageCode == 'zh' &&
                  locScript == 'hant' &&
                  prefersTraditional));
      if (!scriptMatches) continue;

      final locCountry = loc.countryCode?.toUpperCase();
      final countryMatches =
          locCountry == null ||
          locCountry.isEmpty ||
          locCountry == deviceCountry;
      if (countryMatches) return loc;
    }

    if (prefersTraditional) {
      for (final loc in supported) {
        if (loc.languageCode == 'zh' && loc.scriptCode == 'Hant') return loc;
      }
    }

    for (final loc in supported) {
      if (loc.languageCode.toLowerCase() == deviceLanguage) return loc;
    }
  }

  return null;
}

bool _prefersTraditionalChinese(Locale locale) {
  final script = locale.scriptCode?.toLowerCase();
  if (script == 'hant') return true;
  if (script == 'hans') return false;

  // A region says how Chinese, Cantonese included, is written there, and
  // nothing about any other language: English (Taiwan) is English.
  final language = locale.languageCode.toLowerCase();
  if (language != 'zh' && language != 'yue') return false;

  final country = locale.countryCode?.toUpperCase();
  return country == 'TW' || country == 'HK' || country == 'MO';
}
