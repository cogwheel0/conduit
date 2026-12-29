@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';

/// A window asks for a chat's draft before it shows the chat: whether Hermes has an
/// edit that was sent there is known by then.
void main() {
  test('an edit that Hermes never got is in the chat\'s draft after a quit',
      () async {
    final folder = Directory.systemTemp.createTempSync('hermes-edit');
    addTearDown(() => folder.deleteSync(recursive: true));
    final preferences = InMemoryKeyValueStore();
    final secrets = InMemorySecureKeyValueStore();
    final server = await FakeHermesServer.start();
    addTearDown(server.close);

    Future<
      ({
        Future<String> agent,
        HermesService hermes,
        TurnsService turns,
        DraftsService drafts,
        EventBus events,
        Future<void> Function() end,
      })
    >
    start() async {
      final runtime = await startTestCore(
        folder,
        preferences: preferences,
        secureStore: secrets,
      );
      final events = EventBus();
      final hermes = HermesService(runtime.container, events: events);
      final turns = TurnsService(
        runtime.container,
        events,
        uiRequests: UiRequestsService(events),
        hermes: hermes,
      );
      final items = DraftItemsService(runtime.container);
      final drafts = DraftsService(
        runtime.container,
        temporary: turns.temporary,
        windowsPickModels: true,
        items: items,
      )..readsChat = turns.readChat;
      final agent = Completer<String>();
      runtime.container.listen<AsyncValue<List<Model>>>(modelsProvider, (_, next) {
        final model = next.value
            ?.where((m) => m.id.startsWith('hermes:agent:'))
            .firstOrNull;
        if (model != null && !agent.isCompleted) agent.complete(model.id);
      });
      return (
        agent: agent.future,
        hermes: hermes,
        turns: turns,
        drafts: drafts,
        events: events,
        end: () async {
          await turns.dispose();
          items.dispose();
          await runtime.dispose();
        },
      );
    }

    var app = await start();
    await app.hermes.saveSettings(
      HermesSettingsEdit(baseUrl: server.baseUrl, apiKey: server.key),
    );
    final answered = Completer<void>();
    app.events.tap((event, _, _) {
      if (event == ConduitEvents.turnFinished && !answered.isCompleted) {
        answered.complete();
      }
    });
    final sent = await app.turns.send(
      SendTurn(text: 'Which tide?', model: await app.agent),
    );
    await answered.future;
    final question = (await app.turns.readChat(sent.chatId)).messages.first;

    server
      ..holdNewSessions = Completer<void>()
      ..newSessionAsked = Completer<void>();
    app.turns
        .edit(
          EditTurn(
            chatId: sent.chatId,
            messageId: question.id,
            text: 'Which wind?',
          ),
        )
        .ignore();
    await server.newSessionAsked.future;
    await app.end();
    app = await start();
    addTearDown(() => app.end());

    final draft = await app.drafts.get(DraftRef(chatId: sent.chatId));
    check(draft.text).equals('Which wind?');
    check(
      (await app.turns.readChat(sent.chatId)).messages.first.content,
    ).equals('Which tide?');
  });
}
