@TestOn('vm')
library;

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

  Future<void> signsInToLibreChat() async {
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
  }

  test('a LibreChat account that signs in ends the demo', () async {
    await signsInToLibreChat();
    check(inDemo()).isFalse();
  });

  final others = <String, Future<void> Function()>{
    'LibreChat': signsInToLibreChat,
    'a model provider': () => DirectService(container).save(
      const DirectConnectionEdit(
        name: 'Kiln',
        kind: DirectKind.openai,
        baseUrl: 'http://127.0.0.1:9',
        manualModelIds: ['kiln-model'],
      ),
    ),
    'Hermes': () async {
      final admin = HermesAdminService(container);
      addTearDown(admin.dispose);
      await admin.saveConnection(
        const HermesConnectionEdit(
          name: 'Harbour',
          baseUrl: 'http://127.0.0.1:9',
          mode: 'api',
          apiKey: 'hk-invented',
        ),
      );
    },
  };
  for (final MapEntry(key: name, value: comes) in others.entries) {
    test('given up after $name came, it does not', () async {
      final id = await add();
      await comes();
      await accounts.remove(AccountRef(accountId: id, force: true));
      await pumpEventQueue();
      check(inDemo()).isFalse();
    });
  }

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

  test(
    'a Hermes server with a dashboard leaves it on when its sign-in is given '
    'up, and ends it once that is done',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        final cookies = request.headers.value(HttpHeaders.cookieHeader) ?? '';
        final me = request.uri.path == '/api/auth/me';
        final signedIn = me && cookies.contains('hermes_session_at=good');
        request.response
          ..statusCode = signedIn ? HttpStatus.ok : HttpStatus.unauthorized
          ..headers.contentType = ContentType.json
          ..write(
            signedIn ? '{"user_id": "ada", "provider": "invented"}' : '{}',
          )
          ..close();
      });
      final admin = HermesAdminService(
        container,
        dashboardCookies: runtime.dashboardCookies,
      );
      addTearDown(admin.dispose);
      final saved = await admin.saveConnection(
        HermesConnectionEdit(
          name: 'Harbour',
          baseUrl: 'http://127.0.0.1:${server.port}',
          mode: 'desktop',
          desktopAuthKind: 'dashboardCookie',
        ),
      );
      final id = saved.savedId!;
      check(inDemo()).isTrue();
      final now = (await admin.activate(id)).connection;
      check(inDemo()).isTrue();

      Future<bool> completes({
        required String attempt,
        String? session,
      }) async => (await admin.dashboardComplete(
        HermesDashboardCookies(
          id: id,
          connection: now,
          attempt: attempt,
          cookies: [
            if (session != null)
              HermesCookieDto(
                name: 'hermes_session_at',
                value: session,
                domain: '127.0.0.1',
              ),
          ],
        ),
      )).signedIn;
      check(await completes(attempt: 'first')).isFalse();
      await admin.dashboardCancel(
        const HermesDashboardCancel(attempt: 'first'),
      );
      check(await completes(attempt: 'first', session: 'good')).isFalse();
      check(inDemo()).isTrue();

      check(await completes(attempt: 'second', session: 'good')).isTrue();
      await chatsWith(PreferredBackend.hermes);
    },
  );

  test(
    'its welcome chat is no unread one, which nothing could mark read',
    () async {
      final chats = ChatsService(container, events: EventBus());
      addTearDown(chats.dispose);
      final listed = (await chats.list()).chats;
      check(listed).isNotEmpty();
      check(listed.where((chat) => chat.unread)).isEmpty();
    },
  );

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

  test(
    'signed out of, it is the first page again, with none of its chats',
    () async {
      check(await runtime.needsOnboarding()).isFalse();
      check(await container.read(conversationsProvider.future)).isNotEmpty();
      final after = await auth.setReviewerMode(enabled: false);
      check(after.isReviewerMode).isFalse();
      check(await runtime.needsOnboarding()).isTrue();
      check(await container.read(conversationsProvider.future)).isEmpty();
    },
  );
}
