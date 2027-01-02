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
import 'support/held_back.dart';
import 'support/window.dart';

/// A Hermes approval put to a window goes with the run that asked it.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  final requests = HoldsBack();

  setUpAll(() async {
    HttpOverrides.global = requests;
    temporary = Directory.systemTemp.createTempSync('hermes-approval-ends');
    runtime = await startTestCore(temporary);
    hermesServer = await FakeHermesServer.start();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    await hermesServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  /// The Hermes agent, once the connection lists it.
  Future<Model> agentListed() {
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

  /// A window's chat whose run waits on an approval.
  Future<
    ({
      TurnsService turns,
      UiRequestsService ui,
      Stream<EventEnvelope> heard,
      String chatId,
      String request,
      void Function({required bool there}) window,
    })
  >
  waiting() async {
    final events = EventBus();
    final hermes = HermesService(runtime.container, events: events);
    final listed = agentListed();
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    // Closed last: the turns' disposal still says things.
    final heard = StreamController<EventEnvelope>.broadcast();
    addTearDown(heard.close);
    // After the services, as their host closes it: a settle still in
    // flight then tells nobody, before the window's stream closes.
    addTearDown(events.close);
    events.attach('window', heard.add);
    final uiRequests = UiRequestsService(events);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: uiRequests,
      hermes: hermes,
    );
    addTearDown(turns.dispose);

    final agent = await listed;
    await ModelsService(runtime.container).select(agent.id);

    final asking = heard.stream.firstWhere(
      (e) => e.event == ConduitEvents.uiRequest,
    );
    final accepted = await turns.send(
      SendTurn(text: 'Please approve the pruning', model: agent.id),
    );
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    final request = UiRequest.fromJson((await asking).payload).requestId;
    return (
      turns: turns,
      ui: uiRequests,
      heard: heard.stream,
      chatId: accepted.chatId,
      request: request,
      window: ({required there}) {
        if (there) {
          events.attach('window', heard.add);
          subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
        } else {
          events.detach('window');
          uiRequests.onWindowsChanged();
        }
      },
    );
  }

  test('a run stopped while it waits on an approval takes the question '
      'back', () async {
    final (:turns, ui: uiRequests, :heard, :chatId, :request, window: _) = await waiting();
    final settling = heard.firstWhere(
      (e) =>
          e.event == ConduitEvents.uiSettled &&
          e.payload['requestId'] == request,
    );
    await turns.stop(chatId);
    // Unanswered, it would wait for ever, and a window would alert in it.
    await settling;
    expect(
      uiRequests.pending.map((r) => r.requestId),
      isNot(contains(request)),
    );
    expect(hermesServer.approvals, isEmpty);
  });

  test('the last window going answers nothing: the card waits for a '
      'window', () async {
    final (turns: _, :ui, :heard, chatId: _, :request, :window) =
        await waiting();
    final before = hermesServer.approvals.length;
    window(there: false);
    await pumpEventQueue(times: 200);
    expect(ui.pending.map((r) => r.requestId), [request]);
    window(there: true);
    expect(hermesServer.approvals.length, before);

    final done = heard.firstWhere(
      (e) => e.event == ConduitEvents.turnCompleted,
    );
    ui.respond(UiResponse(requestId: request, choice: 'once'));
    await done;
    expect(hermesServer.approvals.skip(before).map((a) => a['choice']), [
      'once',
    ]);
  });

  test('an answer held back is not made a Deny when the last window goes: its '
      'card waits for a window', () async {
    final (turns: _, :ui, :heard, chatId: _, :request, :window) =
        await waiting();
    final asking = heard.firstWhere((e) => e.event == ConduitEvents.uiRequest);
    final before = hermesServer.approvals.length;
    requests.holding = true;
    addTearDown(() => requests.holding = false);
    ui.respond(UiResponse(requestId: request, choice: 'once'));
    final again = UiRequest.fromJson((await asking).payload);

    // Tailscale is back as the last window goes.
    requests.holding = false;
    window(there: false);
    await pumpEventQueue();
    // What a window that comes back is shown.
    expect(ui.pending.map((r) => r.requestId), [again.requestId]);
    expect(ui.pending.single.detail['heldBack'], heldBackArgs);
    window(there: true);
    expect(hermesServer.approvals.length, before);

    final done = heard.firstWhere(
      (e) => e.event == ConduitEvents.turnCompleted,
    );
    ui.respond(UiResponse(requestId: again.requestId, choice: 'once'));
    await done;
    expect(hermesServer.approvals.skip(before).map((a) => a['choice']), [
      'once',
    ]);
  });

  test("the next approval of a run is asked for in place of the last one, and "
      'does not say why its answer was held back', () async {
    final (turns: _, :ui, :heard, chatId: _, :request, window: _) = await waiting();
    Future<UiRequest> next() async => UiRequest.fromJson(
      (await heard.firstWhere(
        (e) => e.event == ConduitEvents.uiRequest,
      )).payload,
    );
    var asking = next();
    requests.holding = true;
    addTearDown(() => requests.holding = false);
    ui.respond(UiResponse(requestId: request, choice: 'once'));
    expect((await asking).detail, contains('heldBack'));

    asking = next();
    hermesServer.askNext('Clean the cache folder');
    final second = await asking;
    // The reason the API server gives, then the command it is about.
    expect(
      second.messageArgs['summary'],
      'Clean the cache folder\n\nrm -rf build',
    );
    expect(second.detail, isNot(contains('heldBack')));
    await pumpEventQueue();
    expect(ui.pending.map((r) => r.requestId), [second.requestId]);

    requests.holding = false;
    final asked = hermesServer.approvals.length;
    final done = heard.firstWhere(
      (e) => e.event == ConduitEvents.turnCompleted,
    );
    ui.respond(UiResponse(requestId: second.requestId, choice: 'once'));
    await done;
    expect(hermesServer.approvals.skip(asked).map((a) => a['choice']), [
      'once',
    ]);
  });

  test('an answer Tailscale holds back is asked for again, saying why, and '
      'the next one reaches Hermes', () async {
    final (turns: _, :ui, :heard, chatId: _, :request, window: _) = await waiting();
    final asking = heard.firstWhere((e) => e.event == ConduitEvents.uiRequest);
    requests.holding = true;
    addTearDown(() => requests.holding = false);
    ui.respond(UiResponse(requestId: request, choice: 'once'));
    final again = UiRequest.fromJson((await asking).payload);
    expect(again.detail['heldBack'], heldBackArgs);
    final before = hermesServer.approvals.length;

    requests.holding = false;
    final done = heard.firstWhere(
      (e) => e.event == ConduitEvents.turnCompleted,
    );
    ui.respond(UiResponse(requestId: again.requestId, choice: 'once'));
    await done;
    expect(hermesServer.approvals.skip(before).map((a) => a['choice']), [
      'once',
    ]);
  });

  // Before v0.22.1 Hermes could take the same answer for the next approval.
  for (final generation in [7, null]) {
    test('after an answer that may have arrived the card says so, and '
        '${generation == null ? 'no other goes out' : 'sends the same one '
                  'alone'}', () async {
      final (generationWas, lostWas) = (
        hermesServer.approvalGeneration,
        hermesServer.approvalLost,
      );
      addTearDown(
        () => hermesServer
          ..approvalGeneration = generationWas
          ..approvalLost = lostWas,
      );
      hermesServer.approvalGeneration = generation;
      final (turns: _, :ui, :heard, chatId: _, :request, window: _) =
          await waiting();
      Future<UiRequest> answered(String id, String choice) async {
        final next = heard.firstWhere(
          (e) => e.event == ConduitEvents.uiRequest,
        );
        ui.respond(UiResponse(requestId: id, choice: choice));
        return UiRequest.fromJson((await next).payload);
      }

      final before = hermesServer.approvals.length;
      Iterable<Object?> sent() =>
          hermesServer.approvals.skip(before).map((a) => a['choice']);
      hermesServer.approvalLost = 504;
      final card = await answered(request, 'once');
      void says(UiRequest card) => expect(card.detail, {
        ...card.detail,
        'choices': ['once'],
        UiRequestDetail.unconfirmed: generation == null
            ? UiRequestDetail.wait
            : UiRequestDetail.again,
        UiRequestDetail.given: 'once',
      });
      says(card);
      // From a window that doesn't know of it.
      var still = await answered(card.requestId, 'deny');
      expect(sent(), ['once']);
      if (generation == null) {
        hermesServer.approvalLost = null;
        await answered(still.requestId, UiRequestDetail.again);
        expect(sent(), ['once']);
        return;
      }

      // Sent again and refused: that says nothing of the first.
      hermesServer.approvalLost = 403;
      still = await answered(still.requestId, UiRequestDetail.again);
      says(still);
      expect(still.detail[UiRequestDetail.failed], isTrue);
      await answered(still.requestId, 'deny').then((card) => still = card);
      expect(sent(), ['once', 'once']);

      hermesServer.approvalLost = null;
      final done = heard.firstWhere(
        (e) => e.event == ConduitEvents.turnCompleted,
      );
      ui.respond(
        UiResponse(requestId: still.requestId, choice: UiRequestDetail.again),
      );
      await done;
      expect(sent(), ['once', 'once', 'once']);
    });
  }

  test('an answer that was refused puts the card back, and it says so',
      () async {
    final (turns: _, :ui, :heard, chatId: _, :request, window: _) =
        await waiting();
    hermesServer.approvalLost = 403;
    addTearDown(() => hermesServer.approvalLost = null);
    final next = heard.firstWhere((e) => e.event == ConduitEvents.uiRequest);
    ui.respond(UiResponse(requestId: request, choice: 'once'));
    final card = UiRequest.fromJson((await next).payload);
    expect(card.detail[UiRequestDetail.failed], isTrue);
    expect(card.detail, isNot(contains(UiRequestDetail.unconfirmed)));
    expect(card.detail['choices'], ['once', 'deny']);
  });
}
