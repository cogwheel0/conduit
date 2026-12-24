@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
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
    final saved = await turns.send(SendTurn(model: model, text: 'Which kiln?'));
    expect(saved.chatId, isNot(startsWith('direct-local:')));
    await turns.settled(saved.chatId);

    final off = await direct.setHistory(localOnly: true);
    expect(off.localHistory, isTrue);
    expect(off.historyOffered, isTrue);
    final kept = await turns.send(SendTurn(model: model, text: 'Which glaze?'));
    expect(kept.chatId, startsWith('direct-local:'));
    await turns.settled(kept.chatId);
  });
}
