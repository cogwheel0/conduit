@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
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

  test('a run stopped while it waits on an approval takes the question '
      'back', () async {
    final events = EventBus();
    final hermes = HermesService(runtime.container, events: events);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    final uiRequests = UiRequestsService(events);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: uiRequests,
      hermes: hermes,
    );
    addTearDown(turns.dispose);
    final asked = <UiRequest>[];
    final settled = <String>[];
    events.attach('window', (envelope) {
      switch (envelope.event) {
        case ConduitEvents.uiRequest:
          asked.add(UiRequest.fromJson(envelope.payload));
        case ConduitEvents.uiSettled:
          settled.add(UiSettled.fromJson(envelope.payload).requestId);
      }
    });

    final models = ModelsService(runtime.container);
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    ModelSummary? agent;
    while (agent == null && DateTime.now().isBefore(deadline)) {
      agent = (await models.list()).models
          .where((m) => m.id.startsWith('hermes:agent:'))
          .firstOrNull;
      if (agent == null) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    await models.select(agent!.id);

    final accepted = await turns.send(
      SendTurn(text: 'Please approve the pruning', model: agent.id),
    );
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    while (asked.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final request = asked.single.requestId;
    await turns.stop(accepted.chatId);
    while (!settled.contains(request) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Unanswered, it would wait for ever, and a window would alert in it.
    expect(settled, contains(request));
    expect(
      uiRequests.pending.map((r) => r.requestId),
      isNot(contains(request)),
    );
    expect(hermesServer.approvals, isEmpty);
  });
}
