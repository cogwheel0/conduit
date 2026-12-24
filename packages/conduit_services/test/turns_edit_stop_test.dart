@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// Hermes, set up, whose saved secrets are read when the test says: the
/// service asks for them first, then the core as it prepares the edit.
class _Hermes extends HermesConfigController {
  static int asked = 0;
  static Completer<void> preparing = Completer<void>();
  static Completer<void> ready = Completer<void>();

  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
    apiKey: 'key',
    connectionId: 'gateway',
    sessionKey: 'session',
  );

  @override
  Future<void> waitForSecretsHydration() async {
    asked += 1;
    if (asked != 2) return;
    preparing.complete();
    await ready.future;
  }
}

/// Hermes as saved, whose secrets are also waited for with [hold].
class _SavedHermes extends HermesConfigController {
  static Future<void> Function()? hold;

  @override
  Future<void> waitForSecretsHydration() async {
    await super.waitForSecretsHydration();
    await hold?.call();
  }
}

void main() {
  for (final stops in [true, false]) {
    test(
      stops
          ? 'Stop while an edit is prepared leaves the chat as it was'
          : 'an address change leaves an edit Hermes is to answer alone while '
                'it is prepared',
      () async {
        _Hermes.preparing = Completer<void>();
        _Hermes.ready = Completer<void>();
        final temporary = Directory.systemTemp.createTempSync(
          'turns-edit-stop',
        );
        addTearDown(() => temporary.deleteSync(recursive: true));
        final runtime = await startTestCore(
          temporary,
          overrides: [hermesConfigProvider.overrideWith(_Hermes.new)],
        );
        addTearDown(runtime.dispose);
        final provider = await ScriptedOpenAi.start();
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
        final events = EventBus();
        final turns = TurnsService(
          runtime.container,
          events,
          uiRequests: UiRequestsService(events),
          chatPrompts: ChatPromptsService(events),
        );
        addTearDown(turns.dispose);
        final answered = Completer<void>();
        events.attach('window', (envelope) {
          if (envelope.event == ConduitEvents.turnCompleted) {
            answered.complete();
          }
        });
        final first = await turns.send(
          SendTurn(
            model: DirectModelId.encode(
              saved.connections.single.id,
              'scripted-model',
            ),
            text: 'wren',
          ),
        );
        subscribeWindow(events, turns, 'window', <String>[first.chatId]);
        await answered.future;
        await turns.settled(first.chatId);
        final scope = await turns.holdScope(first.chatId);
        addTearDown(() => turns.releaseScope(first.chatId));
        final shown = scope.read(chatMessagesProvider);
        var changed = false;
        scope.listen(chatMessagesProvider, (_, messages) {
          changed |= messages.length != shown.length;
        });

        _Hermes.asked = 0;
        final edit = turns.edit(
          EditTurn(
            chatId: first.chatId,
            messageId: first.userMessageId,
            model: kHermesDefaultModelId,
            text: 'rook',
          ),
        );
        // Left alone, it goes on to be refused for what it is: a chat kept on
        // this device takes no Hermes answer. That is before it changes.
        final refused = expectLater(
          edit,
          throwsA(
            isA<RpcError>().having(
              (e) => e.args['reason'],
              'reason',
              stops ? 'stopped' : 'directChatOtherModel',
            ),
          ),
        );
        await _Hermes.preparing.future;
        expect(turns.addressAnswering, isFalse);
        final stopping = stops
            ? turns.stop(first.chatId)
            : turns.stopAddressAnswers();
        _Hermes.ready.complete();
        await stopping;
        await refused;
        expect(changed, isFalse);
      },
    );
  }

  test(
    'Stop while an edit of a Hermes session is prepared sends nothing',
    () async {
      final temporary = Directory.systemTemp.createTempSync('hermes-edit-stop');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(
        temporary,
        overrides: [hermesConfigProvider.overrideWith(_SavedHermes.new)],
      );
      addTearDown(runtime.dispose);
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      gateway.answers['config.get'] = (_) => {'value': 'medium'};
      gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
        200,
        {
          'messages': uri.queryParameters['offset'] == '0'
              ? [
                  {'id': 11, 'role': 'user', 'content': 'wren'},
                  {'id': 12, 'role': 'assistant', 'content': 'A small bird.'},
                ]
              : <Object?>[],
        },
      );
      final events = EventBus();
      final hermes = HermesService(runtime.container, events: events);
      final turns = TurnsService(runtime.container, events, hermes: hermes);
      addTearDown(turns.dispose);
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      );
      const chatId = 'local:hermes_stored-1';
      final scope = await turns.holdScope(chatId);
      addTearDown(() => turns.releaseScope(chatId));
      final shown = await hermes.transcript('stored-1', reload: true);
      scope.read(chatMessagesProvider.notifier).setMessages(shown);

      // The core asks once more, with the edit admitted.
      final preparing = Completer<void>();
      final ready = Completer<void>();
      _SavedHermes.hold = () async {
        if (!turns.isRunning(chatId)) return;
        if (!preparing.isCompleted) preparing.complete();
        await ready.future;
      };
      addTearDown(() => _SavedHermes.hold = null);
      final refused = expectLater(
        turns.edit(
          EditTurn(chatId: chatId, messageId: shown.first.id, text: 'rook'),
        ),
        throwsA(
          isA<RpcError>().having((e) => e.args['reason'], 'reason', 'stopped'),
        ),
      );
      await preparing.future;
      final stopping = turns.stop(chatId);
      ready.complete();
      await stopping;
      await refused;
      expect(gateway.calls.where((c) => c.$1 == 'prompt.submit'), isEmpty);
      expect(scope.read(chatMessagesProvider).map((m) => m.content), <String>[
        'wren',
        'A small bird.',
      ]);
    },
  );
}
