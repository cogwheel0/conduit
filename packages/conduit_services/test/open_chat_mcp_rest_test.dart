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
import 'package:test/test.dart';

import 'support/core.dart';

/// A provider whose model searches the web itself.
final class _Searches implements DirectProviderAdapter {
  final requests = <DirectCompletionRequest>[];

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
      events: Stream.fromIterable(const [
        DirectContentDelta('At dusk.'),
        DirectStreamDone(),
      ]),
      cancelToken: CancelToken(),
      done: Future<void>.value(),
    );
  }
}

void main() {
  test("the app's open chat sends what its composer shows as on: the provider's "
      'search, without the MCP server that rests', () async {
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
    await turns.send(const SendTurn(text: 'When do owls fly?', openChat: true));
    await over.future;
    expect(provider.requests.single.enableWebSearch, isTrue);
    expect(app.read(selectedToolIdsProvider), ['local_mcp:lantern']);
  });
}
