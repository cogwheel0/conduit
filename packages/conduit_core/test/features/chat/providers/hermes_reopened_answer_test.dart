import 'dart:async';
import 'dart:math';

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
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesModelSwitchKeptKey;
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
  int? newestRow;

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
  }) async => HermesResponseStream(
    events: turn.stream,
    sessionId: 'session-1',
    newestRowBefore: Future.value(newestRow),
  );

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-1';
}

const _asked = 'Is the harbour open?';
const _said = 'Yes, until ten.';

// An end need not say what the start said.
const _toolStarts = HermesToolProgress(
  toolName: 'look_up',
  arguments: '{"place":"pier"}',
  done: false,
);
const _toolEnds = HermesToolProgress(
  toolName: 'look_up',
  arguments: '{"place":"pier"}',
  done: true,
);
const _toolEndsBare = HermesToolProgress(toolName: 'look_up', done: true);

/// The rows Hermes stores for a question, one tool call and the answer, from
/// row [first]; the last [without] of them not stored yet.
List<Map<String, dynamic>> _rows(
  int first, {
  String said = _said,
  String step = '',
  String tool = 'look_up',
  String place = 'pier',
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
          'function': {'name': tool, 'arguments': '{"place": "$place"}'},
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

  /// The app anew, with the chat open.
  void openApp({int? keepsBytes}) {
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
        if (keepsBytes != null)
          hermesProjectionRetentionLimitsProvider.overrideWithValue((
            maxProjections: 32,
            maxBytes: keepsBytes,
          )),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(activeConversationProvider.notifier)
        .set(chat('session-1', const []));
    container.read(chatMessagesProvider);
  }

  setUp(() {
    openApp();
    addTearDown(PreferencesStore.debugReset);
  });

  Future<void> untilAnswer(bool Function(ChatMessage answer) reached) {
    final there = Completer<void>();
    final watch = container.listen(chatMessagesProvider, (_, messages) {
      final last = messages.lastOrNull;
      if (last?.role == 'assistant' && reached(last!) && !there.isCompleted) {
        there.complete();
      }
    }, fireImmediately: true);
    return there.future.whenComplete(watch.close);
  }

  Future<void> answerEnds() => untilAnswer((answer) => !answer.isStreaming);
  Future<void> toolIs({required bool done}) =>
      untilAnswer((answer) => answer.statusHistory.lastOrNull?.done == done);

  /// Sends the question and tells [events] of its turn; ends it if [ends].
  Future<void> ask(
    List<HermesRunEvent> events, {
    bool ends = true,
    String question = _asked,
    List<Map<String, dynamic>>? files,
  }) async {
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
        content: question,
        files: files,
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
    final reached = ends
        ? answerEnds()
        : toolIs(done: events.whereType<HermesToolProgress>().last.done);
    [...events, if (ends) const HermesRunDone()].forEach(service.turn.add);
    await reached;
    await pumpEventQueue();
  }

  List<ChatMessage> read(List<Map<String, dynamic>> rows) =>
      hermesMessagesToChatMessages(rows, modelId: 'hermes');

  /// Leaves the chat for another and opens it again on [messages].
  void openAgainOn(List<ChatMessage> messages) {
    final active = container.read(activeConversationProvider.notifier);
    active.set(chat('elsewhere', const []));
    active.set(chat('session-1', messages));
  }

  void openAgain(List<Map<String, dynamic>> rows) => openAgainOn(read(rows));

  /// What the chat shows: each message's words, and how many tools ran.
  List<String> shown() => [
    for (final message in container.read(chatMessagesProvider))
      '${message.role}: ${message.content} '
          '(${message.statusHistory.where((s) => s.action?.startsWith('hermes_tool_') ?? false).length})',
  ];

  /// What each tool shown says of itself.
  List<List<String?>> details() => [
    for (final message in container.read(chatMessagesProvider))
      for (final status in message.statusHistory)
        if (status.action?.startsWith('hermes_tool_') ?? false)
          [for (final item in status.items) item.snippet],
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
      for (var again = 0; again < 2; again++) {
        openAgain(_rows(10));
        check(shown()).deepEquals(asStored);
      }
    });

    test('a chat read again while it is open has the tool once, from '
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
      check(shown()).deepEquals(asStored);
      check(container.read(chatMessagesProvider).last.id).equals('answer-0');
    });
  }

  test('a thought stays before its words when the end corrects them', () async {
    await ask(const [
      HermesTokenDelta('I look it up.'),
      HermesReasoningDelta('The gate shuts early.'),
      HermesTokenDelta('Open until ten.'),
      HermesFinalOutput('I look it up at the pier.\n\nOpen until ten.'),
    ]);
    final answer = container.read(chatMessagesProvider).last;
    check(answer.content)
        .equals('I look it up at the pier.\n\nOpen until ten.');
    final thought = hermesThoughtsOf(answer.metadata).single;
    check(thought.text).equals('The gate shuts early.');
    check(answer.content.substring(thought.at)).equals('Open until ten.');
  });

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
    check(shown()).deepEquals(asStored);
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
      check(shown()).deepEquals(asStored);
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

  test('a sentence an answer says twice stays twice, also where it came here '
      'once', () async {
    for (final came in ['$_said\n\n', '']) {
      await ask([
        HermesTokenDelta(came),
        _toolStarts,
        _toolEnds,
        const HermesTokenDelta(_said),
        _receipt(10),
      ]);
      openAgain(_rows(10, step: _said));
      check(shown()).deepEquals([
        'user: $_asked (0)',
        'assistant: $_said (1)',
        'assistant: $_said (0)',
      ]);
      container.read(chatMessagesProvider.notifier).setMessages(const []);
    }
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

  // Without a receipt, its place is what tells a turn, never the words alone.
  test('the same question answered the same twice, one of them stored: both '
      'answers stay', () async {
    for (final stored in [1, 2]) {
      for (var turn = 0; turn < stored + 1; turn++) {
        await ask(live);
      }
      openAgain([
        for (var turn = 0; turn < stored; turn++) ..._rows(10 + 4 * turn),
      ]);
      check(shown().where((row) => row.contains(_said))).length
          .equals(stored + 1);
      openApp();
    }
  });

  test('an answer without words is found by its place, and its tool is there '
      'once', () async {
    await ask(const [_toolStarts, _toolEnds]);
    openAgain(_rows(10, step: 'Let me look.', without: 1));
    check(shown())
        .deepEquals(['user: $_asked (0)', 'assistant: Let me look. (1)']);
  });

  test('an answer stored in part is there at every return, until it is stored '
      'whole', () async {
    await ask(live);
    for (var again = 0; again < 3; again++) {
      openAgain(_rows(10, without: 1));
      check(shown()).deepEquals(once);
    }
    openAgain(_rows(10));
    check(shown()).deepEquals(asStored);
  });

  for (final ends in [true, false]) {
    test("a stored tool's result is there, in an answer "
        '${ends ? 'that ended' : 'still written'}', () async {
      await ask([
        _toolStarts,
        _toolEnds,
        if (ends) const HermesTokenDelta(_said),
      ], ends: ends);
      openAgain(_rows(10, without: 1));
      check(details()).deepEquals([
        ['{"place":"pier"}', 'open'],
      ]);
      check(container.read(chatMessagesProvider)).length.equals(2);
    });
  }

  test('a step Hermes stored that did not come here stays before an answer '
      'still written, and what did come is there once', () async {
    await ask(const [
      HermesTokenDelta('Let me look.'),
      _toolStarts,
      _toolEnds,
    ], ends: false);
    final rows = [
      ..._rows(10, step: 'Let me look.', without: 1),
      ..._rows(12, step: 'And the tide.', without: 1).skip(1),
    ];
    for (var again = 0; again < 2; again++) {
      openAgain(rows);
      check(shown()).deepEquals([
        'user: $_asked (0)',
        'assistant: And the tide. (1)',
        'assistant: Let me look. (1)',
      ]);
    }
    service.turn
      ..add(const HermesTokenDelta(_said))
      ..add(const HermesRunDone());
    await answerEnds();
    openAgain([
      ...rows,
      {'id': 15, 'role': 'assistant', 'content': _said},
    ]);
    check(shown()).deepEquals([
      'user: $_asked (0)',
      'assistant: Let me look. (1)',
      'assistant: And the tide. (1)',
      'assistant: $_said (0)',
    ]);
  });

  test('another picture than the stored one takes nothing away', () async {
    Map<String, dynamic> picture(String name) => {
      'type': 'image_url',
      'image_url': {'url': 'https://hermes.example/$name.png'},
    };
    await ask([...live, _receipt(10)]);
    final rows = _rows(10)
      ..last['content'] = [
        {'type': 'text', 'text': _said},
        picture('harbour'),
      ];
    openAgain(rows);
    check(container.read(chatMessagesProvider).last.files!.map((f) => f['url']))
        .deepEquals(['https://hermes.example/harbour.png']);
  });

  test('what only came here is on the stored answer: a note, and no failure of '
      'the stream where Hermes has more', () async {
    await ask([
      const HermesTokenDelta('Yes, until'),
      _receipt(10),
      const HermesRunError('The line was cut.'),
    ]);
    final kept = container.read(chatMessagesProvider).last;
    check(kept.error).isNotNull();
    openAgain(_rows(10));
    check(container.read(chatMessagesProvider).last)
      ..has((it) => it.content, 'content').equals(_said)
      ..has((it) => it.id, 'id').equals(kept.id)
      ..has((it) => it.error, 'error').isNull();
  });

  test('an answer whose end was not heard stays beside the one another client '
      'got to the same question just before', () async {
    service.newestRow = 13;
    await ask([
      _toolStarts,
      _toolEnds,
      const HermesTokenDelta('Yes, ten.'),
      const HermesRunError('Gone.', code: AnswerErrorCode.hermesUnsure),
    ]);
    openAgain(_rows(10));
    check(container.read(chatMessagesProvider).last)
      ..has((it) => it.content, 'content').equals('Yes, ten.')
      ..has((it) => it.error, 'error').isNotNull();
    openAgain([..._rows(10), ..._rows(14)]);
    check(shown()).deepEquals([...asStored, ...asStored]);
  });

  for (final reopened in [true, false]) {
    test('with nothing shown yet and two turns that asked the same, the note '
        'stays, ${reopened ? 'opened again' : 'read again'}', () async {
      await ask([
        const HermesRunError('Gone.', code: AnswerErrorCode.hermesUnsure),
      ]);
      final rows = [
        {'id': 10, 'role': 'user', 'content': _asked},
        {'id': 11, 'role': 'assistant', 'content': 'Closed since noon.'},
        {'id': 12, 'role': 'user', 'content': _asked},
        {'id': 13, 'role': 'assistant', 'content': _said},
      ];
      reopened
          ? openAgain(rows)
          : container
                .read(chatMessagesProvider.notifier)
                .setMessages(
                  keepShownHermesMessageIds(
                    read(rows),
                    container.read(chatMessagesProvider),
                  ),
                );
      final messages = container.read(chatMessagesProvider);
      check([for (final message in messages) message.content])
          .containsEqualInOrder(['Closed since noon.', _said]);
      check(messages.where((message) => message.error != null))
          .length
          .equals(1);
      check(messages.map((message) => message.id).toSet())
          .length
          .equals(messages.length);
    });
  }

  for (final reopened in [true, false]) {
    test('an answer with a hole whose end was not heard is shown until Hermes '
        'has all of it, and not beside that, '
        '${reopened ? 'opened again' : 'read again'}', () async {
      void readRows(List<Map<String, dynamic>> rows) => reopened
          ? openAgain(rows)
          : container
                .read(chatMessagesProvider.notifier)
                .setMessages(
                  keepShownHermesMessageIds(
                    read(rows),
                    container.read(chatMessagesProvider),
                  ),
                );
      await ask([...live, _receipt(10)]);
      service.newestRow = 13;
      await ask([
        _toolStarts,
        _toolEnds,
        const HermesTokenDelta('Yes, ten.'),
        const HermesRunError('Gone.', code: AnswerErrorCode.hermesUnsure),
      ]);
      check(container.read(chatMessagesProvider).last.error).isNotNull();

      readRows([..._rows(10), ..._rows(14, without: 1)]);
      final there = container.read(chatMessagesProvider).last;
      check(there.content).equals('Yes, ten.');
      check(there.error).isNotNull();

      readRows([..._rows(10), ..._rows(14)]);
      check(shown()).deepEquals([...asStored, ...asStored]);
      check(container.read(chatMessagesProvider).last.error).isNull();
    });
  }

  test('an answer on screen gets back what it cost, and is kept until it is '
      'stored', () async {
    await ask([
      ...live,
      const HermesTurnUsage(inputTokens: 7, outputTokens: 3),
    ]);
    final messages = container.read(chatMessagesProvider);
    final answer = messages.last;
    check(answer.usage).isNotNull();
    container.read(chatMessagesProvider.notifier).setMessages([
      messages.first,
      answer.copyWith(usage: null),
    ]);
    check(container.read(chatMessagesProvider).last.usage)
        .isNotNull()
        .deepEquals(answer.usage!);
    openAgain(const []);
    check(shown()).deepEquals([once.last]);
  });

  test('a password or key hidden while a tool ran stays hidden once it is '
      'stored', () async {
    for (final receipt in [true, false]) {
      openApp();
      const call = '{"command":"tide --password=heron-7","secret":"heron-8"}';
      const result = '{"token": "Bearer heron-9", "tide": "low"}';
      await ask([
        for (final done in [false, true])
          HermesToolProgress(
            toolName: 'look_up',
            arguments: call,
            result: done ? result : null,
            done: done,
          ),
        const HermesTokenDelta(_said),
        if (receipt) _receipt(10),
      ]);
      check('${details()}').not((it) => it.contains('heron'));
      final rows = _rows(10);
      ((rows[1]['tool_calls'] as List).single as Map)['function'] = {
        'name': 'look_up',
        'arguments': call.replaceAll(':"', ': "'),
      };
      rows[2]['content'] = result;
      for (var again = 0; again < 2; again++) {
        openAgain(rows);
        check(shown()).deepEquals(asStored);
        check('${details()}')
          ..not((it) => it.contains('heron'))
          ..contains('[REDACTED]')
          ..contains('low');
      }
    }
  });

  test('a question never sent does not count towards the place of one that '
      'was', () async {
    final said = ChatMessage(
      id: 'unsent',
      role: 'user',
      content: _asked,
      timestamp: DateTime.utc(2026, 12, 27),
    );
    container.read(chatMessagesProvider.notifier).setMessages([
      said,
      said.copyWith(
        id: 'note',
        role: 'assistant',
        content: 'The model stays.',
        metadata: const {kHermesModelSwitchKeptKey: true},
      ),
    ]);
    await ask(live);
    openAgain(_rows(10));
    check(shown()).deepEquals(asStored);
  });

  test('a long answer opened on the page of its last steps has each step once '
      'when the page before is loaded', () async {
    for (final without in [0, 1]) {
      openApp();
      await ask([
        for (final place in ['pier', 'harbour']) ...[
          HermesTokenDelta('To the $place. '),
          for (final done in [false, true])
            HermesToolProgress(
              toolName: 'look_up',
              arguments: '{"place":"$place"}',
              done: done,
            ),
        ],
        const HermesTokenDelta(_said),
        HermesPromptStored.of(10, const {
          'user_row_id': 10,
          'row_ids': [10, 11, 12, 13, 14, 15],
        }),
      ]);
      final rows = [
        ..._rows(10, step: 'To the pier.').take(3),
        ..._rows(12, step: 'To the harbour.', place: 'harbour').sublist(1, 3),
        {'id': 15, 'role': 'assistant', 'content': _said},
      ];
      final whole = read(rows.sublist(0, rows.length - without));
      final page = [
        for (final message in whole)
          if ((hermesChatMessageRowId(message) ?? 0) > 12) message,
      ];
      openAgainOn(page);
      container.read(chatMessagesProvider.notifier).setMessages([
        for (final message in whole)
          if ((hermesChatMessageRowId(message) ?? 0) <= 12) message,
        ...container.read(chatMessagesProvider),
      ]);
      final all = container
          .read(chatMessagesProvider)
          .map((message) => message.content)
          .join(' ');
      for (final words in ['To the pier.', 'To the harbour.', _said]) {
        check(
          because: 'without $without: ${shown()}',
          words.allMatches(all),
        ).length.equals(1);
      }
      check(details()).length.equals(2);
    }
  });

  test('a question kept to find its answer counts towards what is kept, but '
      'for its pictures, which are not kept', () async {
    openApp(keepsBytes: 64 * 1024);
    await ask(live, question: 'x' * 100 * 1024);
    openAgain(const []);
    check(shown()).isEmpty();

    openApp(keepsBytes: 64 * 1024);
    await ask(
      live,
      files: [
        {
          'type': 'image',
          'name': 'harbour.png',
          'url': 'data:image/png;base64,${'A' * 200 * 1024}',
        },
      ],
    );
    openAgain(const []);
    check(shown()).deepEquals([once.last]);
  });

  // The table: each turn is there once whatever Hermes named, stored or was
  // still writing, and all it stored is there.
  for (final receipt in [true, false]) {
    for (final turns in [1, 2]) {
      for (final state in ['finished', 'running', 'stopped']) {
        for (final has in ['text', 'tools only', 'a picture']) {
          if (receipt && state == 'running') continue;
          test('${receipt ? 'a receipt' : 'no receipt'}, asked $turns times, '
              '$state, $has: once, whatever is stored', () async {
            final said = has == 'tools only'
                ? ''
                : state == 'stopped'
                ? 'Yes,'
                : _said;
            List<Map<String, dynamic>> stored(int turn) {
              final last = turn == turns - 1;
              final rows = _rows(
                10 + 4 * turn,
                said: last ? said : _said,
                step: 'Let me look.',
                without: last && (said.isEmpty || state == 'running') ? 1 : 0,
              );
              if (has == 'a picture' && last && state != 'running') {
                rows.last['content'] = [
                  {'type': 'text', 'text': said},
                  {
                    'type': 'image_url',
                    'image_url': {'url': 'https://hermes.example/a.png'},
                  },
                ];
              }
              return rows;
            }

            for (var seed = 0; seed < 12; seed++) {
              final random = Random(seed);
              openApp();
              for (var turn = 0; turn < turns; turn++) {
                final last = turn == turns - 1;
                await ask([
                  const HermesTokenDelta('Let me look.'),
                  _toolStarts,
                  _toolEnds,
                  if (!last)
                    const HermesTokenDelta(_said)
                  else if (state != 'running' && said.isNotEmpty)
                    HermesTokenDelta(said),
                  if (receipt) _receipt(10 + 4 * turn),
                ], ends: !last || state != 'running');
              }
              final all = [
                for (var turn = 0; turn < turns; turn++) ...stored(turn),
              ];
              // More of it with each read, all of it in the end.
              final reads = [
                for (var read = 0; read < 3; read++) random.nextInt(all.length),
                all.length,
              ]..sort();
              final steps = 'Let me look.';
              for (final count in reads) {
                final read_ = read(all.sublist(0, count));
                final reopened = random.nextBool();
                if (reopened) {
                  container
                      .read(activeConversationProvider.notifier)
                      .set(chat('elsewhere', const []));
                  container
                      .read(activeConversationProvider.notifier)
                      .set(chat('session-1', read_));
                } else {
                  container
                      .read(chatMessagesProvider.notifier)
                      .setMessages(
                        keepShownHermesMessageIds(
                          read_,
                          container.read(chatMessagesProvider),
                        ),
                      );
                }
                final now = container.read(chatMessagesProvider);
                final where =
                    'seed $seed, $count of ${all.length} rows of $reads, '
                    '${reopened ? 'reopened' : 'read again'}: ${shown()}';
                int times(String words) => words
                    .allMatches(now.map((m) => m.content).join('|'))
                    .length;
                final storedSteps = steps
                    .allMatches(read_.map((m) => m.content).join('|'))
                    .length;
                check(because: where, times(steps))
                  ..isLessOrEqual(turns)
                  ..isGreaterOrEqual(storedSteps);
                check(because: where, details().length)
                  ..isLessOrEqual(turns)
                  ..isGreaterOrEqual(storedSteps);
                check(
                  because: where,
                  now.map((m) => m.id).toSet(),
                ).length.equals(now.length);
                if (count == all.length) {
                  check(because: where, times(steps)).equals(turns);
                  check(because: where, details()).deepEquals([
                    for (var turn = 0; turn < turns; turn++)
                      ['{"place":"pier"}', 'open'],
                  ]);
                  check(because: where, times(_said)).equals(
                    turns - 1 + (said == _said && state != 'running' ? 1 : 0),
                  );
                  check(
                    because: where,
                    now.expand((m) => m.files ?? const []).length,
                  ).equals(has == 'a picture' && state != 'running' ? 1 : 0);
                  check(
                    because: where,
                    now.where((m) => m.role == 'user'),
                  ).length.equals(turns);
                }
              }
              if (state == 'running') {
                service.turn.add(const HermesRunDone());
                await answerEnds();
              }
            }
          });
        }
      }
    }
  }

  // The other table: a chat left while a tool runs and opened again on what
  // was stored by then goes on as one that never was left.
  final step = _rows(10, step: 'Let me look.');
  for (final (stored, rows) in [
    ('the question', step.sublist(0, 1)),
    ('the call', step.sublist(0, 2)),
    ('its result', step.sublist(0, 3)),
    (
      'a call that never came here, and this one',
      [..._rows(6, step: 'First this.').take(3), ...step.sublist(1, 3)],
    ),
  ]) {
    for (final (next, events) in <(String, List<HermesRunEvent>)>[
      ('the end of the tool', const [_toolEnds]),
      ('its end alone', const [_toolEndsBare]),
      (
        'its end with all it has to say',
        const [
          HermesToolProgress(
            toolName: 'look_up',
            arguments: '{"place":"pier"}',
            result: 'open',
            done: true,
          ),
        ],
      ),
      (
        'its failure',
        const [
          HermesToolProgress(
            toolName: 'look_up',
            detail: 'No answer.',
            result: 'No answer.',
            done: true,
            failed: true,
          ),
        ],
      ),
      (
        'word of how far it is',
        const [
          HermesToolProgress(
            toolName: 'look_up',
            detail: 'Half way',
            done: false,
          ),
          _toolEnds,
        ],
      ),
      (
        'the same tool once more',
        const [
          _toolEnds,
          HermesToolProgress(
            toolName: 'look_up',
            arguments: '{"place":"harbour"}',
            done: false,
          ),
          HermesToolProgress(
            toolName: 'look_up',
            arguments: '{"place":"harbour"}',
            done: true,
          ),
        ],
      ),
      (
        'another tool',
        const [
          HermesToolProgress(toolName: 'tide', done: false),
          HermesToolProgress(toolName: 'tide', done: true),
          _toolEnds,
        ],
      ),
      ('a thought', const [HermesReasoningDelta('Hm.'), _toolEnds]),
      ('its text', const [_toolEnds, HermesTokenDelta(_said)]),
      ('the text as a whole', const [_toolEnds, HermesFinalOutput(_said)]),
      ('an error', const [HermesRunError('The line was cut.')]),
      ('its receipt', [_toolEnds, _receipt(10)]),
      ('nothing more', const []),
    ]) {
      test('left while a tool runs, opened again with $stored stored, then '
          '$next', () async {
        final seen = <List<List<Object?>>>[];
        final asDetailed = <List<List<Object?>>>[];
        for (final left in [false, true]) {
          openApp();
          await ask(const [
            HermesTokenDelta('Let me look.'),
            _toolStarts,
          ], ends: false);
          if (left) openAgain(rows);
          final states = <List<Object?>>[];
          final said = <List<Object?>>[];
          void look() {
            final answer = container.read(chatMessagesProvider).last;
            states.add([
              answer.content,
              answer.error?.content,
              for (final status in answer.statusHistory)
                (status.action, status.description, status.done),
            ]);
            said.add([
              for (final status in answer.statusHistory)
                {for (final item in status.items) item.title},
            ]);
          }

          look();
          for (final event in [...events, const HermesRunDone()]) {
            service.turn.add(event);
            await pumpEventQueue();
            look();
          }
          seen.add(states);
          asDetailed.add(said);
        }
        check(seen.last).deepEquals(seen.first);
        // It may say more of a tool than the stream did, never less.
        for (final (at, said) in asDetailed.first.indexed) {
          for (final (tool, titles) in said.indexed) {
            check(asDetailed.last[at][tool] as Set<Object?>)
                .has((it) => it.containsAll(titles! as Set<Object?>), 'all')
                .isTrue();
          }
        }
        final missed = rows.length > 3 ? 1 : 0;
        check(
          container
              .read(chatMessagesProvider)
              .where((message) => message.content == 'First this.'),
        ).length.equals(missed);

        // And all of it stored: each tool once, with what Hermes has of it.
        final more = switch (next) {
          'the same tool once more' => _rows(14, place: 'harbour'),
          'another tool' => _rows(14, tool: 'tide', place: 'harbour'),
          _ => const <Map<String, dynamic>>[],
        };
        for (var again = 0; again < 2; again++) {
          openAgain([
            ...missed > 0 ? rows : step.take(3),
            ...more.skip(1).take(2),
            {'id': 20, 'role': 'assistant', 'content': _said},
          ]);
          check(details()).deepEquals([
            for (var call = 0; call < 1 + missed; call++)
              ['{"place":"pier"}', 'open'],
            if (more.isNotEmpty) ['{"place":"harbour"}', 'open'],
          ]);
        }
      });
    }
  }
}
