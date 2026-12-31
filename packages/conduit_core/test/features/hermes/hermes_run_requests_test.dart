import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

const _config = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'test-key',
  sessionKey: 'test-session-key',
);

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _config;

  @override
  Future<String> ensureSessionKey() async => 'test-session-key';
}

final class _OpenConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _DatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Account extends Notifier<Object> {
  @override
  Object build() => Object();

  void end() => state = Object();
}

/// A Hermes that is still accepting the run.
final class _Accepting extends HermesApiService {
  _Accepting() : super(config: _config, dio: Dio());

  final asked = Completer<CancelToken>();
  final named = Completer<String>();
  final stopped = <String>[];

  /// It names the run also where the request was cut, as an answer that had come
  /// just before does.
  bool namesAnyway = false;

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) {
    asked.complete(cancelToken!);
    return Future.any([
      named.future,
      if (!namesAnyway) cancelToken.whenCancel.then((error) => throw error),
    ]);
  }

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      stopped.add(runId);
}

final _account = NotifierProvider<_Account, Object>(_Account.new);

ChatMessage _answer(String id, {String content = '', bool streams = false}) =>
    ChatMessage(
      id: id,
      role: 'assistant',
      content: content,
      timestamp: DateTime.utc(2026),
      isStreaming: streams,
      metadata: const {'transport': kHermesTransport},
    );

void _open(ProviderContainer container, String chatId, ChatMessage answer) {
  container
      .read(activeConversationProvider.notifier)
      .set(
        withChatStorageProvenance(
          Conversation(
            id: chatId,
            title: 'Garden plan',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            messages: [answer],
          ),
          ChatStorageKind.openWebUi,
        ),
      );
  container.read(chatMessagesProvider.notifier).setMessages([answer]);
}

/// A chat of an account whose answer Hermes is just accepting.
Future<
  ({ProviderContainer container, CancelToken request, Future<void> answering})
>
_accepting(_Accepting hermes) async {
  final database = AppDatabase(NativeDatabase.memory());
  final container = ProviderContainer(
    overrides: [
      openWebUiDatabaseAccessProvider.overrideWith(_DatabaseAccess.new),
      appDatabaseProvider.overrideWithValue(database),
      activeConversationProvider.overrideWith(_OpenConversation.new),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
      openWebUiAuthSessionEpochProvider.overrideWith(
        (ref) => ref.watch(_account),
      ),
      hermesConfigProvider.overrideWith(_Config.new),
      hermesApiServiceProvider.overrideWithValue(hermes),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await database.close();
  });
  _open(container, 'chat-a', _answer('answer-a', streams: true));
  final answering = dispatchHermesRunFromChatForTest(
    container,
    assistantMessageId: 'answer-a',
    input: 'When do I sow beans?',
    existingMessages: [
      _answer('earlier').copyWith(metadata: {'hermesSessionId': 'session-a'}),
    ],
  );
  return (
    container: container,
    request: await hermes.asked.future,
    answering: answering,
  );
}

Future<void> _stop(ProviderContainer container) async {
  await container.read(stopGenerationSettledProvider)();
  check(
    container.read(chatMessagesProvider).single.isStreaming,
    because: 'the page is done at once',
  ).isFalse();
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('a Stop waits for the name of the run it stops', () async {
    final hermes = _Accepting();
    final chat = await _accepting(hermes);

    await _stop(chat.container);
    check(chat.request.isCancelled).isFalse();

    hermes.named.complete('run-a');
    await chat.answering;
    check(hermes.stopped).deepEquals(['run-a']);
  });

  fakeTimeTest('a Stop waits no longer than telling Hermes may take', () async {
    final hermes = _Accepting();
    final registry = HermesRunRegistry();
    final answering = dispatchHermesRun(
      service: hermes,
      registry: registry,
      assistantMessageId: 'answer-a',
      input: 'When do I sow beans?',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
      remoteStopTimeout: const Duration(seconds: 5),
    );
    final request = await hermes.asked.future;
    unawaited(registry.cancelMessage('answer-a'));

    await Future<void>.delayed(const Duration(milliseconds: 4900));
    check(request.isCancelled).isFalse();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    check(request.isCancelled).isTrue();
    await answering;
  });

  final endings = <String, void Function(ProviderContainer)>{
    'the end of the account\'s session': (container) =>
        container.read(_account.notifier).end(),
    'the end of the connection': (container) => unawaited(
      container.read(hermesConfigProvider.notifier).setEnabled(false),
    ),
  };
  for (final MapEntry(key: what, value: end) in endings.entries) {
    for (final afterStop in [false, true]) {
      final when = afterStop ? ', also after a Stop' : '';
      test('$what cuts the request for a run at once$when', () async {
        final hermes = _Accepting();
        final chat = await _accepting(hermes);
        if (afterStop) await _stop(chat.container);

        end(chat.container);
        await Future<void>.delayed(Duration.zero);

        check(chat.request.isCancelled).isTrue();
        await chat.answering;
        check(hermes.stopped).isEmpty();
      });
    }
  }

  test('a run named after its account was left is stopped, and nothing of it '
      'reaches the next account\'s chat', () async {
    final hermes = _Accepting()..namesAnyway = true;
    final chat = await _accepting(hermes);
    await _stop(chat.container);
    chat.container.read(_account.notifier).end();
    // The same ids as the chat before, as a copied store has.
    final next = _answer('answer-a', content: 'In May.');
    _open(chat.container, 'chat-a', next);

    hermes.named.complete('run-a');
    await chat.answering;

    check(hermes.stopped).deepEquals(['run-a']);
    check(chat.container.read(chatMessagesProvider)).deepEquals([next]);
  });
}
