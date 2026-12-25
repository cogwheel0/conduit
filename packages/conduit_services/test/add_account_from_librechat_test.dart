@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart'
    show LibreChatAuthService, LibreChatSignedIn;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// An Open WebUI account added while a LibreChat account has the chats, and a
/// LibreChat account picked while the new one's sign-in is being finished.
void main() {
  for (final (another, force) in [(true, false), (true, true), (false, false)]) {
    test('${another ? 'another' : 'the same'} LibreChat account picked'
        '${force ? ' with Switch Anyway' : ''} while '
        'an Open WebUI account added from there is being signed in to keeps '
        'the chats, and the new one stays signed out', () async {
      final temporary = Directory.systemTemp.createTempSync('adding-test');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final fake = FakeLibreChatServer()
        ..addUser(email: 'avery@example.com', password: 'pw-avery')
        ..addUser(email: 'blake@example.com', password: 'pw-blake');
      final runtime = await startTestCore(
        temporary,
        overrides: [libreChatHttpAdapterProvider.overrideWithValue(fake)],
      );
      addTearDown(runtime.dispose);
      final owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        },
      );
      addTearDown(owui.close);
      final server = LibreChatServer(baseUrl: fake.baseUrl);
      final saved = <String>[];
      for (final name in ['avery', 'blake']) {
        final signIn = LibreChatAuthService(server, adapter: fake);
        addTearDown(signIn.close);
        final signedIn = await signIn.signIn(
          email: '$name@example.com',
          password: 'pw-$name',
        ) as LibreChatSignedIn;
        saved.add(
          (await runtime.container.read(libreChatAccountsProvider).saveSignedIn(
            server: server,
            session: signedIn.session,
            activate: false,
          )).id,
        );
      }
      final accounts = AccountsService(runtime.container, events: EventBus());
      addTearDown(accounts.dispose);
      final auth = AuthService(runtime.container);
      await accounts.switchTo(AccountRef(accountId: saved.first));

      final added = await accounts.add(
        AddAccount(server: ServerDraft(name: 'Fake', url: owui.url)),
      );
      expect(added.accounts.addingAccount, isTrue);

      final answered = Completer<void>();
      final asked = Completer<void>();
      owui
        ..hold = answered.future
        ..onHeld = asked;
      final signingIn = auth
          .loginWithPassword(
            const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
          )
          .then<Object?>((snapshot) => snapshot, onError: (Object e) => e);
      await asked.future;

      final picked = another ? saved.last : saved.first;
      final switched = accounts.switchTo(
        AccountRef(
          accountId: picked,
          force: force,
          askedOver: force ? saved.first : null,
        ),
      );
      await pumpEventQueue(times: 200);
      answered.complete();
      owui.hold = null;
      expect((await switched).outcome, AccountChangeOutcome.done);
      final ended = await signingIn;
      await pumpEventQueue(times: 500);

      final list = await accounts.list();
      printOnFailure('$ended\n$list');
      expect(ended, isNot(
        isA<AuthSnapshot>().having((s) => s.isAuthenticated, 'signed in', isTrue),
      ));
      expect(list.primary, PrimaryAccount.libreChat);
      expect(list.activeLibreChatAccountId, picked);
      expect(list.addingAccount, isFalse);
      expect(
        list.accounts.map((a) => (a.isActive, a.hasSession, a.user)),
        [(false, false, null)],
      );
    });
  }
}
