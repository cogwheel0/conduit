@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show durableSend;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        isManualModelSelectionProvider,
        loadConversationProvider,
        modelsProvider,
        selectedModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';

/// An Open WebUI chat Harbour, a Hermes connection, answered in, read from the
/// store for each message. It stays in one session there, and with Orchard in
/// use since, a message offers to switch back.
void main() {
  for (final accept in [true, false, null]) {
    test(
      switch (accept) {
        null =>
          'the app\'s own page of such a chat, closed and opened again: '
              'one session',
        _ =>
          'a message in an Open WebUI chat Harbour answered in, with Orchard '
              'in use: ${accept ? 'back on Harbour, in its session' : 'kept, a '
                        'new session on Orchard'}',
      },
      () async {
        final temporary = Directory.systemTemp.createTempSync('hermes-mixed');
        addTearDown(() => temporary.deleteSync(recursive: true));
        final linger = TurnsService.lingerAfterTurn;
        TurnsService.lingerAfterTurn = Duration.zero;
        addTearDown(() => TurnsService.lingerAfterTurn = linger);
        final runtime = await startTestCore(
          temporary,
          overrides: hermesSessionWatchWithoutPush(),
        );
        addTearDown(runtime.dispose);
        final container = runtime.container;
        final owui = await FakeOwuiAuthServer.start(
          users: const {
            'ada@example.com': (
              id: 'user-ada',
              name: 'Ada',
              password: 'pw-ada',
            ),
          },
        );
        addTearDown(owui.close);
        owui.models = const <String>['harbor-model'];
        final harbour = await FakeHermesServer.start();
        addTearDown(harbour.close);
        final orchard = await FakeHermesServer.start();
        addTearDown(orchard.close);

        final events = EventBus();
        final broker = UiRequestsService(events);
        runtime.window.uiRequests.attach(broker);
        final hermes = HermesService(container, events: events);
        final turns = TurnsService(
          container,
          events,
          uiRequests: broker,
          hermes: hermes,
        );
        addTearDown(turns.dispose);
        final admin = HermesAdminService(container, hermes: hermes);
        addTearDown(admin.dispose);
        final accounts = AccountsService(
          container,
          events: events,
          turns: turns,
        );
        addTearDown(accounts.dispose);
        final auth = AuthService(container);
        addTearDown(auth.dispose);

        final asked = <String?>[];
        final finished = StreamController<TurnFinished>.broadcast();
        addTearDown(finished.close);
        events.attach('window', (envelope) {
          if (envelope.event == ConduitEvents.turnFinished) {
            finished.add(TurnFinished.fromJson(envelope.payload));
          }
          if (envelope.event != ConduitEvents.uiRequest) return;
          final request = UiRequest.fromJson(envelope.payload);
          asked.add(request.messageArgs['title']);
          scheduleMicrotask(
            () => broker.respond(
              UiResponse(
                requestId: request.requestId,
                choice: accept ?? false ? 'allow' : 'deny',
              ),
            ),
          );
        });

        await accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Lab', url: owui.url),
            force: true,
          ),
        );
        await auth.loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        );
        final id = (await accounts.list()).activeAccountId;
        final certified = Completer<void>();
        final watch = container.listen<String?>(
          openWebUiCertifiedDatabaseServerProvider,
          (_, next) {
            if (next == id && !certified.isCompleted) certified.complete();
          },
          fireImmediately: true,
        );
        await certified.future;
        watch.close();

        Future<String> save(String name, FakeHermesServer server) async =>
            (await admin.saveConnection(
              HermesConnectionEdit(
                name: name,
                baseUrl: server.baseUrl,
                apiKey: server.key,
              ),
            )).savedId!;
        final harbourId = await save('Harbour', harbour);
        final orchardId = await save('Orchard', orchard);
        await admin.activate(harbourId);
        await readSettled(container, modelsProvider.future);
        final agent = (await ModelsService(
          container,
        ).list()).models.firstWhere((m) => m.id.startsWith('hermes:agent:')).id;

        Future<String> say(String text, String model, {String? chatId}) async {
          final done = finished.stream.first;
          final sent = await turns.send(
            SendTurn(text: text, model: model, chatId: chatId),
          );
          await done;
          await pumpEventQueue();
          return sent.chatId;
        }

        final chat = await say('Which boat leaves first?', 'harbor-model');
        final same = await say('Which pier is this', agent, chatId: chat);
        check(same).equals(chat);
        await say('And its number', agent, chatId: chat);
        final sessions = harbour.runRequests.map((run) => run['session_id']);
        check(sessions).length.equals(2);
        check(because: 'one session', sessions.toSet()).length.equals(1);

        if (accept == null) {
          for (final words in ['And the next boat', 'And the last one']) {
            container.invalidate(loadConversationProvider(chat));
            container
                .read(activeConversationProvider.notifier)
                .set(
                  await readSettled(
                    container,
                    loadConversationProvider(chat).future,
                  ),
                );
            container.read(isManualModelSelectionProvider.notifier).set(true);
            container
                .read(selectedModelProvider.notifier)
                .set(
                  (await container.read(modelsProvider.future))
                      .firstWhere((model) => model.id == agent),
                );
            await durableSend(container, words, null);
            await pumpEventQueue();
            container.read(activeConversationProvider.notifier).set(null);
            await pumpEventQueue();
          }
          check(sessions).length.equals(4);
          check(sessions.toSet()).length.equals(1);
          check(asked).isEmpty();
          return;
        }

        await admin.activate(orchardId);
        await say('And the next pier', agent, chatId: chat);

        check(asked).deepEquals(['Switch to Harbour?']);
        check(sessions).length.equals(accept ? 3 : 2);
        check(sessions.toSet()).length.equals(1);
        check(orchard.runRequests).length.equals(accept ? 0 : 1);
      },
    );
  }
}
