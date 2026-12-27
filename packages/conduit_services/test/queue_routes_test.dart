@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:collection/collection.dart' show MapEquality;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show durableSend;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_input.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show isManualModelSelectionProvider, selectedModelProvider;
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

  Future<void> holds() => hears(
    (e) =>
        e.event == ConduitEvents.queueChanged &&
        QueueState.fromJson(e.payload).held,
  );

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
    // Its answer was cut off, which holds what waits behind it for the user.
    final cutOff = await hears((e) => e.event == ConduitEvents.turnFailed);
    check(TurnFailed.fromJson(cutOff.payload).args['detail'])
        .equals('The Direct connection changed while it was answering.');
    await holds();
    turns.queueRetry(QueueRetry(id: first.chatId));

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

  for (final (how, go) in <(String, void Function(QueueState))>[
    ('Try Again', (queue) => turns.queueRetry(QueueRetry(id: queue.chatId))),
    (
      'an edit',
      (queue) => turns.queueEdit(
        QueueEdit(
          chatId: queue.chatId,
          draftId: queue.drafts.single.id,
          text: 'And cone ten?',
        ),
      ),
    ),
  ]) {
    test('a refused queue goes with the model picked since, by $how', () async {
      final direct = DirectService(runtime.container);
      final saved = await direct.save(
        DirectConnectionEdit(
          name: 'Spare',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['spare-model'],
        ),
      );
      final models = ModelsService(runtime.container, scopeOf: turns.scopeOf);
      addTearDown(models.dispose);
      turns.modelNow = models.modelFor;
      final running = provider.asked('hold:kiln Cone six is about');
      final first = await turns.send(
        SendTurn(model: model, text: 'hold:kiln Cone six is about'),
      );
      subscribeWindow(events, turns, 'window', <String>[first.chatId]);
      await running;
      turns.queueAdd(QueueAdd(chatId: first.chatId, text: 'And cone ten?'));
      await direct.remove(
        saved.connections.firstWhere((c) => c.name == 'Scripted').id,
      );
      await holds();
      turns.queueRetry(QueueRetry(id: first.chatId));
      final refused = QueueState.fromJson(
        (await hears(
          (e) =>
              e.event == ConduitEvents.queueChanged &&
              QueueState.fromJson(e.payload).admissionFailed,
        )).payload,
      );

      final spare = DirectModelId.encode(
        saved.connections.firstWhere((c) => c.name == 'Spare').id,
        'spare-model',
      );
      await models.select(spare, chatId: first.chatId);
      final asked = provider.asked('And cone ten?');
      go(refused);
      check((await asked)['model']).equals('spare-model');
      await hears(
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['messageId'] != first.assistantMessageId,
      );
      check(turns.queueGet(first.chatId).drafts).isEmpty();
    });
  }

  test('a refused queue whose shown model cannot be told is refused for that, '
      'and does not go to the model the chat used before', () async {
    final running = provider.asked('hold:kiln Cone six is about');
    final first = await turns.send(
      SendTurn(model: model, text: 'hold:kiln Cone six is about'),
    );
    subscribeWindow(events, turns, 'window', <String>[first.chatId]);
    await running;
    turns.queueAdd(QueueAdd(chatId: first.chatId, text: 'And cone ten?'));
    // Refused once for a model that is gone, with the chat's back after it.
    final scope = turns.scopeOf(first.chatId)!;
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    final selected = scope.read(selectedModelProvider.notifier);
    final usable = scope.read(selectedModelProvider);
    selected.set(
      Model(id: DirectModelId.encode('gone', 'gone-model'), name: 'Gone'),
    );
    provider.release('kiln');
    Future<QueueState> refusedFor(Map<String, String>? args) async =>
        QueueState.fromJson(
          (await hears((e) {
            if (e.event != ConduitEvents.queueChanged) return false;
            final queue = QueueState.fromJson(e.payload);
            return queue.admissionFailed &&
                const MapEquality<String, String>().equals(
                  queue.refusalArgs,
                  args,
                );
          })).payload,
        );
    await refusedFor({'model': ''});
    selected.set(usable);

    for (final (error, args) in [
      (
        const RpcError(
          code: ConduitErrorCodes.serverError,
          args: {'reason': 'modelsUnread'},
        ),
        {'reason': 'modelsUnread'},
      ),
      (const RpcError(code: ConduitErrorCodes.unsupported), null),
    ]) {
      turns.modelNow = (_) async => throw error;
      heard.clear();
      turns.queueRetry(QueueRetry(id: first.chatId));
      check((await refusedFor(args)).drafts.single.text)
          .equals('And cone ten?');
      check(provider.requests).length.equals(1);
    }

    turns.modelNow = (_) async => model;
    final asked = provider.asked('And cone ten?');
    turns.queueRetry(QueueRetry(id: first.chatId));
    check((await asked)['model']).equals('scripted-model');
  });

  // A message queued behind an answer goes to the model the chat shows when it
  // goes, whichever wrote that answer.
  for (final (how, picked, sendNow) in [
    ('by itself, with nothing picked', false, false),
    ('by itself', true, false),
    ('by Stop & Send', true, true),
  ]) {
    test('a queued message goes to the model shown, $how', () async {
      final direct = DirectService(runtime.container);
      final saved = await direct.save(
        DirectConnectionEdit(
          name: 'Spare',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['spare-model'],
        ),
      );
      final spare = DirectModelId.encode(
        saved.connections.firstWhere((c) => c.name == 'Spare').id,
        'spare-model',
      );
      final models = ModelsService(runtime.container, scopeOf: turns.scopeOf);
      addTearDown(models.dispose);
      turns.modelNow = models.modelFor;
      final running = provider.asked('hold:kiln Cone six is about');
      // Not the account's default when nothing is picked.
      final first = await turns.send(
        SendTurn(
          model: picked ? model : spare,
          text: 'hold:kiln Cone six is about',
        ),
      );
      subscribeWindow(events, turns, 'window', <String>[first.chatId]);
      await running;
      final queued = turns.queueAdd(
        QueueAdd(chatId: first.chatId, text: 'And cone ten?'),
      );
      if (picked) await models.select(spare, chatId: first.chatId);
      final asked = provider.asked('And cone ten?');
      if (sendNow) {
        unawaited(
          turns.queueSendNow(
            QueueDraftRef(
              chatId: first.chatId,
              draftId: queued.drafts.single.id,
            ),
          ),
        );
      } else {
        provider.release('kiln');
      }
      check((await asked)['model']).equals('spare-model');
    });
  }

  test('in the app\'s own chat a refused queue goes with the model picked '
      'since, by its Send', () async {
    final app = runtime.container;
    final direct = DirectService(app);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Spare',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['spare-model'],
      ),
    );
    String connection(String name) =>
        saved.connections.firstWhere((c) => c.name == name).id;
    Future<void> pick(String id) async {
      final models = (await app.read(directModelDiscoveryProvider.future))
          .models;
      app.read(isManualModelSelectionProvider.notifier).set(true);
      app
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((model) => model.id == id));
    }

    final held = Completer<void>();
    final refused = Completer<ChatDraftQueue>();
    final emptied = Completer<void>();
    final watch = app.listen(activeChatDraftQueueProvider, (_, queue) {
      if ((queue?.held ?? false) && !held.isCompleted) held.complete();
      if (queue?.admissionFailed ?? false) refused.complete(queue);
      if (refused.isCompleted && queue == null) emptied.complete();
    });
    addTearDown(watch.close);
    await pick(model);
    final running = provider.asked('hold:kiln Cone six is about');
    final first = durableSend(app, 'hold:kiln Cone six is about', null);
    await running;
    final queue = app.read(chatDraftQueueProvider.notifier);
    queue.enqueue('And cone ten?');
    final cutOff = check(first).throws<DirectChatInputException>();
    await direct.remove(connection('Scripted'));
    await cutOff;
    await held.future;
    queue.retryAdmission();
    check((await refused.future).backendRefusal)
        .equals(ChatBackendNotReady.modelUnavailable);

    await pick(DirectModelId.encode(connection('Spare'), 'spare-model'));
    final asked = provider.asked('And cone ten?');
    queue.retryAdmission();
    check((await asked)['model']).equals('spare-model');
    await emptied.future;
  });
}
