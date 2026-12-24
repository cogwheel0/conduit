@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// Where new Direct chats are kept is offered for an account they would be
/// saved to, on an Open WebUI that keeps no Direct connections itself
/// (0.13.4 and later).
void main() {
  test('the choice is offered as long as a Direct chat would be saved to the '
      'account, and turning it off keeps the next one here', () async {
    final folder = Directory.systemTemp.createTempSync('direct-history');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    final direct = DirectService(runtime.container);
    expect((await direct.list()).historyOffered, isFalse);

    final owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..version = '0.13.5'
          ..directConnections = false
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final opened = Completer<void>();
    final watch = runtime.container.listen<Object?>(appDatabaseProvider, (
      _,
      store,
    ) {
      if (store != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    addTearDown(watch.close);
    await opened.future;
    await runtime.container.read(backendConfigProvider.future);

    final list = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    expect(list.openWebUiAvailable, isFalse);
    expect(list.historyOffered, isTrue);
    expect(list.localHistory, isFalse);

    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    final model = DirectModelId.encode(
      list.connections.single.id,
      'scripted-model',
    );

    /// Asks in a new chat, and returns its id once the answer has ended.
    Future<String> ask(String text) async {
      final ended = Completer<void>();
      final untap = events.tap((event, _, _) {
        if (event == ConduitEvents.turnFinished && !ended.isCompleted) {
          ended.complete();
        }
      });
      final sent = await turns.send(SendTurn(model: model, text: text));
      await ended.future;
      untap();
      await turns.settled(sent.chatId);
      return sent.chatId;
    }

    expect(await ask('Which kiln?'), isNot(startsWith('direct-local:')));

    final off = await direct.setHistory(localOnly: true);
    expect(off.localHistory, isTrue);
    expect(off.historyOffered, isTrue);
    expect(await ask('Which glaze?'), startsWith('direct-local:'));

    // LibreChat in use signs Open WebUI out for the time being. Setting up
    // Direct from there does not sign it in again, so there is nothing to
    // ask: the chats stay here.
    await direct.setHistory(localOnly: false);
    final libreChat = LibreChatAccount.forUser(
      const LibreChatServer(baseUrl: 'https://chat.example.com'),
      const LibreChatUser(id: 'user-wren', name: 'Wren'),
    );
    await runtime.container
        .read(libreChatRegistryProvider.notifier)
        .save(libreChat);
    expect(
      await runtime.container
          .read(primaryAccountSwitcherProvider)
          .useLibreChat(libreChat.id),
      PrimarySwitchResult.done,
    );
    expect((await direct.list()).historyOffered, isFalse);
    expect(
      (await direct.setPreferred(preferred: true)).historyOffered,
      isFalse,
    );
    expect(await ask('Which clay?'), startsWith('direct-local:'));
  });
}
