import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';

/// The languages the device prefers, most wanted first, for the core's
/// `systemLanguageTagsProvider`: read again when the device changes them,
/// which Android does without restarting the app.
List<String> flutterSystemLanguageTags(Ref ref) {
  final binding = WidgetsBinding.instance;
  final observer = _LocalesObserver(ref.invalidateSelf);
  binding.addObserver(observer);
  ref.onDispose(() => binding.removeObserver(observer));
  return [
    for (final locale in binding.platformDispatcher.locales)
      locale.toLanguageTag(),
  ];
}

final class _LocalesObserver with WidgetsBindingObserver {
  _LocalesObserver(this._changed);

  final void Function() _changed;

  @override
  void didChangeLocales(List<Locale>? locales) => _changed();
}
