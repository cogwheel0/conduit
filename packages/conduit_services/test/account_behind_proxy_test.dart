@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A sign-in proxy that guards every address of a server, `/health` and
/// `/api/config` too: the account is added through it, and one added before
/// the proxy was there is told of it.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('behind-proxy');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [proxySignInShownInPlaceProvider.overrideWithValue(true)],
    );
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'robin@example.com': (id: 'user-robin', name: 'Robin', password: 'pw'),
      },
      proxyCookie: 'proxy_session=let-in',
    );
    addTearDown(owui.close);
    final events = EventBus();
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container, events: events);
    addTearDown(auth.dispose);
  });

  Future<String> add() async {
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Harbour', url: owui.url),
      ),
    );
    return added.accounts.activeAccountId!;
  }

  ExternalAuthCompletion signedInThere(String account) =>
      ExternalAuthCompletion(
        origin: owui.url,
        cookies: const {'proxy_session': 'let-in'},
        account: account,
      );

  Future<AuthSnapshot> signIn() => auth.loginWithPassword(
    const PasswordLogin(username: 'robin@example.com', password: 'pw'),
  );

  Future<List<Map<String, String>>> savedHeaders() async => [
    for (final server
        in await runtime.container
            .read(optimizedStorageServiceProvider)
            .getServerConfigsStrict())
      server.customHeaders,
  ];

  test('an account is added through it: the check says that a proxy answers, '
      'and its cookie lets the sign-in through', () async {
    final servers = ServersService(runtime.container);
    final account = await add();
    final status = await servers.status();
    expect(status.behindProxy, isTrue);
    expect(status.reachability, ServerReachability.notOpenWebUi);

    // Not let in by the proxy after all: nothing is kept.
    await expectLater(
      auth.completeExternal(
        ExternalAuthCompletion(
          origin: owui.url,
          cookies: const {'proxy_session': 'refused'},
          account: account,
        ),
      ),
      throwsA(isA<RpcError>()),
    );
    expect(await savedHeaders(), [isEmpty]);

    final through = await auth.completeExternal(signedInThere(account));
    expect(through.isAuthenticated, isFalse);
    expect((await servers.status()).behindProxy, isFalse);
    expect((await signIn()).isAuthenticated, isTrue);
    expect(await savedHeaders(), [
      {'Cookie': 'proxy_session=let-in'},
    ]);
  });

  for (final atOnce in [false, true]) {
    test(
      'one added before the proxy was there is told of it, and goes on after '
      'the sign-in there${atOnce ? ', though it refuses at once' : ''}',
      () async {
        owui
          ..proxyOpen = true
          ..proxyRefusesAtOnce = atOnce;
        final account = await add();
        expect((await signIn()).isAuthenticated, isTrue);
        expect(await savedHeaders(), [isEmpty]);

        final asks = Completer<void>();
        runtime.container.listen(proxySignInNeededProvider, (_, now) {
          if (now == account && !asks.isCompleted) asks.complete();
        });
        owui.proxyOpen = false;
        await ServersService(runtime.container).status();
        await asks.future;
        final asked = await auth.status();
        expect(asked.proxyAsks, isTrue);
        expect(asked.isAuthenticated, isTrue);
        expect(asked.canRenewProxy, isFalse);

        final renewed = await auth.renewProxy(signedInThere(account));
        expect(renewed.proxyAsks, isFalse);
        expect(renewed.isAuthenticated, isTrue);
        expect(renewed.canRenewProxy, isTrue);
      },
    );
  }
}
