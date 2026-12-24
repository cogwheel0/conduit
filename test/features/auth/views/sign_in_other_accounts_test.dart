import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

/// With the account in use signed out, another saved one may still be signed
/// in: its Sign In page leads to Accounts.
void main() {
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('sign-in leads to the other saved accounts on '
        '${platform.name}', (tester) async {
      const other = ServerConfig(
        id: 'other',
        name: 'Other',
        url: 'https://other.example',
      );
      final libreChat = LibreChatAccount.forUser(
        const LibreChatServer(baseUrl: 'https://libre.example'),
        const LibreChatUser(id: 'u1', name: 'Dev'),
      );
      final row = find.text('Manage Accounts');
      for (final (accounts, libreChatAccounts, addingFrom, offered) in [
        ([server, other], <LibreChatAccount>[], null, true),
        ([server], [libreChat], null, true),
        // Nothing else to switch to.
        ([server], <LibreChatAccount>[], null, false),
        // Back leads to where the addition began.
        ([server, other], <LibreChatAccount>[], other.id, false),
      ]) {
        final harness = AdaptiveAuthHarness(
          server: server,
          platform: platform,
          savedAccounts: accounts,
          libreChatAccounts: libreChatAccounts,
          addingAccountFrom: addingFrom,
        );
        addTearDown(harness.dispose);
        await tester.pumpWidget(
          harness.build(initialLocation: Routes.authentication),
        );
        await tester.pumpAndSettle();
        expect(row, offered ? findsOneWidget : findsNothing);
        if (offered) {
          await tester.ensureVisible(row);
          await tester.tap(row);
          await tester.pumpAndSettle();
          expect(find.text('Saved accounts'), findsOneWidget);
        }
        await harness.unmount(tester);
      }
    });
  }

  // Accounts opens Sign In for the account tapped, which is the page already
  // under it.
  for (final given in [true, false]) {
    testWidgets('taking another signed-out account into use, the form starts '
        'afresh${given ? ', after one opened for a server' : ''}', (
      tester,
    ) async {
      const other = ServerConfig(
        id: 'other',
        name: 'Other',
        url: 'https://other.example',
      );
      // Known before the page opens, as in the app: the change to the other
      // account is the first the page sees.
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.activeServerId: given ? other.id : server.id,
        }),
      );
      addTearDown(PreferencesStore.debugReset);
      final harness = AdaptiveAuthHarness(
        server: server,
        platform: TargetPlatform.android,
        // Asked of each server.
        backendConfig: null,
        serverSays: const BackendConfig(),
        savedAccounts: [server, other],
        activeServer: given ? other : null,
      )..routeExtraLost.value = !given;
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.authentication),
      );
      await tester.pumpAndSettle();
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), 'ada@example.test');
      await tester.enterText(fields.at(1), 'invented-password');
      await tester.pumpAndSettle();

      // A server added is saved, and in use, with its first sign-in.
      if (given) {
        harness.switchTo(tester, server);
        await tester.pumpAndSettle();
        expect(find.text('ada@example.test'), findsOneWidget);
      }

      harness.switchTo(tester, other);
      await tester.pumpAndSettle();
      expect(find.textContaining('other.example'), findsWidgets);
      expect(find.textContaining('open-webui.example'), findsNothing);
      expect(fields, findsNWidgets(2));
      expect(
        tester
            .widgetList<EditableText>(fields)
            .map((field) => field.controller.text),
        everyElement(isEmpty),
      );
      await harness.unmount(tester);
    });
  }
}
