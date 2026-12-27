@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend, isChatStreamingProvider;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show replyStopLimitProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_owui_auth_server.dart';

/// An answer running in the app's own chat, as its account is left: its server
/// is told to stop.
void main() {
  const chatId = 'chat-kitchen';
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late TurnsService turns;

  /// How long leaving waits for the servers: long enough, but where one does not
  /// answer.
  late Duration limit;

  Future<String> signIn(String user) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$user@example.com', password: 'pw-$user'),
    );
    final account = (await accounts.list()).activeAccountId!;
    await until(
      runtime.container,
      openWebUiCertifiedDatabaseServerProvider,
      (server) => server == account,
    );
    return account;
  }

  setUp(() async {
    limit = const Duration(minutes: 1);
    final temporary = Directory.systemTemp.createTempSync('leave-account');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [replyStopLimitProvider.overrideWith((_) => limit)],
    );
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw-bo'),
            },
          )
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    final events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
  });

  /// An answer runs in the app's own chat, as on the phones.
  Future<void> answering(String model) async {
    final app = runtime.container;
    for (final kept in [
      app.listen(activeChatIdsProvider, (_, _) {}),
      app.listen(chatMessagesProvider, (_, _) {}),
    ]) {
      addTearDown(kept.close);
    }
    final models = await readSettled(app, modelsProvider.future);
    app
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((offered) => offered.id == model));
    unawaited(durableSend(app, 'Is the kettle on?', null));
    await until(app, isChatStreamingProvider, (streaming) => streaming);
  }

  void kitchen() => owui.chats
    ..seed(chatId, userId: 'user-ada')
    ..holdStream = Completer<void>();

  /// The server takes no stop any more.
  void silence() {
    limit = const Duration(microseconds: 1234);
    runtime.container.invalidate(replyStopLimitProvider);
    final hold = owui.chats.holdStop = Completer<void>();
    addTearDown(hold.complete);
  }

  final ways =
      <String, Future<void> Function(PrimaryAccountSwitcher, String, String)>{
        'switching': (switcher, ada, bo) =>
            switcher.switchOpenWebUi(bo, force: true),
        'signing out': (switcher, ada, bo) =>
            switcher.signOutOfOpenWebUi(ada, force: true),
      };
  for (final MapEntry(key: what, value: leave) in ways.entries) {
    for (final silent in [false, true]) {
      test(
        silent
            ? '$what does not wait for a server that does not answer'
            : '$what stops it on the server',
        () async {
          final app = runtime.container;
          final bo = await signIn('bo');
          final ada = await signIn('ada');
          kitchen();
          await app.read(syncEngineProvider.notifier).pullChatNow(chatId);
          app
              .read(activeConversationProvider.notifier)
              .set(
                await readSettled(app, loadConversationProvider(chatId).future),
              );
          await answering('kettle-model');
          await owui.chats.taskStarted.future;
          if (silent) silence();

          await leave(app.read(primaryAccountSwitcherProvider), ada, bo);
          check((await accounts.list()).activeAccountId).equals(bo);
          if (!silent) check(owui.chats.stopped).isNotEmpty();
        },
      );
    }
  }

  for (final (what, leave, silent) in [
    for (final silent in [false, true]) ...[
      (
        'switching',
        (String ada, String bo) => accounts.switchTo(
          AccountRef(accountId: bo, force: true, askedOver: ada),
        ),
        silent,
      ),
      (
        'signing out',
        (String ada, String bo) =>
            accounts.remove(AccountRef(accountId: ada, force: true)),
        silent,
      ),
    ],
  ]) {
    test(
      "in a window's chat, $what ${silent ? 'does not wait for a server '
                'that does not answer' : 'stops it on the server'}",
      () async {
        final bo = await signIn('bo');
        final ada = await signIn('ada');
        kitchen();
        await turns.send(
          const SendTurn(
            chatId: chatId,
            model: 'kettle-model',
            text: 'Is the kettle on?',
          ),
        );
        await owui.chats.taskStarted.future;
        if (silent) silence();
        final waits = <Duration>[];
        final switched = await runZoned(
          () => leave(ada, bo),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, after, run) {
              if (after == limit) waits.add(after);
              return parent.createTimer(zone, after, run);
            },
          ),
        );
        // The whole limit, once.
        check(waits).length.equals(1);
        check(switched.outcome).equals(AccountChangeOutcome.done);
        if (!silent) check(owui.chats.stopped).isNotEmpty();
      },
    );
  }

  test('of LibreChat, switching to another of its accounts stops it on the '
      'server', () async {
    final app = runtime.container;
    final libreChat = LibreChatService(
      app,
      events: EventBus(),
      accounts: accounts,
    );
    final servers = <FakeLibreChatChat>[];
    final ids = <String>[];
    for (final user in ['bo', 'ada']) {
      final server = await FakeLibreChatChat.start();
      addTearDown(server.close);
      server.fake.addUser(email: '$user@example.com', password: 'pw-$user');
      final signedIn = await libreChat.signIn(
        LibreChatSignIn(
          url: server.url,
          email: '$user@example.com',
          password: 'pw-$user',
        ),
      );
      check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
      servers.add(server);
      ids.add((await accounts.list()).activeLibreChatAccountId!);
    }
    await readSettled(app, libreChatModelCatalogProvider.future);
    await answering(FakeLibreChatChat.model);
    await servers.last.streamOpened;
    servers.last
      ..created('question', 'Is the kettle on?')
      ..text('answer', 'It is ');

    await app
        .read(primaryAccountSwitcherProvider)
        .useLibreChat(ids.first, force: true);
    check(servers.last.aborts).isNotEmpty();
  });
}

/// Once [ok] holds for what [provider] says.
Future<void> until<T>(
  ProviderContainer container,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = container.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}
