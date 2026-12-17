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

/// A Hermes approval put to a window goes with the run that asked it.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-approval-ends');
    runtime = await startTestCore(temporary);
    hermesServer = await FakeHermesServer.start();
  });

  tearDownAll(() async {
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

  test('a run stopped while it waits on an approval takes the question '
      'back', () async {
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
    final settling = heard.stream.firstWhere(
      (e) =>
          e.event == ConduitEvents.uiSettled &&
          e.payload['requestId'] == request,
    );
    await turns.stop(accepted.chatId);
    // Unanswered, it would wait for ever, and a window would alert in it.
    await settling;
    expect(
      uiRequests.pending.map((r) => r.requestId),
      isNot(contains(request)),
    );
    expect(hermesServer.approvals, isEmpty);
  });
}
