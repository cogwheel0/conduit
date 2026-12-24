@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';

void main() {
  test('a LibreChat send refused before an answer tells the window no header '
      'value the server quotes', () async {
    const key = 'tide-table-9f3k2';
    final folder = Directory.systemTemp.createTempSync('librechat-refused');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    final server = await FakeLibreChatChat.start();
    addTearDown(server.close);
    server.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    final events = EventBus();
    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    // Saved as the phone does: a sign-in on the Mac takes no headers.
    final address = LibreChatServer(
      baseUrl: server.url,
      customHeaders: const {'X-Gate': key},
    );
    final auth = LibreChatAuthService(address);
    addTearDown(auth.close);
    final signedIn = await auth.signIn(
      email: 'avery@example.com',
      password: 'pw-avery',
    );
    final account = await runtime.container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: address,
          session: (signedIn as LibreChatSignedIn).session,
        );
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    await accounts.switchTo(AccountRef(accountId: account.id));
    await runtime.container.read(libreChatSessionProvider.future);
    await runtime.container.read(libreChatModelCatalogProvider.future);
    server.fake.on(
      'POST',
      '/api/agents/chat/([^/]+)',
      (request, match) => FakeLibreChatResponse.json({
        'message': 'No entry for $key.',
      }, statusCode: 403),
    );
    await expectLater(
      turns.send(
        const SendTurn(model: FakeLibreChatChat.model, text: 'Plan a walk'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['detail'],
          'detail',
          'No entry for [REDACTED].',
        ),
      ),
    );
  });
}
