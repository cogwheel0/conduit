import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/foundation.dart';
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
}
