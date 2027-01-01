@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

/// A message sent as a Regenerate or an edit has just been pressed in a Hermes chat. The
/// gateway runs nothing until it has cut the session for that, and would ask it at once.
void main() {
  for (final edits in [false, true]) {
    test(
      'a message right behind ${edits ? 'an edit' : 'a Regenerate'} goes into '
      "Hermes's queue once Hermes has the question",
      () async {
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
        final events = EventBus();
        final hermes = HermesService(runtime.container, events: events);
        final turns = TurnsService(
          runtime.container,
          events,
          uiRequests: UiRequestsService(events),
          hermes: hermes,
        );
        addTearDown(turns.dispose);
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
        final history = (
          matches: (Object? _) => true,
          arrived: Completer<void>(),
          release: Completer<void>(),
        );
        gateway.holds['GET /api/sessions/sess-1/messages'] = history;
        final model = await agent.future;
        // In the window's order; its message comes before the service has a turn.
        final asked = edits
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
              );
        final sent = turns.steer(
          const SteerTurn(chatId: chat, text: 'And the moon?'),
        );
        await history.arrived.future;
        check(gateway.paramsOf('prompt.submit')).isEmpty();
        history.release.complete();
        await asked;
        check((await sent).accepted).isTrue();
        check([
          for (final prompt in gateway.paramsOf('prompt.submit'))
            (prompt['text'], prompt['queued'] ?? false),
        ]).deepEquals([
          (edits ? 'Which wind?' : 'Which tide?', false),
          ('And the moon?', true),
        ]);
      },
    );
  }
}
