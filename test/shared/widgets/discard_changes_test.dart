import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/discard_changes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  for (final gone in [false, true]) {
    testWidgets(
      'Discard closes the form '
      '${gone ? 'only while it is there, never the page under it' : 'over its page'}',
      (tester) async {
        final key = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: key,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Text('the list'),
          ),
        );
        final navigator = key.currentState!;
        final form = MaterialPageRoute<void>(
          builder: (_) =>
              const DiscardChangesScope(dirty: true, child: Text('a form')),
        );
        navigator
            .push(MaterialPageRoute<void>(builder: (_) => const Text('a page')))
            .ignore();
        navigator.push(form).ignore();
        await tester.pumpAndSettle();
        await navigator.maybePop();
        await tester.pumpAndSettle();
        final discard = find.text('Discard');
        check(discard.evaluate()).length.equals(1);

        if (gone) navigator.removeRoute(form);
        await tester.pump();
        await tester.tap(discard);
        await tester.pumpAndSettle();
        check(find.text('a form').evaluate()).isEmpty();
        check(find.text('a page').evaluate()).length.equals(1);
      },
    );
  }
}
