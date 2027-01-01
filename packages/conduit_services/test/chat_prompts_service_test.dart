@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart';
import 'package:conduit_core/features/chat/services/answer_arrival.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show pendingApprovalChatIdsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

/// Open WebUI's questions and approvals, one per chat, docked above that
/// chat's composer: how each kind is offered, answered and taken away.
void main() {
  late EventBus events;
  late List<EventEnvelope> seen;
  late ChatPromptsService prompts;

  const chatId = 'chat-harbour';

  const askUser = OpenWebUiComposerPrompt(
    identity: 'live:1',
    kind: OpenWebUiComposerPromptKind.askUser,
    questions: <OpenWebUiPromptQuestion>[
      OpenWebUiPromptQuestion(
        id: 'when',
        header: 'Departure',
        question: 'When should the boat leave?',
        options: <OpenWebUiPromptOption>[
          OpenWebUiPromptOption(label: 'Morning', description: 'Calm water'),
          OpenWebUiPromptOption(label: 'Evening', description: 'After work'),
        ],
        allowOther: true,
      ),
      OpenWebUiPromptQuestion(
        id: 'crew',
        header: 'Crew',
        question: 'Who sails?',
        options: <OpenWebUiPromptOption>[
          OpenWebUiPromptOption(label: 'Two', description: 'A small crew'),
          OpenWebUiPromptOption(label: 'Four', description: 'A full crew'),
        ],
        allowOther: false,
      ),
    ],
  );

  setUp(() {
    events = EventBus();
    seen = <EventEnvelope>[];
    events.attach('w1', seen.add);
    events.subscribe('w1', const EventSubscription(scopes: <String>[chatId]));
    prompts = ChatPromptsService(events);
  });

  List<ChatPromptState> changes() => <ChatPromptState>[
    for (final e in seen)
      if (e.event == ConduitEvents.chatPromptsChanged)
        ChatPromptState.fromJson(e.payload),
  ];

  test('a live question is offered to the chat, then answered', () async {
    Map<String, dynamic>? answered;
    prompts.offerLive(
      chatId,
      askUser,
      onAnswer: (answers) => answered = answers,
      onDecide: (_) => fail('not declined'),
    );
    final offered = changes().single.prompt!;
    expect(offered.kind, ChatPromptKind.askUser);
    expect(offered.questions.map((q) => q.id), ['when', 'crew']);
    expect(offered.questions.last.allowOther, isFalse);
    expect(offered.expiresAtMs, isNotNull);
    expect(
      (await prompts.get(const ChatPromptRef(chatId: chatId))).prompt,
      offered,
    );

    final accepted = await prompts.answer(
      const ChatPromptAnswer(
        chatId: chatId,
        promptId: 'live:1',
        answers: <ChatPromptAnswerItem>[
          ChatPromptAnswerItem(questionId: 'when', text: ' At noon '),
          ChatPromptAnswerItem(questionId: 'crew', optionIndex: 1),
        ],
      ),
    );
    expect(accepted.accepted, isTrue);
    expect(answered, {
      'when': {'type': 'other', 'text': 'At noon'},
      'crew': {
        'type': 'option',
        'option_index': 1,
        'label': 'Four',
        'description': 'A full crew',
      },
    });
    expect(changes().last.prompt, isNull);
  });

  test('every question needs an answer, in a form it accepts', () async {
    prompts.offerLive(
      chatId,
      askUser,
      onAnswer: (_) => fail('incomplete'),
      onDecide: (_) {},
    );
    // The crew question takes no words of the user's own.
    expect(
      () => prompts.answer(
        const ChatPromptAnswer(
          chatId: chatId,
          promptId: 'live:1',
          answers: <ChatPromptAnswerItem>[
            ChatPromptAnswerItem(questionId: 'when', optionIndex: 0),
            ChatPromptAnswerItem(questionId: 'crew', text: 'Six'),
          ],
        ),
      ),
      throwsA(isA<RpcError>()),
    );
  });

  test('an answer to a prompt that has gone does not count', () async {
    prompts.offerLive(
      chatId,
      askUser,
      onAnswer: (_) => fail('stale'),
      onDecide: (_) => fail('stale'),
    );
    prompts.withdraw(chatId, 'live:1');
    expect(changes().last.prompt, isNull);
    final late = await prompts.decide(
      const ChatPromptDecision(
        chatId: chatId,
        promptId: 'live:1',
        approved: false,
      ),
    );
    expect(late.accepted, isFalse);
  });

  test('a saved approval is found in the stored chat and resumes it', () async {
    const pending = OpenWebUiPendingToolPrompt(
      messageId: 'msg-a',
      callId: 'call_1',
      toolName: 'tide_table',
      prompt: OpenWebUiComposerPrompt(
        identity: 'saved:msg-a:call_1',
        kind: OpenWebUiComposerPromptKind.toolApproval,
        title: 'tide_table',
        message: '{}',
      ),
    );
    var stored = true;
    final resolved = <OpenWebUiToolCallAction>[];
    prompts.storedPrompt = (id) async =>
        stored && id == chatId ? pending : null;
    prompts.resolveStored = (id, p, action, answers) async {
      resolved.add(action);
      stored = false;
    };

    final state = await prompts.get(const ChatPromptRef(chatId: chatId));
    expect(state.prompt!.kind, ChatPromptKind.toolApproval);
    expect(state.prompt!.title, 'tide_table');
    expect(state.prompt!.expiresAtMs, isNull);

    final accepted = await prompts.decide(
      const ChatPromptDecision(
        chatId: chatId,
        promptId: 'saved:msg-a:call_1',
        approved: true,
      ),
    );
    expect(accepted.accepted, isTrue);
    expect(resolved, [OpenWebUiToolCallAction.approve]);
    expect(changes().last.prompt, isNull);
    // Answered: the stored chat no longer has it.
    expect(
      (await prompts.get(const ChatPromptRef(chatId: chatId))).prompt,
      isNull,
    );
  });

  test(
    'a saved prompt answered elsewhere goes when the chat is read',
    () async {
      const pending = OpenWebUiPendingToolPrompt(
        messageId: 'msg-a',
        callId: 'call_2',
        toolName: 'ask_user',
        prompt: askUser,
      );
      var stored = true;
      prompts.storedPrompt = (_) async => stored ? pending : null;
      prompts.offerStored(chatId, pending);
      expect(changes().last.prompt, isNotNull);
      stored = false;
      expect(
        (await prompts.get(const ChatPromptRef(chatId: chatId))).prompt,
        isNull,
      );
      expect(changes().last.prompt, isNull);
    },
  );

  group('a saved prompt\'s card', () {
    const pending = OpenWebUiPendingToolPrompt(
      messageId: 'msg-a',
      callId: 'call_4',
      toolName: 'tide_table',
      prompt: OpenWebUiComposerPrompt(
        identity: 'saved:msg-a:call_4',
        kind: OpenWebUiComposerPromptKind.toolApproval,
        title: 'tide_table',
        message: '{}',
      ),
    );
    ChatMessage answer(String status) => ChatMessage(
      id: 'msg-a',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 12, 14),
      output: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'function_call',
          'call_id': 'call_4',
          'name': 'tide_table',
          'arguments': '{}',
          'status': status,
        },
      ],
    );
    final scope = Object();
    final appChat = Object();

    test('goes once a transcript shows it answered, whoever offered it, '
        'and stays while the transcript does not hold its answer yet', () {
      prompts.offerStored(chatId, pending, by: scope);
      prompts.settleAnswered(chatId, const <ChatMessage>[]);
      expect(prompts.current(chatId), isNotNull);
      prompts.settleAnswered(chatId, <ChatMessage>[answer('pending')]);
      expect(prompts.current(chatId), isNotNull);
      prompts.settleAnswered(chatId, <ChatMessage>[answer('completed')]);
      expect(prompts.current(chatId), isNull);
      expect(changes().last.prompt, isNull);
    });

    test('outlives the session that offered it as nobody\'s, and the app\'s '
        'chat then follows it', () {
      prompts.offerStored(chatId, pending, by: scope);
      // The scope is still open: the app's chat leaves its card alone.
      prompts.followStored(chatId, null, by: appChat);
      expect(prompts.current(chatId), isNotNull);
      prompts.release(scope, keepStored: true);
      expect(prompts.current(chatId), isNotNull);
      prompts.followStored(chatId, null, by: appChat);
      expect(prompts.current(chatId), isNull);
    });

    test('marks its chat while a session follows it, and by the server\'s '
        'word alone once none does', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final server = container.read(pendingApprovalChatIdsProvider.notifier);
      Set<String> marked() => container.read(awaitingApprovalChatIdsProvider);
      prompts.onWaiting = container
          .read(windowPromptChatIdsProvider.notifier)
          .replace;
      server.set(chatId, pending: true);
      prompts.offerStored(chatId, pending, by: scope);
      expect(marked(), {chatId});
      // An older server says nothing of it.
      server.set(chatId, pending: false);
      expect(marked(), {chatId});
      server.set(chatId, pending: true);

      prompts.release(scope, keepStored: true);
      expect(prompts.current(chatId), isNotNull);
      expect(marked(), {chatId});
      // Answered on another device.
      server.set(chatId, pending: false);
      expect(marked(), isEmpty);

      // Followed again, by the app's chat and by a scope's turn.
      prompts.followStored(chatId, pending, by: appChat);
      expect(marked(), {chatId});
      prompts.release(appChat, keepStored: true);
      prompts.offerStored(chatId, pending, by: scope);
      expect(marked(), {chatId});
    });

    test('goes with the app\'s chat when that is left', () {
      prompts.followStored(chatId, pending, by: appChat);
      prompts.release(appChat, keepStored: false);
      expect(prompts.current(chatId), isNull);
    });

    test('offered by the app first, then by a session, is that session\'s: '
        'the app leaving its chat leaves it offered, said once', () {
      prompts.followStored(chatId, pending, by: appChat);
      prompts.offerStored(chatId, pending, by: scope);
      prompts.release(appChat, keepStored: false);

      expect(prompts.current(chatId)?.id, pending.prompt.identity);
      expect(changes().map((c) => c.prompt?.id), <String?>[
        pending.prompt.identity,
      ]);
      prompts.release(scope, keepStored: false);
      expect(prompts.current(chatId), isNull);
    });
  });

  group('a live prompt beside a saved one', () {
    const saved = OpenWebUiPendingToolPrompt(
      messageId: 'msg-b',
      callId: 'call_5',
      toolName: 'lock_shed',
      prompt: OpenWebUiComposerPrompt(
        identity: 'saved:msg-b:call_5',
        kind: OpenWebUiComposerPromptKind.toolApproval,
        title: 'lock_shed',
        message: '{}',
      ),
    );
    const live = OpenWebUiComposerPrompt(
      identity: 'live:9',
      kind: OpenWebUiComposerPromptKind.confirmation,
      title: 'Water the beans?',
    );
    final app = Object();
    final scope = Object();

    test('waits behind the saved one, and is offered, still answerable and '
        'with the deadline it came with, once that has gone', () async {
      final deadline = DateTime.utc(2026, 12, 16, 9, 30);
      prompts.followStored(chatId, saved, by: app);
      final decided = <bool>[];
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) => fail('a confirmation is decided'),
        onDecide: decided.add,
        by: scope,
        expiresAt: deadline,
      );
      expect(prompts.current(chatId)?.id, saved.prompt.identity);

      prompts.withdraw(chatId, saved.prompt.identity);
      expect(prompts.current(chatId)?.id, live.identity);
      expect(changes().last.prompt?.id, live.identity);
      expect(
        prompts.current(chatId)?.expiresAtMs,
        deadline.millisecondsSinceEpoch,
      );
      final accepted = await prompts.decide(
        const ChatPromptDecision(
          chatId: chatId,
          promptId: 'live:9',
          approved: true,
        ),
      );
      expect(accepted.accepted, isTrue);
      expect(decided, <bool>[true]);
    });

    test('marks its chat while it waits, also behind a saved one that is '
        'nobody\'s', () {
      final marked = <Set<String>>[];
      prompts.onWaiting = marked.add;
      void offer() => prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.offerStored(chatId, saved);
      expect(marked.last, isEmpty);
      offer();
      expect(marked.last, {chatId});
      // The server stops waiting on the live one, or its session closes.
      prompts.withdraw(chatId, live.identity);
      expect(marked.last, isEmpty);
      offer();
      expect(marked.last, {chatId});
      prompts.release(scope, keepStored: true);
      expect(marked.last, isEmpty);
      expect(prompts.current(chatId)?.id, saved.prompt.identity);
    });

    test('a saved prompt that arrives keeps the live one waiting behind it',
        () {
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.followStored(chatId, saved, by: app);
      expect(prompts.current(chatId)?.id, saved.prompt.identity);
      prompts.followStored(chatId, null, by: app);
      expect(prompts.current(chatId)?.id, live.identity);
    });

    test('a saved answer in flight while the chat takes its server id '
        'releases the card there, and the live one behind it is offered',
        () async {
      const local = 'local:beds';
      const server = 'chat-beds';
      final gate = Completer<void>();
      prompts.resolveStored = (id, pending, action, answers) => gate.future;
      prompts.offerStored(local, saved, by: app);
      final deciding = prompts.decide(
        ChatPromptDecision(
          chatId: local,
          promptId: saved.prompt.identity,
          approved: true,
        ),
      );
      prompts.offerLive(
        local,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.remap(local, server);
      gate.complete();
      await deciding;
      expect(prompts.current(server)?.id, live.identity);
    });

    test('a saved answer that fails while the chat takes its server id can '
        'be sent again there', () async {
      const local = 'local:beds';
      const server = 'chat-beds';
      final gate = Completer<void>();
      var sent = 0;
      prompts.resolveStored = (id, pending, action, answers) async {
        sent++;
        if (sent == 1) {
          await gate.future;
          throw StateError('offline');
        }
      };
      prompts.offerStored(local, saved, by: app);
      final failing = prompts.decide(
        ChatPromptDecision(
          chatId: local,
          promptId: saved.prompt.identity,
          approved: true,
        ),
      );
      prompts.remap(local, server);
      gate.complete();
      await expectLater(failing, throwsStateError);

      final again = await prompts.decide(
        ChatPromptDecision(
          chatId: server,
          promptId: saved.prompt.identity,
          approved: true,
        ),
      );
      expect(again.accepted, isTrue);
      expect(sent, 2);
    });

    test('a saved answer that may have arrived says so, and the same one goes '
        'again', () async {
      final decided = <OpenWebUiToolCallAction>[];
      prompts.resolveStored = (id, pending, action, answers) async {
        decided.add(action);
        if (decided.length == 1) {
          throw DioException(
            requestOptions: RequestOptions(path: '/resolve'),
            type: DioExceptionType.receiveTimeout,
          );
        }
        throw const PromptAlreadySettled();
      };
      prompts.offerStored(chatId, saved, by: app);
      Future<AcceptedResult> decide() => prompts.decide(
        ChatPromptDecision(
          chatId: chatId,
          promptId: saved.prompt.identity,
          approved: true,
        ),
      );
      await expectLater(
        decide(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.args[RpcErrorArgs.unconfirmed],
            'unconfirmed',
            'true',
          ),
        ),
      );
      expect(prompts.current(chatId), isNotNull);
      // It had.
      expect((await decide()).accepted, isFalse);
      expect(prompts.current(chatId), isNull);
    });

    test('a read that finds the saved one gone answers with the live one '
        'that waited', () async {
      prompts.offerStored(chatId, saved, by: app);
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.storedPrompt = (_) async => null;
      final state = await prompts.get(const ChatPromptRef(chatId: chatId));
      expect(state.prompt?.id, live.identity);
      expect(prompts.current(chatId)?.id, live.identity);
    });

    test('one settled, or whose account went, while it waits is not offered '
        'later', () {
      prompts.followStored(chatId, saved, by: app);
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.withdraw(chatId, live.identity);
      prompts.withdraw(chatId, saved.prompt.identity);
      expect(prompts.current(chatId), isNull);

      prompts.followStored(chatId, saved, by: app);
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.release(scope, keepStored: true);
      prompts.withdraw(chatId, saved.prompt.identity);
      expect(prompts.current(chatId), isNull);

      // The account changed while it waited.
      prompts.followStored(chatId, saved, by: app);
      prompts.offerLive(
        chatId,
        live,
        onAnswer: (_) {},
        onDecide: (_) {},
        by: scope,
      );
      prompts.clear();
      prompts.followStored(chatId, saved, by: app);
      prompts.withdraw(chatId, saved.prompt.identity);
      expect(prompts.current(chatId), isNull);
    });
  });

  test('a live prompt goes with the session that offered it', () {
    final scope = Object();
    prompts.offerLive(
      chatId,
      askUser,
      onAnswer: (_) => fail('nothing answers it'),
      onDecide: (_) => fail('nothing decides it'),
      by: scope,
    );
    prompts.release(Object(), keepStored: true);
    expect(prompts.current(chatId), isNotNull);
    prompts.release(scope, keepStored: true);
    expect(prompts.current(chatId), isNull);
  });

  test('a saved prompt found after the account changed is dropped', () async {
    const pending = OpenWebUiPendingToolPrompt(
      messageId: 'msg-a',
      callId: 'call_3',
      toolName: 'tide_table',
      prompt: OpenWebUiComposerPrompt(
        identity: 'saved:msg-a:call_3',
        kind: OpenWebUiComposerPromptKind.toolApproval,
        title: 'tide_table',
        message: '{}',
      ),
    );
    final found = Completer<OpenWebUiPendingToolPrompt?>();
    prompts.storedPrompt = (_) => found.future;
    final reading = prompts.get(const ChatPromptRef(chatId: chatId));
    // The account changes while the stored chat is read.
    prompts.clear();
    found.complete(pending);
    expect((await reading).prompt, isNull);
    expect(prompts.current(chatId), isNull);
  });

  group('an MCP server\'s request for input', () {
    final form = parseOpenWebUiElicitation(<String, dynamic>{
      'mode': 'form',
      'message': 'Which berth?',
      'server_name': 'Harbour Desk',
      'requestedSchema': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'berth': <String, dynamic>{
            'type': 'string',
            'title': 'Berth',
            'enum': <String>['n', 's'],
            'enumNames': <String>['North', 'South'],
          },
          'crew': <String, dynamic>{'type': 'integer', 'maximum': 12},
        },
        'required': <String>['berth'],
      },
    })!;
    final prompt = OpenWebUiComposerPrompt(
      identity: 'live:7',
      kind: OpenWebUiComposerPromptKind.elicitation,
      title: form.serverName,
      message: form.message,
      elicitation: form,
    );

    List<Map<String, dynamic>> offer() {
      final sent = <Map<String, dynamic>>[];
      prompts.offerLive(
        chatId,
        prompt,
        onAnswer: (_) => fail('not questions'),
        onDecide: (_) => fail('not a decision'),
        onElicit: sent.add,
      );
      return sent;
    }

    ChatPromptElicitation accept(List<ChatElicitationValueDto> values) =>
        ChatPromptElicitation(
          chatId: chatId,
          promptId: 'live:7',
          action: ChatElicitationAction.accept,
          values: values,
        );

    test('is offered as a form of its fields', () {
      offer();
      final offered = changes().single.prompt!;
      expect(offered.kind, ChatPromptKind.elicitation);
      expect(offered.title, 'Harbour Desk');
      expect(offered.message, 'Which berth?');
      final fields = offered.elicitation!.fields;
      expect(fields.map((f) => f.name), ['berth', 'crew']);
      expect(fields.first.kind, ChatElicitationFieldKind.choice);
      expect(fields.first.options, ['North', 'South']);
      expect(fields.first.required, isTrue);
      expect(fields.last.maximum, 12);
    });

    test('a value that does not pass is named and nothing is sent', () {
      final sent = offer();
      final refused = prompts.elicit(
        accept(const [
          ChatElicitationValueDto(name: 'berth', choices: [0]),
          ChatElicitationValueDto(name: 'crew', text: '40'),
        ]),
      );
      expect(refused.accepted, isFalse);
      expect(refused.invalidField, 'crew');
      expect(sent, isEmpty);
      expect(prompts.current(chatId), isNotNull);
    });

    test('is answered once, then its card goes', () {
      final sent = offer();
      final first = prompts.elicit(
        accept(const [
          ChatElicitationValueDto(name: 'berth', choices: [1]),
        ]),
      );
      // A second window's answer to the same request.
      final second = prompts.elicit(
        const ChatPromptElicitation(
          chatId: chatId,
          promptId: 'live:7',
          action: ChatElicitationAction.decline,
        ),
      );
      expect(first.accepted, isTrue);
      expect(second.accepted, isFalse);
      expect(sent, [
        {
          'action': 'accept',
          'content': {'berth': 's'},
        },
      ]);
      expect(changes().last.prompt, isNull);
    });

    test('decline and cancel go as the server reads them', () {
      for (final (action, wire) in [
        (ChatElicitationAction.decline, 'decline'),
        (ChatElicitationAction.cancel, 'cancel'),
      ]) {
        final sent = offer();
        prompts.elicit(
          ChatPromptElicitation(
            chatId: chatId,
            promptId: 'live:7',
            action: action,
          ),
        );
        expect(sent, [
          {'action': wire},
        ]);
      }
    });

    test('an answer for another chat or request sends nothing', () {
      final sent = offer();
      for (final request in [
        const ChatPromptElicitation(
          chatId: 'chat-other',
          promptId: 'live:7',
          action: ChatElicitationAction.decline,
        ),
        const ChatPromptElicitation(
          chatId: chatId,
          promptId: 'live:6',
          action: ChatElicitationAction.decline,
        ),
      ]) {
        expect(prompts.elicit(request).accepted, isFalse);
      }
      prompts.clear();
      expect(
        prompts
            .elicit(
              const ChatPromptElicitation(
                chatId: chatId,
                promptId: 'live:7',
                action: ChatElicitationAction.decline,
              ),
            )
            .accepted,
        isFalse,
      );
      expect(sent, isEmpty);
    });
  });

  test('a chat that changes id keeps its prompt', () {
    prompts.offerLive('local:1', askUser, onAnswer: (_) {}, onDecide: (_) {});
    prompts.remap('local:1', chatId);
    expect(prompts.current(chatId)?.chatId, chatId);
    expect(prompts.current('local:1'), isNull);
  });

  test('a queued answer says what it waits for', () {
    // Held up behind a request refused for its gone parent: shown as that
    // request is, with Remove only.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.pending,
          isOffline: false,
          parentGone: true,
        ),
      ),
      const QueuedCompletionDto(failed: true, parentGone: true),
    );
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.pending,
          isOffline: true,
          lastError: 'offline',
        ),
      ),
      const QueuedCompletionDto(offline: true),
    );
    // Held until Tailscale connects: the hold is the outbox's own mark, not
    // a server's words, and the reason is said instead.
    expect(
      queuedCompletionDto(
        QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.pending,
          isOffline: false,
          lastError: tailscaleHeldError(
            const TailscaleRouteRefused(
              TailscaleRefusalReason.off,
              always: true,
            ),
          ),
        ),
        alwaysRefused: 'off',
      ),
      const QueuedCompletionDto(alwaysRefused: 'off'),
    );
    // So is the mark of a server that takes messages over https only.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.pending,
          isOffline: false,
          lastError: kHttpsOnlyError,
        ),
      ),
      const QueuedCompletionDto(errorType: 'httpsOnly'),
    );
  });

  test('a refused queued answer shows the server\'s words alone', () {
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.failed,
          isOffline: false,
          lastError:
              'SyncTerminalException(400): Chat completion failed (400): '
              'Unsupported parameter: reasoning_effort',
        ),
      ).error,
      'Unsupported parameter: reasoning_effort',
    );
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.failed,
          isOffline: false,
          lastError:
              'SyncTerminalException(503): Chat completion failed (503): '
              'The model\nis unavailable',
        ),
      ).error,
      'The model is unavailable',
    );
    // A refusal with no words leaves nothing to show.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.failed,
          isOffline: false,
          lastError:
              'SyncTerminalException(400): Chat completion failed (400): ',
        ),
      ).error,
      isNull,
    );
    // A server whose refusal is the word the outbox uses for itself.
    expect(
      queuedCompletionDto(
        const QueuedCompletionDisplay(
          assistantMessageId: 'a',
          phase: QueuedCompletionPhase.failed,
          isOffline: false,
          lastError:
              'SyncTerminalException(503): Chat completion failed (503): '
              'offline',
        ),
      ).error,
      'offline',
    );
  });

  test('a queued answer never carries an error\'s text for developers', () {
    for (final (lastError, errorType) in [
      ('SyncTerminalException(403): createChat forbidden', 'notAllowed'),
      ('SyncTerminalException(403): Chat completion failed (403): ', 'notAllowed'),
      for (final body in [
        '<!DOCTYPE html><html><body><h1>403 Forbidden</h1></body></html>',
        '{"type":"access_denied","request":"tide-1"}',
        '\u202E\u0007 ',
        // The app's own words for an answer it could not read.
        'status 403',
      ])
        (
          'SyncTerminalException(403): Chat completion failed (403): $body',
          'notAllowed',
        ),
      (
        'SyncTerminalException(400): Chat completion failed (400): '
            '<html>\n<body>Bad Request</body>\n</html>',
        null,
      ),
      ('SyncTerminalException(401): createChat forbidden', null),
      ('SyncTerminalException(401): updateChat c1 forbidden', null),
      ('SyncTerminalException(500): settling it here failed: Bad state', null),
      ('DioException [bad response]: status code of 422', null),
    ]) {
      for (final (phase, changeRefused) in [
        (QueuedCompletionPhase.failed, false),
        // The chat's own create or update was refused, and holds it up.
        (QueuedCompletionPhase.pending, true),
      ]) {
        expect(
          queuedCompletionDto(
            QueuedCompletionDisplay(
              assistantMessageId: 'a',
              phase: phase,
              isOffline: false,
              lastError: lastError,
              changeRefused: changeRefused,
            ),
          ),
          QueuedCompletionDto(failed: true, errorType: errorType),
          reason: lastError,
        );
      }
    }
  });
}
