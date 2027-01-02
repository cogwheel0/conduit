import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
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
      title: 'Lists',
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

/// A Stop on a connection that stays open and answers nothing of it.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final (what, tells, known) in <(String, Map<String, Object?>?, int?)>[
    ('nothing else is heard', null, 7),
    (
      'the answer is heard to its end',
      {'text': 'The whole list.', 'status': 'complete', 'outcome': 'settled'},
      2,
    ),
    (
      'the turn is heard to be cut short',
      {'text': 'The wh', 'status': 'interrupted', 'outcome': 'cancelled'},
      null,
    ),
  ]) {
    test('where $what, ${known == null ? 'the Stop counts as heard' : 'it is not '
              'known after $known seconds whether the turn stops'}', () {
      fakeAsync((async) {
        final gateway = EditGateway(authority: true);
        final service = desktopGatewayService(gateway, StoredTranscript([]));
        final cancel = CancelToken();
        HermesResponseStream? response;
        unawaited(
          service
              .streamDesktopResponse(
                HermesChatInput.text('Write the list'),
                sessionId: 'stored-1',
                options: const HermesDesktopSessionOptions(),
                cancelToken: cancel,
              )
              .then((it) => response = it),
        );
        async.elapse(const Duration(seconds: 1));
        response!.events.listen((_) {});
        var unsure = false;
        unawaited(hermesStopUnheard(cancel).then((_) => unsure = true));
        final held = gateway.holds['prompt.cancel'] = Completer<void>();

        cancel.cancel(kHermesTurnStopped);
        async.elapse(const Duration(seconds: 2));
        check(gateway.calls('prompt.cancel')).length.equals(1);
        check(unsure).isFalse();
        if (tells != null) {
          gateway.incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'event',
              'params': {
                'type': 'message.complete',
                'session_id': 'rt-1',
                'admission_id': 'adm-1',
                'payload': tells,
              },
            }),
          );
          async.flushMicrotasks();
        }
        async.elapse(Duration(seconds: (known ?? 2) - 2));
        async.flushMicrotasks();
        check(unsure).equals(known != null);

        async.elapse(const Duration(minutes: 2));
        check(unsure).equals(known != null);
        held.complete();
        async.flushMicrotasks();
      });
    });
  }

  for (final (what, happens, known) in <(String, void Function(EditGateway)?, bool)>[
    ('stays without an answer', null, true),
    (
      'is lost with the connection, and so is asking for it',
      (it) {
        it.rest!.isGone = it.isGone = true;
        it.incoming.addError(StateError('gone'));
      },
      true,
    ),
    (
      'is refused',
      (it) => it.incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': it.sent.lastWhere((f) => f['method'] == 'prompt.submit')['id'],
          'error': {'code': 4009, 'message': 'session busy'},
        }),
      ),
      false,
    ),
  ]) {
    test('stopped while its send $what, a turn ${known ? 'may go on after seven '
              'seconds' : 'is known not to run'}', () {
      fakeAsync((async) {
        final gateway = EditGateway(authority: true)..holdSubmit = Completer();
        final service = desktopGatewayService(gateway, StoredTranscript([]));
        final cancel = CancelToken();
        var unsure = false;
        unawaited(hermesStopUnheard(cancel).then((_) => unsure = true));
        unawaited(
          service
              .streamDesktopResponse(
                HermesChatInput.text('Write the list'),
                sessionId: 'stored-1',
                options: const HermesDesktopSessionOptions(),
                cancelToken: cancel,
              )
              .then((it) => it.events.listen((_) {}))
              .then<void>((_) {}, onError: (_) {}),
        );
        async.elapse(const Duration(seconds: 1));
        check(gateway.calls('prompt.submit')).length.equals(1);

        cancel.cancel(kHermesTurnStopped);
        async.elapse(const Duration(seconds: 1));
        happens?.call(gateway);
        async.elapse(const Duration(seconds: 5));
        check(unsure).isFalse();
        async.elapse(const Duration(seconds: 1));
        check(unsure).equals(known);
        async.elapse(const Duration(minutes: 3));
        check(unsure).equals(known);
      });
    });
  }

  test('a Stop that went out before the send was answered says nothing of the turn, '
      'though it is answered after it', () {
    fakeAsync((async) {
      final gateway = EditGateway()..holdSubmit = Completer();
      final service = desktopGatewayService(gateway, StoredTranscript([]));
      final cancel = CancelToken();
      var unsure = false;
      unawaited(hermesStopUnheard(cancel).then((_) => unsure = true));
      unawaited(
        service
            .streamDesktopResponse(
              HermesChatInput.text('Write the list'),
              sessionId: 'stored-1',
              options: const HermesDesktopSessionOptions(),
              cancelToken: cancel,
            )
            .then((it) => it.events.listen((_) {}))
            .then<void>((_) {}, onError: (_) {}),
      );
      async.elapse(const Duration(seconds: 1));
      final early = gateway.holds['session.interrupt'] = Completer();
      cancel.cancel(kHermesTurnStopped);
      async.elapse(const Duration(seconds: 1));
      check(gateway.calls('session.interrupt')).length.equals(1);

      // The one that goes out once the turn is known stays without an answer.
      gateway.holds['session.interrupt'] = Completer();
      gateway.holdSubmit!.complete();
      async.elapse(const Duration(seconds: 1));
      check(gateway.calls('session.interrupt')).length.equals(2);
      early.complete();
      async.elapse(const Duration(seconds: 4));
      check(unsure).isFalse();
      async.elapse(const Duration(seconds: 1));
      check(unsure).isTrue();
      async.elapse(const Duration(minutes: 3));
    });
  });

  for (final (what, second, told) in [
    ('the next one stops the turn', 'taken', false),
    ('the next one is refused too', 'refused', true),
    ('the send is never answered, which seven seconds tell', null, true),
  ]) {
    test('a Stop refused before the send was answered says nothing of the turn: '
        '$what', () {
      fakeAsync((async) {
        final gateway = EditGateway()..holdSubmit = Completer();
        void answers(bool takes) {
          final id = gateway.sent.lastWhere(
            (f) => f['method'] == 'session.interrupt',
          )['id'];
          gateway.incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              if (takes)
                'result': {'status': 'interrupted'}
              else
                'error': {'code': 4010, 'message': 'no turn is running'},
            }),
          );
        }

        final service = desktopGatewayService(gateway, StoredTranscript([]));
        final cancel = CancelToken();
        var unsure = false;
        unawaited(hermesStopUnheard(cancel).then((_) => unsure = true));
        unawaited(
          service
              .streamDesktopResponse(
                HermesChatInput.text('Write the list'),
                sessionId: 'stored-1',
                options: const HermesDesktopSessionOptions(),
                cancelToken: cancel,
              )
              .then((it) => it.events.listen((_) {}))
              .then<void>((_) {}, onError: (_) {}),
        );
        async.elapse(const Duration(seconds: 1));
        gateway.holds['session.interrupt'] = Completer();
        cancel.cancel(kHermesTurnStopped);
        async.elapse(const Duration(seconds: 1));
        check(gateway.calls('session.interrupt')).length.equals(1);
        answers(false);
        async.elapse(const Duration(seconds: 1));
        check(unsure).isFalse();

        if (second != null) {
          gateway.holdSubmit!.complete();
          async.elapse(const Duration(seconds: 1));
          check(gateway.calls('session.interrupt')).length.equals(2);
          check(unsure).isFalse();
          answers(second == 'taken');
          async.flushMicrotasks();
          check(unsure).equals(told);
        } else {
          async.elapse(const Duration(seconds: 4));
          check(unsure).isFalse();
          async.elapse(const Duration(seconds: 1));
          check(unsure).isTrue();
        }
        async.elapse(const Duration(minutes: 3));
        check(unsure).equals(told);
      });
    });
  }

  test('an answer stopped while its send is still out says in the chat that Hermes '
      'may have it', () {
    fakeAsync((async) {
      final gateway = EditGateway(authority: true)..holdSubmit = Completer();
      final service = desktopGatewayService(gateway, StoredTranscript([]));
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
      final answer = ChatMessage(
        id: 'answer',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
        isStreaming: true,
        metadata: const {'parentId': 'question', 'transport': kHermesTransport},
      );
      app.read(chatMessagesProvider.notifier).setMessages([
        ChatMessage(
          id: 'question',
          role: 'user',
          content: 'Write the list',
          timestamp: DateTime.utc(2030),
        ),
        answer,
      ]);
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: 'answer',
        assistantSeed: answer,
        input: 'Write the list',
        existingMessages: const [],
      ).ignore();
      async.elapse(const Duration(seconds: 1));
      check(gateway.calls('prompt.submit')).length.equals(1);
      ChatMessage last() => app.read(chatMessagesProvider).last;

      app.read(stopGenerationSettledProvider)().ignore();
      async.elapse(const Duration(seconds: 6));
      check(last().isStreaming).isFalse();
      check(last().error).isNull();
      async.elapse(const Duration(seconds: 2));
      check(last().error?.turnMayHaveRun).equals(true);
      app.dispose();
      async.elapse(const Duration(minutes: 3));
    });
  });
}
