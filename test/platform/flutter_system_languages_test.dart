import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_system_languages.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

void main() {
  testWidgets('the device languages are read again when the device '
      'changes them', (tester) async {
    tester.platformDispatcher.localesTestValue = const [
      Locale('de'),
      Locale('en', 'GB'),
    ];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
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

    tester.platformDispatcher.localesTestValue = const [Locale('fr')];

    check(container.read(systemLanguageTagsProvider)).deepEquals(['fr']);
  });
}
