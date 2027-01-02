import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/sign_out_options_dialog.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show fullSignOutReplyGuardProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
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

  // In Settings the first question is asked by the page or the native sheet, and the one
  // about the reply after it.
  for (final inSettings in [false, true]) {
    for (final at in inSettings ? [2] : [1, 2]) {
      testWidgets('a yes to question $at ${inSettings ? 'in Settings' : 'elsewhere'} '
          'signs nobody out once another account is in charge', (tester) async {
        final over = <bool>[];
        late AppLocalizations l10n;
        final container = ProviderContainer(
          overrides: [
            deviceChatsExistProvider.overrideWithValue(() async => false),
            fullSignOutReplyGuardProvider.overrideWithValue(() => at == 2),
            chatRefusalOwnerProvider.overrideWith(
              (ref) => ref.watch(_inCharge),
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Builder(
                builder: (context) {
                  l10n = AppLocalizations.of(context)!;
                  return Scaffold(
                    body: TextButton(
                      onPressed: () async => over.add(
                        inSettings
                            ? await maySignOutOfEverything(context)
                            : await showSignOutOptionsDialog(context) != null,
                      ),
                      child: const Text('Open'),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        for (final changes in [true, false]) {
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          final first = find.byKey(const Key('sign-out-confirm'));
          if (at == 2 && !inSettings) {
            await tester.tap(first);
            await tester.pumpAndSettle();
          }
          if (changes) container.read(_inCharge.notifier).becomes('Blake');
          await tester.tap(
            at == 1 ? first : find.text(l10n.accountsSignOutAnyway),
          );
          await tester.pumpAndSettle();
          expect(over.removeLast(), !changes, reason: 'changes: $changes');
        }
      });
    }
  }
}

/// Who is in charge.
final class _InCharge extends Notifier<String> {
  @override
  String build() => 'Ada';

  void becomes(String who) => state = who;
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);
