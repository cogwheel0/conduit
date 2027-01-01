import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

final class _Config extends HermesConfigController {
  _Config(this._config);

  final HermesConfig _config;

  @override
  HermesConfig build() => _config;

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  Future<void> waitForSecretsHydration() async {}
}

final class _Chat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_stored-1',
      title: 'Shed lists',
      createdAt: DateTime.utc(2030),
      updatedAt: DateTime.utc(2030),
      metadata: const {'hermesSessionId': 'stored-1'},
    ),
  );
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel(name: 'Hermes');
}

/// A question's answer that goes out as the connection is lost. On this wire it has no
/// reply: only what Hermes still lists as open says that it never came.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final (what, method, open) in [
    ('a form that Hermes still has open is asked again', 'clarify', true),
    ('a password that Hermes still waits for is asked for again', 'sudo', true),
    (
      'a form that Hermes has the answer to is not asked again',
      'clarify',
      false,
    ),
  ]) {
    test('after the connection was lost, $what', () async {
      final gateway = EditGateway(authority: true);
      final rest = StoredTranscript([]);
      final service = desktopGatewayService(gateway, rest);
      final request = {
        'session_id': 'rt-1',
        if (method == 'sudo')
          'command': 'apt update'
        else
          'questions': [
            {'qid': 'q0', 'question': 'Which list?'},
          ],
      };
      var answers = 0;
      bool isOpen() => open && answers < 2;
      var runs = false;
      gateway.handler = (called, params) => called == 'session.resume'
          ? {
              'session_id': 'rt-1',
              'stored_session_id': 'stored-1',
              'running': runs,
              'revision': 5,
              'execution_generation': 2,
              'subscription_id': 'sub-1',
              'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
              'open_requests': [
                if (runs && isOpen())
                  {'id': 'srq-1', 'method': method, 'params': request},
              ],
            }
          : null;
      final app = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesConfigProvider.overrideWith(() => _Config(service.config)),
          activeConversationProvider.overrideWith(_Chat.new),
          selectedModelProvider.overrideWith(_Selected.new),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
        ],
      )..listen(chatMessagesProvider, (_, _) {});
      addTearDown(app.dispose);
      Future<void> aWhile() => pumpEventQueue(times: 200);

      final question = ChatMessage(
        id: 'question',
        role: 'user',
        content: 'Tidy the shed list.',
        timestamp: DateTime.utc(2030),
      );
      final answer = ChatMessage(
        id: 'answer',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
        isStreaming: true,
        metadata: const {'parentId': 'question', 'transport': kHermesTransport},
      );
      app.read(chatMessagesProvider.notifier).setMessages([question, answer]);
      final run = dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: 'answer',
        assistantSeed: answer,
        input: question.content,
        existingMessages: const [],
      );
      await aWhile();
      check(gateway.calls('prompt.submit')).length.equals(1);
      runs = true;
      for (final frame in [
        {
          'method': 'event',
          'params': {
            'type': 'message.start',
            'session_id': 'rt-1',
            'admission_id': 'adm-1',
            'payload': const <String, Object?>{},
          },
        },
        {'id': 'srq-1', 'method': method, 'params': request},
      ]) {
        gateway.incoming.add(jsonEncode({'jsonrpc': '2.0', ...frame}));
      }
      await aWhile();

      HermesPendingDecision? card() =>
          pendingHermesDecisionOf(app.read(chatMessagesProvider).last);
      Future<void> answered() async {
        check(card()?.requestId).equals('srq-1');
        final outcome = await answerHermesDecision(
          app,
          card()!,
          ownerConversationId: 'local:hermes_stored-1',
          value: 'synthetic',
          answers: const {'q0': 'The old one'},
        );
        check(outcome).equals(HermesDecisionAnswerOutcome.answered);
        answers++;
        check(gateway.sent.where((it) => it['id'] == 'srq-1')).length
            .equals(answers);
        check(card()).isNull();
      }

      await answered();
      gateway.incoming.addError(StateError('gone'));
      await aWhile();
      check(app.read(chatMessagesProvider).last.isStreaming).isTrue();
      if (open) {
        await answered();
        await aWhile();
      }
      check(card()).isNull();

      runs = false;
      gateway.finishTurn();
      await run;
      check(app.read(chatMessagesProvider).last.isStreaming).isFalse();
    });
  }
}
