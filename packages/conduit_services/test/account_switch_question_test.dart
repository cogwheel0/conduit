@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        durableSend,
        isChatStreamingProvider,
        localChatGenerationActiveProvider,
        streamingContentProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show DirectModelId;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show OpenWebUiAccountChangeResult, fullSignOutReplyGuardProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

enum _Kind {
  openWebUi,
  libreChat,
  directWithAccount,
  directOnDevice,
  hermes,
  hermesWithAccount,
}

/// What a switch of account does to an answer that runs in the app's own chats, as
/// on the phones, and whether it is asked about first: just where it ends one.
void main() {
  const chatId = 'chat-kitchen';
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;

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
    final temporary = Directory.systemTemp.createTempSync('leave-account');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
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
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
  });

  /// Opens a chat that Ada's account has had.
  Future<void> openKitchen() async {
    final app = runtime.container;
    owui.chats.seed(chatId, userId: 'user-ada');
    await app.read(syncEngineProvider.notifier).pullChatNow(chatId);
    app
        .read(activeConversationProvider.notifier)
        .set(await readSettled(app, loadConversationProvider(chatId).future));
  }

  for (final (kind, :open, :asks, :runsOn) in const [
    (_Kind.openWebUi, open: true, asks: true, runsOn: false),
    (_Kind.openWebUi, open: false, asks: false, runsOn: true),
    (_Kind.libreChat, open: true, asks: true, runsOn: false),
    (_Kind.libreChat, open: false, asks: true, runsOn: false),
    (_Kind.directWithAccount, open: true, asks: true, runsOn: false),
    (_Kind.directWithAccount, open: false, asks: true, runsOn: false),
    (_Kind.directOnDevice, open: true, asks: false, runsOn: true),
    (_Kind.directOnDevice, open: false, asks: false, runsOn: true),
    (_Kind.hermesWithAccount, open: true, asks: true, runsOn: false),
    (_Kind.hermesWithAccount, open: false, asks: true, runsOn: false),
    (_Kind.hermes, open: true, asks: false, runsOn: true),
    (_Kind.hermes, open: false, asks: false, runsOn: true),
  ]) {
    test('${kind.name}, in ${open ? 'the open chat' : 'another chat'}: '
        '${asks ? 'asks' : 'does not ask'}, and '
        '${runsOn ? 'leaves it running' : 'ends it'}', () async {
      final app = runtime.container;
      for (final kept in <ProviderListenable<Object?>>[
        activeChatIdsProvider,
        chatMessagesProvider,
        modelsProvider,
        localChatGenerationActiveProvider,
        streamingContentProvider,
      ]) {
        addTearDown(app.listen(kept, (_, _) {}).close);
      }
      final bo = await signIn('bo');
      await signIn('ada');
      final switcher = app.read(primaryAccountSwitcherProvider);

      final provider = await ScriptedOpenAi.start();
      addTearDown(provider.close);
      final gateway = await FakeHermesServer.start();
      addTearDown(gateway.close);
      final task = Completer<void>();
      addTearDown(() => task.isCompleted ? null : task.complete());
      late FakeLibreChatChat libre;
      late String other;
      late bool Function(String id) chosen;
      switch (kind) {
        case _Kind.openWebUi:
          chosen = (id) => id == 'kettle-model';
          owui.chats.holdStream = task;
          await openKitchen();
        case _Kind.directWithAccount || _Kind.directOnDevice:
          final direct = DirectService(app);
          final saved = await direct.save(
            DirectConnectionEdit(
              name: 'Scripted',
              kind: DirectKind.openai,
              baseUrl: provider.baseUrl,
              manualModelIds: const ['scripted-model'],
            ),
          );
          await direct.setHistory(localOnly: kind == _Kind.directOnDevice);
          final model = DirectModelId.encode(
            saved.connections.single.id,
            'scripted-model',
          );
          chosen = (id) => id == model;
        case _Kind.hermes || _Kind.hermesWithAccount:
          final hermes = HermesService(app, events: EventBus());
          addTearDown(hermes.dispose);
          await hermes.saveSettings(
            HermesSettingsEdit(baseUrl: gateway.baseUrl, apiKey: gateway.key),
          );
          chosen = (id) => id.startsWith('hermes:agent:');
          if (kind == _Kind.hermesWithAccount) await openKitchen();
        case _Kind.libreChat:
          final service = LibreChatService(
            app,
            events: EventBus(),
            accounts: accounts,
          );
          for (final user in ['bo', 'ada']) {
            libre = await FakeLibreChatChat.start();
            addTearDown(libre.close);
            final (email, password) = ('$user@example.com', 'pw-$user');
            libre.fake.addUser(email: email, password: password);
            await service.signIn(
              LibreChatSignIn(url: libre.url, email: email, password: password),
            );
            if (user == 'bo') {
              other = (await accounts.list()).activeLibreChatAccountId!;
            }
          }
          await readSettled(app, libreChatModelCatalogProvider.future);
          chosen = (id) => id == FakeLibreChatChat.model;
      }
      await until(
        app,
        modelsProvider,
        (models) => models.value?.any((it) => chosen(it.id)) ?? false,
      );
      app
          .read(selectedModelProvider.notifier)
          .set(
            app
                .read(modelsProvider)
                .requireValue
                .firstWhere((it) => chosen(it.id)),
          );
      final server = kind == _Kind.openWebUi || kind == _Kind.libreChat;
      final sent = durableSend(
        app,
        server ? 'Is the kettle on?' : 'hold:tide The tide is high',
        null,
      );
      // Until the answer is being written.
      if (kind == _Kind.libreChat) {
        await libre.streamOpened;
        libre
          ..created('question', 'Is the kettle on?')
          ..text('answer', 'It is ');
      }
      await until(app, isChatStreamingProvider, (streaming) => streaming);
      if (kind == _Kind.openWebUi) {
        await owui.chats.taskStarted.future;
      } else {
        await until(
          app,
          streamingContentProvider,
          (words) => words?.isNotEmpty ?? false,
        );
      }
      if (!open) {
        app.read(chatMessagesProvider.notifier).clearMessages();
        app.read(activeConversationProvider.notifier).clear();
        await pumpEventQueue();
      }

      // Signing out of everything ends each that this device has a part in.
      if (open || kind != _Kind.openWebUi) {
        check(app.read(fullSignOutReplyGuardProvider)()).isTrue();
      }

      Future<bool> leaves({bool force = false}) async => switch (kind) {
        _Kind.libreChat =>
          await switcher.useLibreChat(other, force: force) !=
              PrimarySwitchResult.blockedByActiveReply,
        _ =>
          await switcher.switchOpenWebUi(bo, force: force) !=
              OpenWebUiAccountChangeResult.blockedByActiveReply,
      };
      check(await leaves()).equals(!asks);
      if (asks) check(await leaves(force: true)).isTrue();

      switch (kind) {
        case _Kind.openWebUi:
          check(owui.chats.stopped.isEmpty).equals(runsOn);
        case _Kind.libreChat:
          check(libre.aborts).isNotEmpty();
        case _:
          // One that is ended ends without another word from its server.
          if (!runsOn) await sent;
          check(app.read(localChatGenerationActiveProvider)).equals(runsOn);
          if (!runsOn) return;
          // Nor does signing out of every account on the Mac, one after another: the
          // chats of the device stay.
          final out = await ProfileService(
            app,
            accounts: accounts,
          ).signOutAll(const SignOutAll());
          check(out.outcome).equals(AccountChangeOutcome.done);
          check(out.accounts.accounts).isEmpty();
          check(app.read(localChatGenerationActiveProvider)).isTrue();
          check(app.read(isChatStreamingProvider)).equals(open);
          provider.release('tide');
          gateway.release('tide');
          await sent;
          if (open) {
            check(app.read(chatMessagesProvider).last.content.trim())
                .endsWith('high');
          }
      }
    });
  }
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
