@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

/// Regenerate and Edit in a Hermes chat: the turn starts once Hermes has the question,
/// so a window hears of one that it doesn't take as refused, and has the old answer.
void main() {
  for (final (what, refuses, edits) in [
    ('a regenerate that Hermes refuses', true, false),
    ('a regenerate that Stop ends', false, false),
    ('an edit that Hermes refuses', true, true),
  ]) {
    test('$what is refused, and the old answer is there', () async {
      final folder = Directory.systemTemp.createTempSync('hermes-regenerate');
      addTearDown(() => folder.deleteSync(recursive: true));
      final runtime = await startTestCore(folder);
      addTearDown(runtime.dispose);
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      gateway.rest['GET /api/sessions/sess-1/messages'] = (uri, _) => (
        200,
        {
          'session_id': 'sess-1',
          'messages': [
            {'id': 1, 'role': 'user', 'content': 'Which tide?'},
            {'id': 2, 'role': 'assistant', 'content': 'The low one.'},
          ],
        },
      );
      gateway.answers['config.get'] = (_) => {'value': 'medium'};
      gateway.answers['prompt.submit'] = (_) =>
          const FakeRpcRefusal(4009, 'session_busy');
      final events = EventBus();
      final hermes = HermesService(runtime.container, events: events);
      final turns = TurnsService(
        runtime.container,
        events,
        uiRequests: UiRequestsService(events),
        hermes: hermes,
      );
      addTearDown(turns.dispose);
      final told = <String>[];
      events.tap((event, _, _) {
        if (event.startsWith('turn.')) told.add(event);
      });
      final agent = Completer<String>();
      runtime.container.listen<AsyncValue<List<Model>>>(modelsProvider, (
        _,
        next,
      ) {
        final model = next.value
            ?.where((model) => model.id.startsWith('hermes:'))
            .firstOrNull;
        if (model != null && !agent.isCompleted) agent.complete(model.id);
      });
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          desktopAuthKind: 'legacyToken',
          legacyToken: 'token',
        ),
      );
      const chat = 'local:hermes_sess-1';
      final before = (await turns.readChat(chat)).messages;
      final scope = await turns.holdScope(chat);
      addTearDown(() => turns.releaseScope(chat));
      final history = (
        matches: (Object? _) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      gateway.holds['GET /api/sessions/sess-1/messages'] = history;
      final model = await agent.future;
      final refused = check(
        edits
            ? turns.edit(
                EditTurn(
                  chatId: chat,
                  messageId: before.first.id,
                  text: 'Which wind?',
                  model: model,
                ),
              )
            : turns.regenerate(
                RegenerateTurn(
                  chatId: chat,
                  messageId: before.last.id,
                  model: model,
                ),
              ),
      ).throws<RpcError>(
        (it) => it.has((it) => it.args['reason'], 'reason').equals(
          refuses ? null : 'stopped',
        ),
      );
      await history.arrived.future;
      check(scope.read(chatMessagesProvider).last.isStreaming).isTrue();
      if (!refuses) {
        final ended = Completer<void>();
        scope.listen(chatMessagesProvider, (_, messages) {
          final answer = messages.lastOrNull;
          if (answer?.isStreaming ?? true) return;
          if (!ended.isCompleted) ended.complete();
        });
        turns.stop(chat).ignore();
        await ended.future;
      }
      history.release.complete();
      await refused;
      check(told).isEmpty();
      check(gateway.paramsOf('prompt.submit')).length.equals(refuses ? 1 : 0);
      final after = (await turns.readChat(chat)).messages;
      check(after.map((message) => message.content))
          .deepEquals(['Which tide?', 'The low one.']);
    });
  }
}
