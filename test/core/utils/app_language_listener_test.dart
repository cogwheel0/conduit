import 'package:checks/checks.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/platform/flutter_system_languages.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

/// As the home screen's shortcuts and the native sheets have it: a provider
/// the app reads once and nobody listens to.
void main() {
  test('a provider that is only read hears every change of language', () async {
    final device =
        TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher
          ..localesTestValue = const [Locale('en')];
    addTearDown(device.clearLocalesTestValue);
    final heard = <String>[];
    final reader = Provider<void>((ref) {
      listenToAppLanguage(
        ref,
        () => heard.add(ref.read(appLocalizationsProvider).localeName),
      );
    });
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        systemLanguageTagsProvider.overrideWith(flutterSystemLanguageTags),
      ],
    );
    addTearDown(container.dispose);
    container.read(reader);
    Future<void> choose(Locale? locale) =>
        container.read(appLocaleProvider.notifier).setLocale(locale);

    device.localesTestValue = const [Locale('de')];
    await pumpEventQueue();
    check(heard).deepEquals(['de']);

    await choose(const Locale('fr'));
    await pumpEventQueue();
    check(heard).deepEquals(['de', 'fr']);

    // The app no longer follows the device.
    device.localesTestValue = const [Locale('es')];
    await pumpEventQueue();
    check(heard).deepEquals(['de', 'fr']);

    await choose(null);
    await pumpEventQueue();
    check(heard).deepEquals(['de', 'fr', 'es']);
  });
}

final class _Storage extends Fake implements OptimizedStorageService {
  @override
  String? getLocaleCode() => null;

  @override
  Future<void> setLocaleCode(String? code) async {}
}
