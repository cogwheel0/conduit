@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatHttpAdapterProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show conversationsProvider, reviewerModeProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Adding an account from inside the demo, which has no server.
void main() {
  late CoreRuntime runtime;
  late ProviderContainer container;
  late AccountsService accounts;
  late AuthService auth;
  late ServersService servers;
  late FakeOwuiAuthServer owui;
  late FakeLibreChatServer libreChat;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('from-demo');
    addTearDown(() => temporary.deleteSync(recursive: true));
    libreChat = FakeLibreChatServer()
      ..addUser(email: 'avery@example.com', password: 'pw-avery');
    runtime = await startTestCore(
      temporary,
      overrides: [libreChatHttpAdapterProvider.overrideWithValue(libreChat)],
    );
    addTearDown(runtime.dispose);
    container = runtime.container;
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    accounts = AccountsService(container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(container);
    addTearDown(auth.dispose);
    servers = ServersService(container);
    addTearDown(servers.dispose);
    await auth.setReviewerMode(enabled: true);
  });

  bool inDemo() => container.read(reviewerModeProvider);

  Future<String> add() async => (await accounts.add(
    AddAccount(
      server: ServerDraft(name: 'Studio', url: owui.url),
    ),
  )).accounts.activeAccountId!;

  test(
    'its server is reached, and the demo is over once it signs in',
    () async {
      final id = await add();
      check((await servers.status()).reachability)
          .equals(ServerReachability.reachable);
      final signedIn = await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      check(signedIn.isAuthenticated).isTrue();
      check(signedIn.isReviewerMode).isFalse();

      // Signed out later, it does not lead back there.
      await pumpEventQueue();
      await accounts.remove(AccountRef(accountId: id, force: true));
      check(inDemo()).isFalse();
    },
  );

  test('given up before a sign-in, it leads back to the demo', () async {
    await accounts.remove(AccountRef(accountId: await add(), force: true));
    await pumpEventQueue();
    check(inDemo()).isTrue();
    check((await accounts.list()).accounts).isEmpty();
  });

  test('a LibreChat account that signs in ends the demo', () async {
    final signedIn =
        await LibreChatService(
          container,
          events: EventBus(),
          accounts: accounts,
        ).signIn(
          LibreChatSignIn(
            url: libreChat.baseUrl,
            email: 'avery@example.com',
            password: 'pw-avery',
          ),
        );
    check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
    check(inDemo()).isFalse();
  });

  /// Whether the app goes to the chats now, not to its first page.
  Future<void> chatsWith(PreferredBackend backend) async {
    check(inDemo()).isFalse();
    check(container.read(preferredBackendProvider)).equals(backend);
    check(await runtime.needsOnboarding()).isFalse();
  }

  for (final usable in [true, false]) {
    test(
      'a model provider that is saved ${usable ? 'ends it' : 'switched off '
                'leaves it on, until it is switched on'}',
      () async {
        final direct = DirectService(container);
        final saved = await direct.save(
          DirectConnectionEdit(
            name: 'Kiln',
            kind: DirectKind.openai,
            baseUrl: 'http://127.0.0.1:9',
            enabled: usable,
            manualModelIds: const ['kiln-model'],
          ),
        );
        check(saved.connections).length.equals(1);
        if (usable) return chatsWith(PreferredBackend.direct);
        final id = saved.connections.single.id;
        await direct.setEnabled(id, false);
        check(inDemo()).isTrue();
        await direct.setEnabled(id, true);
        await chatsWith(PreferredBackend.direct);
      },
    );
  }

  test('a Hermes server that is saved ends it, one that is refused or awaits '
      'its sign-in does not', () async {
    final admin = HermesAdminService(container);
    addTearDown(admin.dispose);
    await check(
      admin.saveConnection(
        const HermesConnectionEdit(name: 'Harbour', baseUrl: 'no address'),
      ),
    ).throws<RpcError>();
    check(inDemo()).isTrue();

    final waits = await admin.saveConnection(
      const HermesConnectionEdit(
        name: 'Harbour',
        baseUrl: 'http://127.0.0.1:9',
        mode: 'desktop',
        desktopAuthKind: 'nativePkce',
      ),
    );
    check(inDemo()).isTrue();
    await admin.saveConnection(
      HermesConnectionEdit(
        id: waits.connections.single.id,
        name: 'Harbour',
        baseUrl: 'http://127.0.0.1:9',
        mode: 'api',
        apiKey: 'hk-invented',
      ),
    );
    await chatsWith(PreferredBackend.hermes);
  });

  for (final how in ['taken into use', 'switched on']) {
    test('a Hermes server that is $how ends it, if it can answer', () async {
      final admin = HermesAdminService(container);
      addTearDown(admin.dispose);
      final waits = (await admin.saveConnection(
        const HermesConnectionEdit(
          name: 'Harbour',
          baseUrl: 'http://127.0.0.1:9',
          mode: 'desktop',
          desktopAuthKind: 'nativePkce',
        ),
      )).activeId!;
      final answers = (await admin.saveConnection(
        const HermesConnectionEdit(
          name: 'Quay',
          baseUrl: 'http://127.0.0.1:10',
          mode: 'api',
          apiKey: 'hk-invented',
        ),
      )).savedId!;
      final switched = how == 'switched on';
      if (switched) {
        await admin.setEnabled(false);
        await admin.activate(answers);
      } else {
        await admin.activate(waits);
      }
      check(inDemo()).isTrue();
      switched ? await admin.setEnabled(true) : await admin.activate(answers);
      await chatsWith(PreferredBackend.hermes);
    });
  }

  test('signed out of, it is the first page again, with none of its chats, and '
      'the windows are told', () async {
    final events = EventBus();
    final auth = AuthService(container, events: events);
    addTearDown(auth.dispose);
    final told = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.authChanged && !told.isCompleted) {
          told.complete();
        }
      }),
    );
    check(await runtime.needsOnboarding()).isFalse();
    check(await container.read(conversationsProvider.future)).isNotEmpty();
    final after = await auth.setReviewerMode(enabled: false);
    check(after.isReviewerMode).isFalse();
    check(await runtime.needsOnboarding()).isTrue();
    check(await container.read(conversationsProvider.future)).isEmpty();
    await told.future;
  });
}
