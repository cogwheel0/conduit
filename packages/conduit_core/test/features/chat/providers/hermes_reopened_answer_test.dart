import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _hermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
);

final class _Config extends HermesConfigController {
  @override
  HermesConfig build() => _hermes;

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _Selected extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

final class _Api extends HermesApiService {
  _Api() : super(config: _hermes, dio: Dio());

  late StreamController<HermesRunEvent> turn;

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async => HermesResponseStream(events: turn.stream, sessionId: 'session-1');

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-1';
}

const _asked = 'Is the harbour open?';
const _said = 'Yes, until ten.';

const _toolStarts = HermesToolProgress(toolName: 'look_up', done: false);
const _toolEnds = HermesToolProgress(toolName: 'look_up', done: true);

/// The rows Hermes stores for a question, one tool call and the answer, from
/// row [first]; the last [without] of them not stored yet.
List<Map<String, dynamic>> _rows(
  int first, {
  String said = _said,
  String step = '',
  int without = 0,
}) {
  final rows = <Map<String, dynamic>>[
    {'id': first, 'role': 'user', 'content': _asked},
    {
      'id': first + 1,
      'role': 'assistant',
      'content': step,
      'tool_calls': [
        {
          'id': 'call-$first',
          'function': {'name': 'look_up', 'arguments': '{}'},
        },
      ],
    },
    {
      'id': first + 2,
      'role': 'tool',
      'tool_call_id': 'call-$first',
      'content': 'open',
    },
    {'id': first + 3, 'role': 'assistant', 'content': said},
  ];
  return rows.sublist(0, rows.length - without);
}

HermesPromptStored _receipt(int first) => HermesPromptStored.of(first, {
  'user_row_id': first,
  'row_ids': [for (var row = first; row < first + 4; row++) row],
});

void main() {
  Conversation chat(String session, List<ChatMessage> messages) =>
      markNativeHermesConversation(
        Conversation(
          id: 'local:hermes_$session',
          title: 'Harbour',
          createdAt: DateTime.utc(2026, 12, 27),
          updatedAt: DateTime.utc(2026, 12, 27),
          messages: messages,
          metadata: {'backend': 'hermes', 'hermesSessionId': session},
        ),
      );

  late _Api service;
  late ProviderContainer container;
  late Completer<HermesCapabilities> capabilities;

  setUp(() {
    capabilities = Completer()..complete(const HermesCapabilities());
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    service = _Api();
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_Config.new),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesCapabilitiesProvider.overrideWith((ref) => capabilities.future),
        selectedModelProvider.overrideWith(_Selected.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(PreferencesStore.debugReset);
    container
        .read(activeConversationProvider.notifier)
        .set(chat('session-1', const []));
    container.read(chatMessagesProvider);
  });

  /// Waits, for a bounded number of turns of the event queue.
  Future<void> until(bool Function(ChatMessage answer) reached) async {
    for (var i = 0; i < 200; i++) {
      final last = container.read(chatMessagesProvider).lastOrNull;
      if (last != null && last.role == 'assistant' && reached(last)) return;
      await pumpEventQueue(times: 5);
    }
    fail(
      'the answer did not get there: ${container.read(chatMessagesProvider)}',
    );
  }

  /// Sends the question and tells [events] of its turn; ends it if [ends].
  Future<void> ask(List<HermesRunEvent> events, {bool ends = true}) async {
    service.turn = StreamController<HermesRunEvent>();
    final before = container.read(chatMessagesProvider);
    final number = before.length;
    final answer = ChatMessage(
      id: 'answer-$number',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 12, 27),
      isStreaming: true,
      metadata: const <String, dynamic>{'transport': kHermesTransport},
    );
    container.read(chatMessagesProvider.notifier).setMessages([
      ...before,
      ChatMessage(
        id: 'question-$number',
        role: 'user',
        content: _asked,
        timestamp: DateTime.utc(2026, 12, 27),
      ),
      answer,
    ]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        container,
        assistantMessageId: answer.id,
        assistantSeed: answer,
        input: _asked,
        existingMessages: before,
        responseInput: HermesChatInput.text(_asked),
      ),
    );
    [...events, if (ends) const HermesRunDone()].forEach(service.turn.add);
    await until(
      (answer) => ends
          ? !answer.isStreaming
          : answer.statusHistory.lastOrNull?.done ?? false,
    );
    await pumpEventQueue();
  }

  List<ChatMessage> read(List<Map<String, dynamic>> rows) =>
      hermesMessagesToChatMessages(rows, modelId: 'hermes');

  /// Leaves the chat for another and opens it again on [rows].
  void openAgain(List<Map<String, dynamic>> rows) {
    final active = container.read(activeConversationProvider.notifier);
    active.set(chat('elsewhere', const []));
    active.set(chat('session-1', read(rows)));
  }

  /// What the chat shows: each message's words, and how many tools ran.
  List<String> shown() => [
    for (final message in container.read(chatMessagesProvider))
      '${message.role}: ${message.content} '
          '(${message.statusHistory.where((s) => s.action?.startsWith('hermes_tool_') ?? false).length})',
  ];

  const live = [_toolStarts, _toolEnds, HermesTokenDelta(_said)];
  const once = ['user: $_asked (0)', 'assistant: $_said (1)'];
  const asStored = [
    'user: $_asked (0)',
    'assistant:  (1)',
    'assistant: $_said (0)',
  ];

  for (final (from, receipt) in [
    ('a Hermes that names the turn\'s rows', [_receipt(10)]),
    ('one that names none', const <HermesRunEvent>[]),
  ]) {
    test('a chat opened again shows its last answer and its tool once, from '
        '$from', () async {
      await ask([...live, ...receipt]);
      check(shown()).deepEquals(once);
      openAgain(_rows(10));
      check(shown()).deepEquals(once);
      openAgain(_rows(10));
      check(shown()).deepEquals(asStored);
    });

    test('a chat read again while it is open keeps one row for the tool, from '
        '$from', () async {
      await ask([...live, ...receipt]);
      container
          .read(chatMessagesProvider.notifier)
          .setMessages(
            keepShownHermesMessageIds(
              read(_rows(10)),
              container.read(chatMessagesProvider),
            ),
          );
      check(shown()).deepEquals(once);
    });
  }

  test('a chat opened again while its answer is written has one answer, which '
      'goes on', () async {
    await ask(const [_toolStarts, _toolEnds], ends: false);
    openAgain(_rows(10, without: 1));
    check(shown()).deepEquals(['user: $_asked (0)', 'assistant:  (1)']);
    // Its row is not there yet: the last one is a step's.
    check(hermesChatMessageRowId(container.read(chatMessagesProvider).last))
        .isNull();

    service.turn
      ..add(const HermesTokenDelta(_said))
      ..add(_receipt(10))
      ..add(const HermesRunDone());
    await pumpEventQueue();
    check(shown()).deepEquals(once);
    openAgain(_rows(10));
    check(shown()).deepEquals(once);
  });

  test(
    'an answer that ended while another chat was open is there once',
    () async {
      await ask(const [_toolStarts, _toolEnds], ends: false);
      container
          .read(activeConversationProvider.notifier)
          .set(chat('elsewhere', const []));
      service.turn
        ..add(const HermesTokenDelta(_said))
        ..add(_receipt(10))
        ..add(const HermesRunDone());
      await pumpEventQueue();
      openAgain(_rows(10));
      check(shown()).deepEquals(once);
    },
  );

  // Asked again before Hermes stored it: what it holds is the turn before.
  test('a second answer to the same question never takes the place of the '
      'first', () async {
    await ask(live);
    await ask(const [HermesTokenDelta('No.')]);
    openAgain(_rows(10));
    check(shown()).deepEquals([...asStored, 'assistant: No. (0)']);
    openAgain(_rows(10));
    openAgain(_rows(10));
    check(shown()).deepEquals(asStored);

    // In the same words, too.
    await ask(live);
    openAgain(_rows(10));
    check(shown()).deepEquals([...asStored, once.last]);
    openAgain(_rows(10));

    await ask(const [_toolStarts, _toolEnds], ends: false);
    openAgain(_rows(10));
    check(shown()).deepEquals([...asStored, 'assistant:  (1)']);
  });

  test('an answer Hermes has not stored yet stays', () async {
    await ask([...live, _receipt(10)]);
    openAgain(const []);
    check(shown()).deepEquals(['assistant: $_said (1)']);
  });

  // Asked twice, answered twice in the same words, or said twice in one
  // answer: Hermes holds both, and so does the chat.
  for (final receipts in [true, false]) {
    test('the same answer twice stays twice, '
        '${receipts ? 'with' : 'without'} receipts', () async {
      await ask([...live, if (receipts) _receipt(10)]);
      await ask([...live, if (receipts) _receipt(14)]);
      openAgain([..._rows(10), ..._rows(14)]);
      check(shown().where((row) => row.contains(_said))).length.equals(2);
      check(shown().where((row) => row.startsWith('user'))).length.equals(2);
      openAgain([..._rows(10), ..._rows(14)]);
      check(shown()).deepEquals([...asStored, ...asStored]);
    });
  }

  test('a sentence an answer says twice stays twice', () async {
    await ask([
      const HermesTokenDelta('$_said\n\n'),
      _toolStarts,
      _toolEnds,
      const HermesTokenDelta(_said),
      _receipt(10),
    ]);
    openAgain(_rows(10, step: _said));
    check(shown())
        .deepEquals(['user: $_asked (0)', 'assistant: $_said\n\n$_said (1)']);
  });

  for (final (names, receipt) in [
    ('that names the rows', [_receipt(10)]),
    ('that names none', const <HermesRunEvent>[]),
  ]) {
    for (final (what, came, step, stored) in [
      ('a step before the tool', _said, 'Let me look.', _said),
      ('the end of a cut off answer', 'Yes, until', '', _said),
    ]) {
      test('where the rows of a Hermes $names say more, they are shown: '
          '$what', () async {
        await ask([_toolStarts, _toolEnds, HermesTokenDelta(came), ...receipt]);
        openAgain(_rows(10, step: step, said: stored));
        check(shown()).deepEquals([
          'user: $_asked (0)',
          'assistant: $step (1)',
          'assistant: $stored (0)',
        ]);
      });
    }

    test('a picture in the rows of a Hermes $names stays', () async {
      await ask([...live, ...receipt]);
      final rows = _rows(10);
      rows.last['content'] = [
        {'type': 'text', 'text': _said},
        {
          'type': 'image_url',
          'image_url': {'url': 'data:image/png;base64,aGFyYm91cg=='},
        },
      ];
      openAgain(rows);
      check(shown()).deepEquals(asStored);
      check(container.read(chatMessagesProvider).last.files)
          .isNotNull()
          .length
          .equals(1);
    });
  }

  // The first answer holds the words of the second, which is not stored yet.
  test('a short answer is not taken for a longer one to the same question '
      'before it', () async {
    await ask(live);
    await ask(const [HermesTokenDelta('Yes')]);
    openAgain(_rows(10));
    check(shown()).deepEquals([...asStored, 'assistant: Yes (0)']);
  });

  test('a question sent as another chat is opened is still known as the '
      "answer's", () async {
    await ask([...live, _receipt(10)]);
    openAgain(_rows(10));
    // A chat that went on over the Responses API asks for this as it sends.
    capabilities = Completer();
    container.invalidate(hermesCapabilitiesProvider);
    service.turn = StreamController<HermesRunEvent>();
    final sending = sendMessageWithContainer(container, _asked, null);
    await pumpEventQueue();
    check(service.turn.hasListener).isFalse();
    container
        .read(activeConversationProvider.notifier)
        .set(chat('elsewhere', const []));
    capabilities.complete(const HermesCapabilities());
    [...live, const HermesRunDone()].forEach(service.turn.add);
    await sending;
    await pumpEventQueue();

    openAgain([..._rows(10), ..._rows(14)]);
    check(shown().where((row) => row.contains(_said))).length.equals(2);
  });
}
