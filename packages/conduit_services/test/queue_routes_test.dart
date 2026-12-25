@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// A message queued behind an answer on a backend other than Open WebUI, as
/// a window queues it through `queue.*`: a Direct connection's chat kept on
/// this computer, against a scripted provider.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late EventBus events;
  late TurnsService turns;
  late String model;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;

  setUp(() async {
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    temporary = Directory.systemTemp.createTempSync('queue-routes');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    events = EventBus();
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        final (test, done) = waiter;
        if (!test(envelope)) return false;
        done.complete(envelope);
        return true;
      });
    });
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future;
  }

  test('a message typed while a Direct answer runs is queued, sent once the '
      'answer ends, and its answer reaches the window', () async {
    final first = await turns.send(
      SendTurn(model: model, text: 'hold:kiln Cone six is about'),
    );
    subscribeWindow(events, turns, 'window', <String>[first.chatId]);
    await hears(
      (e) =>
          e.event == ConduitEvents.queueChanged &&
          QueueState.fromJson(e.payload).offer,
    );

    // A note this chat's model cannot use is refused at the door, as at
    // Send, before anything is queued.
    check(
        () => turns.queueAdd(
          QueueAdd(
            chatId: first.chatId,
            text: 'And the glaze notes?',
            context: const <ContextAttachmentDto>[
              ContextAttachmentDto(
                id: 'note-1',
                kind: ContextAttachmentKind.note,
                name: 'Glaze notes',
              ),
            ],
          ),
        ),
      ).throws<RpcError>()
      ..has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported)
      ..has((e) => e.args['reason'], 'reason').equals('contextNotOffered');
    check(turns.queueGet(first.chatId).drafts).isEmpty();

    final queued = turns.queueAdd(
      QueueAdd(chatId: first.chatId, text: 'And cone ten?'),
    );
    check(queued.drafts.single.text).equals('And cone ten?');
    final asked = provider.asked('And cone ten?');

    provider.release('kiln');
    await asked;
    final started = TurnStarted.fromJson(
      (await hears(
        (e) =>
            e.event == ConduitEvents.turnStarted &&
            e.payload['messageId'] != first.assistantMessageId,
      )).payload,
    );
    await hears(
      (e) =>
          e.event == ConduitEvents.turnCompleted &&
          e.payload['messageId'] == started.messageId,
    );
    check(turns.queueGet(first.chatId).drafts).isEmpty();
  });

  test('a queued message whose connection is removed meanwhile stays, and the '
      'window is told that the model is gone', () async {
    final running = provider.asked('hold:kiln Cone six is about');
    final first = await turns.send(
      SendTurn(model: model, text: 'hold:kiln Cone six is about'),
    );
    subscribeWindow(events, turns, 'window', <String>[first.chatId]);
    await running;
    turns.queueAdd(QueueAdd(chatId: first.chatId, text: 'And cone ten?'));
    final direct = DirectService(runtime.container);
    await direct.remove((await direct.list()).connections.single.id);
    provider.release('kiln');

    final refused = QueueState.fromJson(
      (await hears(
        (e) =>
            e.event == ConduitEvents.queueChanged &&
            QueueState.fromJson(e.payload).admissionFailed,
      )).payload,
    );
    check(refused.drafts.single.text).equals('And cone ten?');
    check(refused.phase).equals(QueuePhase.idle);
    check(refused.refusalArgs).isNotNull().deepEquals({'model': ''});
    check(provider.requests).length.equals(1);
  });
}
