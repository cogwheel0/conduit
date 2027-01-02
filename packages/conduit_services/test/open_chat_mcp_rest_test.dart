@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show imageGenerationEnabledProvider, webSearchEnabledProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/mcp_fixture.dart';

/// A provider whose first model searches the web itself. The second one's search runs on
/// this device.
final class _Searches implements DirectProviderAdapter {
  final requests = <DirectCompletionRequest>[];

  /// While set, an answer goes on until it is completed.
  Completer<void>? hold;

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => [
    DirectRemoteModel(
      id: 'owl',
      capabilities: const {'ollama_cloud': true, 'web_search': true},
    ),
    DirectRemoteModel(id: 'heron'),
  ];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    requests.add(request);
    return DirectCompletionRun(
      id: 'run-${requests.length}',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: _answer(hold?.future),
      cancelToken: CancelToken(),
      done: Future<void>.value(),
    );
  }

  Stream<DirectStreamEvent> _answer(Future<void>? held) async* {
    yield const DirectContentDelta('At dusk.');
    await held;
    yield const DirectStreamDone();
  }
}

void main() {
  Future<(ProviderContainer, _Searches)> started() async {
    final temporary = Directory.systemTemp.createTempSync('open-chat-mcp');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final provider = _Searches();
    final runtime = await startTestCore(
      temporary,
      overrides: [
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([provider]),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    final app = runtime.container;
    final direct = DirectService(app);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    await direct.save(
      const DirectConnectionEdit(
        name: 'Marsh',
        kind: DirectKind.ollama,
        baseUrl: 'http://marsh.example',
      ),
    );
    return (app, provider);
  }

  test(
    "the app's open chat sends what its composer shows as on: the provider's "
    'search, without the MCP server that rests',
    () async {
      final (app, provider) = await started();
      final listed = Completer<void>();
      final models = app.listen(modelsProvider, (_, next) {
        final owl = next.value?.where((m) => m.name == 'owl').firstOrNull;
        if (owl == null || listed.isCompleted) return;
        app.read(selectedModelProvider.notifier).set(owl);
        listed.complete();
      }, fireImmediately: true);
      addTearDown(models.close);
      await listed.future;
      app.read(selectedToolIdsProvider.notifier).set(['local_mcp:lantern']);
      app.read(webSearchEnabledProvider.notifier).set(true);
      app.read(imageGenerationEnabledProvider.notifier).set(false);

      final events = EventBus();
      final over = Completer<void>();
      events.attach('window', (it) {
        if (it.event == ConduitEvents.turnFinished && !over.isCompleted) {
          over.complete();
        }
      });
      final turns = TurnsService(app, events, followsAppChat: true);
      addTearDown(turns.dispose);
      await turns.send(
        const SendTurn(text: 'When do owls fly?', openChat: true),
      );
      await over.future;
      expect(provider.requests.single.enableWebSearch, isTrue);
      expect(app.read(selectedToolIdsProvider), ['local_mcp:lantern']);
    },
  );

  test(
    "what goes with a window's turn goes by the model that answers it, not by "
    "the chat's",
    () async {
      final server = await McpFixture.start();
      addTearDown(server.close);
      final (app, provider) = await started();
      final saved = await McpService(app).save(
        McpServerEdit(name: 'Lantern', endpoint: server.endpoint.toString()),
      );
      final tools = ['local_mcp:${saved.servers.single.id}'];
      final listed = Completer<List<String>>();
      final models = app.listen(modelsProvider, (_, next) {
        final ids = [
          for (final name in ['owl', 'heron'])
            ...?next.value?.where((m) => m.name == name).map((m) => m.id),
        ];
        if (ids.length == 2 && !listed.isCompleted) listed.complete(ids);
      }, fireImmediately: true);
      addTearDown(models.close);
      final [owl, heron] = await listed.future;

      final events = EventBus();
      final overs = <Completer<void>>[];
      Future<void> nextOver() => (overs..add(Completer<void>())).last.future;
      events.attach('window', (it) {
        if (it.event == ConduitEvents.turnFinished) {
          overs.removeAt(0).complete();
        }
      });
      final turns = TurnsService(app, events);
      addTearDown(turns.dispose);
      final shown = ModelsService(app, scopeOf: turns.scopeOf);
      addTearDown(shown.dispose);
      turns.modelNow = shown.modelFor;

      // What the last request took along: the provider's search, or the server.
      Future<(bool, bool)> went(Future<void> Function() turn) async {
        final over = nextOver();
        await turn();
        await over;
        final request = provider.requests.last;
        return (
          request.enableWebSearch && request.remoteModelId == 'owl',
          request.tools?.definitions.any((it) => it.serverName == 'Lantern') ??
              false,
        );
      }

      const search = (true, false);
      const serverToo = (false, true);
      late SendTurnAccepted asked;
      Future<(bool, bool)> send(String model) => went(
        () async => asked = await turns.send(
          SendTurn(
            chatId: provider.requests.isEmpty ? null : asked.chatId,
            text: 'When do owls fly?',
            model: model,
            webSearch: true,
            toolIds: tools,
          ),
        ),
      );
      expect(await send(heron), serverToo);
      await turns.settled(asked.chatId);
      expect(await send(owl), search, reason: 'an @ model');
      for (final (model, goes) in [(heron, serverToo), (owl, search)]) {
        await turns.settled(asked.chatId);
        expect(
          await went(
            () => turns.regenerate(
              RegenerateTurn(
                chatId: asked.chatId,
                messageId: asked.assistantMessageId,
                model: model,
                webSearch: true,
                toolIds: tools,
              ),
            ),
          ),
          goes,
          reason: 'Regenerate With $model',
        );
      }

      // Queued behind another model's answer, a message goes to the one shown.
      await turns.settled(asked.chatId);
      await shown.select(owl, chatId: asked.chatId);
      final hold = provider.hold = Completer<void>();
      final heronsOver = nextOver();
      asked = await turns.send(
        SendTurn(
          chatId: asked.chatId,
          text: 'And herons?',
          model: heron,
          webSearch: true,
          toolIds: tools,
        ),
      );
      turns.queueAdd(QueueAdd(chatId: asked.chatId, text: 'And bats?'));
      expect(
        await went(() async {
          hold.complete();
          await heronsOver;
        }),
        search,
        reason: 'a queued message',
      );
    },
  );
}
