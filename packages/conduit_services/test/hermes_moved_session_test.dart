@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/window.dart';

/// A Hermes answer that Hermes continues in another session while it runs
/// (its chain's session was deleted, or compressed under a new lineage
/// root): the chat's id changes under the running turn, and a window
/// showing the chat (the Mac's) keeps hearing it.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  late EventBus events;
  late HermesService hermes;
  late TurnsService turns;
  late ChatsService chats;

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-moved-session');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    hermesServer = await FakeHermesServer.start();
    addTearDown(hermesServer.close);
    events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
      temporary: turns.temporary,
    )..turns = turns;
    addTearDown(chats.dispose);
  });

  /// The Hermes agent, once an API-server connection lists it.
  Future<Model> connected() async {
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    final found = Completer<Model>();
    final watch = runtime.container.listen<AsyncValue<List<Model>>>(
      modelsProvider,
      (_, next) {
        final model = next.value
            ?.where((m) => m.id.startsWith('hermes:agent:'))
            .firstOrNull;
        if (model != null && !found.isCompleted) found.complete(model);
      },
      fireImmediately: true,
    );
    return found.future.whenComplete(watch.close);
  }

  test('a chained answer Hermes moves to another session reaches the window '
      'showing the chat, which follows it to the new session', () async {
    final agent = await connected();
    // A session with one answered turn in a Responses chain.
    final session = hermesServer.seedForeign(
      title: 'Harbour notes',
      source: 'api_server',
      turns: const <(String, String)>[('When is high tide?', 'At noon.')],
    );
    hermesServer.messages[session]!.last['response_id'] = 'resp_seed';
    hermesServer.responseSessions['resp_seed'] = session;
    hermesServer.movedChains.add(session);
    final oldId = hermesChatId(session);

    // The Mac's window: shows the chat, and on `route.remap` subscribes to
    // the chat's new id as its chat store does.
    var shown = oldId;
    final remaps = <RouteRemap>[];
    final heard = <EventEnvelope>[];
    events.attach('window', (envelope) {
      heard.add(envelope);
      if (envelope.event == ConduitEvents.routeRemap) {
        final remap = RouteRemap.fromJson(envelope.payload);
        remaps.add(remap);
        if (remap.fromId == shown) {
          shown = remap.toId;
          subscribeWindow(events, turns, 'window', <String>[shown]);
        }
      }
    });
    subscribeWindow(events, turns, 'window', <String>[oldId]);
    // The turn's end, under whatever id it is published, heard or not.
    final ended = Completer<TurnFinished>();
    final stopTap = events.tap((event, _, payload) {
      if (event == ConduitEvents.turnFinished && !ended.isCompleted) {
        ended.complete(TurnFinished.fromJson(payload));
      }
    });
    addTearDown(stopTap);

    await turns.send(
      SendTurn(
        text: 'hold:moved The tide turns at the harbour wall',
        model: agent.id,
        chatId: oldId,
      ),
    );
    await hermesServer.runHeld('moved');
    hermesServer.release('moved');
    final end = await ended.future;

    expect(
      hermesServer.responseRequests.single['previous_response_id'],
      'resp_seed',
      reason: 'the second turn continued the chain',
    );
    final moved = hermesServer.responseSessions.entries
        .singleWhere((e) => e.key != 'resp_seed')
        .value;
    expect(moved, isNot(session));
    final newId = hermesChatId(moved);
    expect(end.ok, isTrue);
    expect(end.chatId, newId);

    // The window heard the whole answer end, in the chat it now shows.
    final completed = heard
        .where((e) => e.event == ConduitEvents.turnCompleted)
        .map((e) => TurnCompleted.fromJson(e.payload))
        .toList();
    expect(completed.map((c) => (c.chatId, c.text.trim())), <(String, String)>[
      (newId, 'The tide turns at the harbour wall'),
    ]);
    expect(
      heard.where(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            TurnFinished.fromJson(e.payload).chatId == newId,
      ),
      hasLength(1),
    );

    expect(shown, newId);
    // Told once, before anything is published under the new id.
    expect(remaps.where((r) => r.fromId == oldId), <RouteRemap>[
      RouteRemap(fromId: oldId, toId: newId),
    ]);
    final firstUnderNew = heard.indexWhere(
      (e) => e.event != ConduitEvents.routeRemap && e.scope == newId,
    );
    final remapAt = heard.indexWhere(
      (e) => e.event == ConduitEvents.routeRemap,
    );
    expect(remapAt, greaterThanOrEqualTo(0));
    expect(firstUnderNew, greaterThan(remapAt));
    // What the window is caught up with as it subscribes on the remap names
    // the chat's new id too: nothing under the new id speaks of the old one.
    expect(
      heard
          .where((e) => e.scope == newId && e.payload['chatId'] != null)
          .map((e) => (e.event, e.payload['chatId'])),
      everyElement(predicate<(String, Object?)>((e) => e.$2 == newId)),
    );
    // Opened again, the chat under its new id has the answer.
    final detail = await chats.get(newId);
    expect(
      detail!.messages.last.content.trim(),
      'The tide turns at the harbour wall',
    );
  });
}
