import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_system_languages.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

void main() {
  test('the device languages are read again when the device changes '
      'them', () {
    final dispatcher =
        TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
    dispatcher.localesTestValue = const [Locale('de'), Locale('en', 'GB')];
    addTearDown(dispatcher.clearLocalesTestValue);
    final container = ProviderContainer(
      overrides: [
        systemLanguageTagsProvider.overrideWith(flutterSystemLanguageTags),
      ],
    );
    addTearDown(container.dispose);
    // Kept alive, as the core's strings keep it: a provider nobody holds
    // would be read afresh whatever it did.
    container.listen(systemLanguageTagsProvider, (_, _) {});
    check(container.read(systemLanguageTagsProvider))
        .deepEquals(['de', 'en-GB']);

    dispatcher.localesTestValue = const [Locale('fr')];

    check(container.read(systemLanguageTagsProvider)).deepEquals(['fr']);
  });
}
