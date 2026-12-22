@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, restoreDefaultModel;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// A Hermes gateway and an Open WebUI account side by side, as the servers
/// see what is sent.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late FakeHermesServer gateway;
  late TurnsService turns;
  late ScriptedOpenAi provider;
  late String directModel;
  late Completer<void> turnEnded;

  /// The models once one [matches].
  Future<Model> listed(bool Function(String id) matches) {
    final found = Completer<Model>();
    final watch = runtime.container.listen(modelsProvider, (_, next) {
      final model = next.value?.where((m) => matches(m.id)).firstOrNull;
      if (model != null && !found.isCompleted) found.complete(model);
    }, fireImmediately: true);
    return found.future.whenComplete(watch.close);
  }

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('never-change');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    gateway = await FakeHermesServer.start();
    addTearDown(gateway.close);
    turnEnded = Completer<void>();
    final events = EventBus()
      ..attach('window', (envelope) {
        if (envelope.event == ConduitEvents.turnFinished &&
            !turnEnded.isCompleted) {
          turnEnded.complete();
        }
      });
    final hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(
      runtime.container,
      events,
      hermes: hermes,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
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
    final serverModel = await listed((id) => id == 'harbor-model');
    await hermes.saveSettings(
      HermesSettingsEdit(baseUrl: gateway.baseUrl, apiKey: gateway.key),
    );
    await listed((id) => id.startsWith(kHermesModelIdPrefix));
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final saved = await DirectService(runtime.container).save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    directModel = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
    await listed((id) => id == directModel);
    runtime.container.read(selectedModelProvider.notifier).set(serverModel);
  });

  for (final toDirect in [false, true]) {
    test(
      'a message in a Hermes chat whose gateway dropped its model reaches no '
      'server, with the default on ${toDirect ? 'a Direct connection' : 'the account'}',
      () async {
        final app = runtime.container;
        if (toDirect) {
          await app
              .read(appSettingsProvider.notifier)
              .setDefaultModel(directModel);
          await restoreDefaultModel(app);
        }
        app
            .read(activeConversationProvider.notifier)
            .set(
              markNativeHermesConversation(
                Conversation(
                  id: 'local:hermes_tides',
                  title: 'Tides',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  model: hermesDesktopModel(
                    modelId: 'dropped',
                    name: 'Dropped',
                    provider: 'sample',
                  ).id,
                  metadata: const {
                    'backend': 'hermes',
                    'hermesSessionId': 'tides',
                  },
                ),
              ),
            );
        app.listen(chatMessagesProvider, (_, _) {});

        Object? refusal;
        try {
          await turns.send(
            const SendTurn(
              chatId: 'local:hermes_tides',
              text: 'When is high tide?',
              openChat: true,
            ),
          );
          // Taken: where it went is known once the turn has ended.
          await turnEnded.future;
        } catch (error) {
          refusal = error;
        }
        check(owui.chats.completions).isEmpty();
        check(gateway.runRequests).isEmpty();
        check(provider.requests).isEmpty();
        check(refusal)
            .isA<RpcError>()
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.notFound);

        // A message for a chat of its own, as Ask Conduit's, takes the default.
        turnEnded = Completer<void>();
        await turns.send(const SendTurn(text: 'hello'));
        await turnEnded.future;
        check(owui.chats.completions.length).equals(toDirect ? 0 : 1);
        check(provider.requests.length).equals(toDirect ? 1 : 0);
      },
    );
  }
}
