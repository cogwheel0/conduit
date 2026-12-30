import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/sign_out_options_dialog.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show fullSignOutReplyGuardProvider;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('sign-out defaults to clearing server details', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 667);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    bool? result;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          deviceChatsExistProvider.overrideWithValue(() async => false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showSignOutOptionsDialog(context);
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final checkbox = tester.widget<CheckboxListTile>(
      find.byKey(const Key('sign-out-keep-server-details')),
    );
    expect(checkbox.value, isFalse);
    expect(find.text('Keep Server Details'), findsOneWidget);
    expect(
      find.textContaining("data on your servers aren't affected"),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('sign-out-confirm')));
    await tester.pumpAndSettle();
    expect(result, isFalse);
  });

  testWidgets('sign-out can retain server details explicitly', (tester) async {
    bool? result;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          deviceChatsExistProvider.overrideWithValue(() async => false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showSignOutOptionsDialog(context);
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sign-out-keep-server-details')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('sign-out-confirm')));
    await tester.pumpAndSettle();

    expect(result, isTrue);
  });

  for (final goesOn in [false, true]) {
    testWidgets('a reply still being written is asked about: '
        '${goesOn ? 'Sign Out Anyway' : 'Cancel'}', (tester) async {
      bool? result;
      var over = false;
      late AppLocalizations l10n;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            deviceChatsExistProvider.overrideWithValue(() async => false),
            fullSignOutReplyGuardProvider.overrideWithValue(() => true),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (context) {
                l10n = AppLocalizations.of(context)!;
                return Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      result = await showSignOutOptionsDialog(context);
                      over = true;
                    },
                    child: const Text('Open'),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.accountsReplyInProgressTitle), findsNothing);
      await tester.tap(find.byKey(const Key('sign-out-confirm')));
      await tester.pumpAndSettle();
      expect(over, isFalse);
      expect(find.text(l10n.accountsReplyInProgressTitle), findsOneWidget);
      expect(find.text(l10n.accountsSignOutStopsReply), findsOneWidget);
      await tester.tap(
        find.text(goesOn ? l10n.accountsSignOutAnyway : l10n.cancel),
      );
      await tester.pumpAndSettle();
      expect((over, result), (true, goesOn ? false : null));
    });
  }
}
