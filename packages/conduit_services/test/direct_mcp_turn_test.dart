@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/fake_openai.dart';
import 'support/mcp_fixture.dart';
import 'support/core.dart';
import 'support/window.dart';

/// A direct turn that calls an MCP tool, end to end over real HTTP: a
/// fake OpenAI-compatible provider asks for the tool, the daemon asks a
/// window for approval, runs the tool on a real MCP server and hands the
/// result back to the provider for the answer.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late McpFixture mcpServer;
  late FakeOpenAi provider;
  late EventBus events;
  late UiRequestsService ui;
  late TurnsService turns;
  late String model;
  late String toolId;

  /// What the "window" answers to each approval; null leaves it waiting.
  String? answer = 'allow';
  final asked = <UiRequest>[];
  final completed = <TurnCompleted>[];
  final failed = <TurnFailed>[];
  final settled = <String>[];
  // Every event the window hears, in order, to wait on.
  final heard = StreamController<EventEnvelope>.broadcast();

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('direct-mcp-turn-test');
    runtime = await startTestCore(temporary);
    mcpServer = await McpFixture.start(requiredToken: 'mcp-token');
    provider = await FakeOpenAi.start();

    final direct = DirectService(runtime.container);
    await direct.setHistory(localOnly: true);
    final connections = await direct.save(
      DirectConnectionEdit(
        name: 'Fake',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['fake-model'],
      ),
    );
    model = DirectModelId.encode(
      connections.connections.single.id,
      'fake-model',
    );
    final servers = await McpService(runtime.container).save(
      McpServerEdit(
        name: 'Fixture',
        endpoint: mcpServer.endpoint.toString(),
        auth: McpAuth.bearer,
        bearerToken: 'mcp-token',
      ),
    );
    toolId = 'local_mcp:${servers.servers.single.id}';

    events = EventBus();
    ui = UiRequestsService(events);
    turns = TurnsService(runtime.container, events, uiRequests: ui);
    events.attach('window', (envelope) {
      heard.add(envelope);
      switch (envelope.event) {
        case ConduitEvents.uiRequest:
          final request = UiRequest.fromJson(envelope.payload);
          asked.add(request);
          final choice = answer;
          if (choice != null) {
            ui.respond(
              UiResponse(requestId: request.requestId, choice: choice),
            );
          }
        case ConduitEvents.turnCompleted:
          completed.add(TurnCompleted.fromJson(envelope.payload));
        case ConduitEvents.turnFailed:
          failed.add(TurnFailed.fromJson(envelope.payload));
        case ConduitEvents.uiSettled:
          settled.add(UiSettled.fromJson(envelope.payload).requestId);
      }
    });
  });

  tearDownAll(() async {
    await turns.dispose();
    // As the services' host closes it: last, so an answer still being
    // stored (its turn's settle outlives the service) tells nobody, and the
    // window's own stream closes after.
    events.close();
    await heard.close();
    await provider.close();
    await mcpServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Future<TurnCompleted> answered(SendTurn request) async {
    final before = completed.length + failed.length;
    final accepted = await turns.send(request);
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length + failed.length == before &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(failed, isEmpty, reason: failed.map((f) => f.args).join());
    return completed.last;
  }

  test('asks before the tool runs, then answers with its result', () async {
    answer = 'allow';
    final done = await answered(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    expect(asked, hasLength(1));
    expect(asked.single.kind, UiRequestKind.mcpApproval);
    expect(asked.single.messageArgs['serverName'], 'Fixture');
    expect(asked.single.detail['arguments'], contains('"value":"hi"'));
    expect(mcpServer.calls, hasLength(1));
    expect(done.text, contains('echoed: hi'));
    // The chat it waits in, so the window can alert in it.
    expect(asked.single.detail['chatId'], done.chatId);
  });

  test('"for this session" stops the asking', () async {
    asked.clear();
    answer = 'allowSession';
    await answered(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    await answered(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    expect(asked, hasLength(1));
    expect(mcpServer.calls, hasLength(3));
  });

  /// Ends this daemon's "for this session" approvals the way the core
  /// does: the server is switched off and on again.
  Future<void> forgetSessionApprovals() async {
    final mcp = McpService(runtime.container);
    final id = toolId.substring('local_mcp:'.length);
    await mcp.setEnabled(id, false);
    await mcp.setEnabled(id, true);
  }

  test('a denied call never reaches the server', () async {
    await forgetSessionApprovals();
    asked.clear();
    answer = 'deny';
    final before = completed.length + failed.length;
    final accepted = await turns.send(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (completed.length + failed.length == before &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(asked, hasLength(1));
    expect(mcpServer.calls, hasLength(3));
  });

  test('a run stopped while its tool waits takes the question back', () async {
    await forgetSessionApprovals();
    asked.clear();
    answer = null;
    final asking = heard.stream.firstWhere(
      (e) => e.event == ConduitEvents.uiRequest,
    );
    final accepted = await turns.send(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    final request = UiRequest.fromJson((await asking).payload).requestId;
    final settling = heard.stream.firstWhere(
      (e) =>
          e.event == ConduitEvents.uiSettled &&
          e.payload['requestId'] == request,
    );
    await turns.stop(accepted.chatId);
    // Settled now, not at its five-minute deadline: a window stops alerting.
    await settling;
    expect(settled, contains(request));
    expect(ui.pending.map((r) => r.requestId), isNot(contains(request)));
    expect(mcpServer.calls, hasLength(3));
  });

  test('"always" is remembered on the server, and shown there', () async {
    await forgetSessionApprovals();
    asked.clear();
    answer = 'allowAlways';
    final accepted = await turns.send(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    subscribeWindow(events, turns, 'window', <String>[accepted.chatId]);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (mcpServer.calls.length < 4 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(mcpServer.calls, hasLength(4));
    final list = await McpService(runtime.container).list();
    expect(list.servers.single.approvals.map((a) => a.toolName), <String>[
      'echo',
    ]);

    // Nor is a later turn: "always" is not a session approval, so this is
    // the remembered one answering.
    asked.clear();
    final again = await turns.send(
      SendTurn(model: model, text: 'Echo hi', toolIds: <String>[toolId]),
    );
    subscribeWindow(events, turns, 'window', <String>[again.chatId]);
    final until = DateTime.now().add(const Duration(seconds: 30));
    while (mcpServer.calls.length < 5 && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(asked, isEmpty);
    expect(mcpServer.calls, hasLength(5));
  });
}
