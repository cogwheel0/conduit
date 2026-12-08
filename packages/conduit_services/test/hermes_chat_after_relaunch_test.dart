@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart'
    show modelsProvider, selectedModelProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// A Hermes session's chat opened from the list as it is after a relaunch:
/// an Open WebUI account and a Hermes connection, no model picked for the
/// chat, and the account's selection an Open WebUI model. Each case has a
/// daemon of its own.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late FakeHermesServer hermesServer;
  late EventBus events;
  late HermesService hermes;
  late TurnsService turns;
  late ChatsService chats;
  late ModelsService models;
  late Map<String, Completer<TurnFinished>> finishing;

  setUp(() async {
    finishing = <String, Completer<TurnFinished>>{};
    temporary = Directory.systemTemp.createTempSync('hermes-after-relaunch');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['fake-model'];
    hermesServer = await FakeHermesServer.start();
    addTearDown(hermesServer.close);
    events = EventBus();
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) {
        finishing
            .remove(envelope.payload['chatId'])
            ?.complete(TurnFinished.fromJson(envelope.payload));
      }
    });
    hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
      temporary: turns.temporary,
    )..turns = turns;
    addTearDown(chats.dispose);
    models = ModelsService(runtime.container, events: events);

    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
  });

  /// The model listed first whose id [matches], once the list has one.
  Future<Model> listed(bool Function(String id) matches) {
    final found = Completer<Model>();
    final watch = runtime.container.listen<AsyncValue<List<Model>>>(
      modelsProvider,
      (_, next) {
        final model = next.value?.where((m) => matches(m.id)).firstOrNull;
        if (model != null && !found.isCompleted) found.complete(model);
      },
      fireImmediately: true,
    );
    return found.future.whenComplete(watch.close);
  }

  /// Hermes connected, and the account's selection the Open WebUI model, as
  /// the preferences restore it at launch; the Hermes agent.
  Future<Model> relaunched() async {
    final openWebUi = await listed((id) => id == 'fake-model');
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    final agent = await listed((id) => id.startsWith('hermes:agent:'));
    runtime.container.read(selectedModelProvider.notifier).set(openWebUi);
    return agent;
  }

  /// [chatId]'s next turn's end.
  Future<TurnFinished> nextEnd(String chatId) {
    subscribeWindow(events, turns, 'window', <String>[chatId]);
    return finishing.putIfAbsent(chatId, Completer<TurnFinished>.new).future;
  }

  test('a Hermes chat opened from the list shows its gateway and its first '
      'message reaches it', () async {
    final agent = await relaunched();
    final session = hermesServer.seedForeign(
      title: 'Tide tables',
      source: 'api_server',
      turns: const <(String, String)>[('When is high tide?', 'At noon.')],
    );
    final chatId = hermesChatId(session);

    // The header: what the window's list for the chat selects.
    final shown = await models.list(ModelListQuery(chatId: chatId));
    expect(shown.selectedId, agent.id);
    // What else the window reads as the chat opens. Whether Chat Settings
    // has a form for it is not this test's: only what the reads ask.
    await ChatSettingsService(runtime.container, scopeOf: turns.scopeOf)
        .get(ChatSettingsQuery(chatId: chatId, modelId: shown.selectedId))
        .then<void>((_) {}, onError: (Object _) {});
    await ComposerService(runtime.container).options(
      ComposerOptionsQuery(chatId: chatId, modelId: shown.selectedId),
    );

    // The window sends with the model it shows.
    final ended = nextEnd(chatId);
    await turns.send(
      SendTurn(chatId: chatId, text: 'And low tide?', model: shown.selectedId),
    );
    expect((await ended).ok, isTrue);
    expect(hermesServer.runRequests.single['session_id'], session);
    expect(
      owui.requests.where((r) => Uri.decodeFull(r).contains('local:hermes_')),
      isEmpty,
      reason: 'a Hermes chat is never asked of Open WebUI',
    );
  });

  test('a message to a Hermes chat that fails while it is prepared ends as '
      'not sent, its words kept, and reaches neither server', () async {
    await relaunched();
    final session = hermesServer.seedForeign(
      title: 'Tide tables',
      source: 'api_server',
    );
    final chatId = hermesChatId(session);

    // A window still showing the Open WebUI model, as 0.2.0's did.
    final ended = nextEnd(chatId);
    await turns.send(
      SendTurn(chatId: chatId, text: 'And low tide?', model: 'fake-model'),
    );
    final end = await ended;
    expect(end.ok, isFalse);

    final detail = (await chats.get(chatId))!;
    final question = detail.messages.singleWhere((m) => m.role == 'user');
    expect(question.content, 'And low tide?');
    final answer = detail.messages.singleWhere((m) => m.role == 'assistant');
    expect(answer.streaming, isFalse);
    expect(
      answer.blocks.where((b) => b.kind == MessageBlockKind.error).single.type,
      'messageNotSent',
    );
    expect(hermesServer.runRequests, isEmpty);
    expect(
      owui.requests.where((r) => r.contains('/api/chat/completions')),
      isEmpty,
    );
  });
}
