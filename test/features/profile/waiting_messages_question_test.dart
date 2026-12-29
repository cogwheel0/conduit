import 'package:checks/checks.dart';
import 'package:conduit/features/profile/widgets/account_actions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/sign_out_options_dialog.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the user is asked as an account is left for another one, and what
/// becomes of the messages that wait there.
void main() {
  late List<String> done;
  late bool? left;

  Future<AppLocalizations> leave(
    WidgetTester tester, {
    bool replying = false,
    bool kept = false,
    bool lost = false,
    bool keepFails = false,
  }) async {
    done = [];
    left = null;
    late AppLocalizations l10n;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountChangeReplyGuardProvider.overrideWithValue(() => replying),
          waitingMessagesProvider.overrideWithValue(
            () => (kept: kept, lost: lost),
          ),
          accountChangeStopRepliesProvider.overrideWithValue(
            () => done.add('stopped'),
          ),
          keepWaitingMessagesProvider.overrideWithValue(() async {
            if (keepFails) throw StateError('the disk is full');
            done.add('kept');
          }),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                l10n = AppLocalizations.of(context)!;
                return TextButton(
                  onPressed: () async =>
                      left = await confirmLeavingActiveAccount(context, ref),
                  child: const Text('add'),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('add'));
    await tester.pumpAndSettle();
    return l10n;
  }

  testWidgets('messages that are kept are no reason to ask', (tester) async {
    await leave(tester, kept: true);
    check(left).equals(true);
    check(done).deepEquals(['kept']);
  });

  testWidgets('with a reply being written, it says what becomes of them', (
    tester,
  ) async {
    final l10n = await leave(tester, replying: true, kept: true);
    check(find.text(l10n.accountsReplyInProgressTitle)).findsOne();
    check(find.textContaining(l10n.accountsSwitchKeepsQueued)).findsOne();
    check(find.textContaining(l10n.accountsSwitchLosesQueued)).findsNothing();
    await tester.tap(find.text(l10n.accountsSwitchAnyway));
    await tester.pumpAndSettle();
    check(left).equals(true);
    check(done).deepEquals(['kept', 'stopped']);
  });

  testWidgets('those of a temporary chat are asked about by themselves', (
    tester,
  ) async {
    final l10n = await leave(tester, lost: true);
    check(find.text(l10n.accountsQueuedLostTitle)).findsOne();
    check(find.textContaining(l10n.accountsSwitchStopsReply)).findsNothing();
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    check(left).equals(false);
    check(done).isEmpty();
  });

  testWidgets('the account is not left if they cannot be stored', (
    tester,
  ) async {
    await leave(tester, kept: true, keepFails: true);
    check(left).equals(false);
    await tester.pump(const Duration(seconds: 10));
  });

  for (final (chats, notes, waits) in [
    (false, false, false),
    (true, false, true),
    (true, true, false),
    (false, true, false),
  ]) {
    testWidgets('signing out of everything says first what is only here, then '
        'what waits (chats: $chats, notes: $notes, waits: $waits)', (
      tester,
    ) async {
      late AppLocalizations l10n;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            waitingMessagesProvider.overrideWithValue(
              () => (kept: waits, lost: false),
            ),
            deviceChatsExistProvider.overrideWithValue(() async => chats),
            databaseManagerProvider.overrideWithValue(_Unsent(notes: notes)),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (context) {
                l10n = AppLocalizations.of(context)!;
                return TextButton(
                  onPressed: () => showSignOutOptionsDialog(context),
                  child: const Text('sign out'),
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('sign out'));
      await tester.pumpAndSettle();
      check(
        find.text(
          [
            if (chats && notes)
              l10n.signOutDeletesChatsAndNotesHere
            else if (chats)
              l10n.signOutDeletesChatsHere
            else if (notes)
              l10n.signOutDeletesNotesHere,
            l10n.signOutOptionsDescription,
            if (waits) l10n.accountsSignOutLosesQueued,
          ].join('\n\n'),
        ),
      ).findsOne();
    });
  }
}

final class _Unsent extends DatabaseManager {
  _Unsent({required this.notes});

  final bool notes;

  @override
  Future<KeptOnlyHere> neverSent({String? serverId}) async =>
      (chats: false, notes: notes);
}

extension on Subject<Finder> {
  void findsOne() => has((f) => f.evaluate().length, 'matches').equals(1);
  void findsNothing() => has((f) => f.evaluate().length, 'matches').equals(0);
}
