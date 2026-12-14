@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, chatSessionRegistryProvider;
import 'package:conduit_core/features/chat/providers/openwebui_prompt_resolution.dart'
    show resolvePersistedOpenWebUiPrompt;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        loadConversationProvider,
        modelsProvider,
        selectedModelProvider;
import 'package:riverpod/riverpod.dart' show NotifierProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Open WebUI's questions and approvals in the chat the phone app has open,
/// as its native page reads and answers them over `chatPrompts.*`: found in
/// the app's own state, answered as the app's card answers them, once, and
/// only while the app still has that chat open. Nothing answers one when
/// the window goes.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late EventBus events;
  late UiRequestsService ui;
  late ChatPromptsService prompts;
  late TurnsService turns;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;

  setUp(() async {
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    temporary = Directory.systemTemp.createTempSync('prompts-open-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    events = EventBus();
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        final (test, done) = waiter;
        if (!test(envelope)) return false;
        done.complete(envelope);
        return true;
      });
    });
    // As the phone's host builds them: one broker for the windows'
    // answers, the prompts service, and turns that follow the app's chat.
    ui = UiRequestsService(events);
    prompts = ChatPromptsService(events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: ui,
      chatPrompts: prompts,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future;
  }

  bool Function(EventEnvelope) prompted(
    String chatId,
    bool Function(ChatPromptDto? prompt) test,
  ) => (e) =>
      e.event == ConduitEvents.chatPromptsChanged &&
      e.scope == chatId &&
      test(ChatPromptState.fromJson(e.payload).prompt);

  /// [chatId] on the server, its answer stopped on a tool waiting for
  /// approval when [asking] (or on [call], `ask_user`'s questions say).
  void seed(String chatId, {bool asking = false, Map<String, dynamic>? call}) {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Shelf');
    if (!asking) return;
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final question = <String, dynamic>{
      'id': 'q-shelf',
      'parentId': null,
      'childrenIds': <String>['a-shelf'],
      'role': 'user',
      'content': 'Shall I dust the shelf?',
      'timestamp': at,
    };
    final answer = <String, dynamic>{
      'id': 'a-shelf',
      'parentId': 'q-shelf',
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': '',
      'model': 'harbor-model',
      'timestamp': at,
      'done': true,
      'output': <Object>[
        call ??
            <String, dynamic>{
              'type': 'function_call',
              'id': 'fc-dust',
              'call_id': 'call-dust',
              'name': 'dust_shelf',
              'arguments': '{"room":"study"}',
              'status': 'pending',
            },
      ],
    };
    chat['history'] = <String, dynamic>{
      'messages': <String, dynamic>{'q-shelf': question, 'a-shelf': answer},
      'currentId': 'a-shelf',
    };
    chat['messages'] = <Object>[question, answer];
  }

  /// The app opens [chatId] (stored on the server), and a window shows it
  /// unless [show] is false.
  Future<void> openInApp(String chatId, {bool show = true}) async {
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    final models = await readSettled(runtime.container, modelsProvider.future);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((m) => m.id == 'harbor-model'));
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          await readSettled(
            runtime.container,
            loadConversationProvider(chatId).future,
          ),
        );
    if (show) subscribeWindow(events, turns, 'window', <String>[chatId]);
  }

  /// A confirmation Open WebUI raised over the socket in [chatId], as the
  /// app's core holds it; [answers] collects what it is answered.
  void confirmationIn(String chatId, List<Object?> answers) => runtime
      .container
      .read(openWebUiLivePromptProvider.notifier)
      .handleSocketRequest(
        conversationId: chatId,
        type: 'confirmation',
        data: const {'title': 'Empty the bin?', 'message': 'It is full.'},
        acknowledge: answers.add,
      );

  test('a prompt saved in the app\'s open chat is offered, and answered once '
      'on the server, as the app\'s card answers it', () async {
    const chatId = 'chat-shelf';
    seed(chatId, asking: true);
    await openInApp(chatId);

    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;
    check(offered)
      ..has((p) => p.kind, 'kind').equals(ChatPromptKind.toolApproval)
      ..has((p) => p.title, 'title').equals('dust_shelf');
    check(
      (await prompts.get(const ChatPromptRef(chatId: chatId))).prompt?.id,
    ).equals(offered.id);

    final first = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: true),
    );
    check(first.accepted).isTrue();
    check(owui.chats.resolutions).deepEquals(<String>['$chatId/a-shelf']);
    // The server stores the call as approved, as Open WebUI does; this fake
    // resolves without touching the stored answer.
    final stored = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final answer =
        (stored['history'] as Map<String, dynamic>)['messages']['a-shelf']
            as Map<String, dynamic>;
    (answer['output'] as List).first
      ..['status'] = 'queued'
      ..['approved'] = true;
    await hears(prompted(chatId, (p) => p == null));

    // The same answer again does nothing more.
    final again = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: true),
    );
    check(again.accepted).isFalse();
    check(owui.chats.resolutions).length.equals(1);
    // The resumed answer runs in the app's own chat.
    final ended = await hears(
      (e) =>
          (e.event == ConduitEvents.turnCompleted ||
              e.event == ConduitEvents.turnFailed) &&
          e.payload['messageId'] == 'a-shelf',
    );
    check(ended.event).equals(ConduitEvents.turnCompleted);
    // The app marked the call answered: its card is not offered again.
    check(prompts.current(chatId)).isNull();
  });

  test('a question raised live in the app\'s open chat is offered, answered '
      'there once, and its card goes', () async {
    const chatId = 'chat-bin';
    seed(chatId);
    await openInApp(chatId);
    final answers = <Object?>[];
    confirmationIn(chatId, answers);

    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;
    check(offered)
      ..has((p) => p.kind, 'kind').equals(ChatPromptKind.confirmation)
      ..has((p) => p.title, 'title').equals('Empty the bin?')
      ..has((p) => p.message, 'message').equals('It is full.');

    final first = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: true),
    );
    check(first.accepted).isTrue();
    check(answers).deepEquals(<Object?>[true]);
    check(runtime.container.read(openWebUiLivePromptProvider)).isNull();
    await hears(prompted(chatId, (p) => p == null));

    final again = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: false),
    );
    check(again.accepted).isFalse();
    check(answers).deepEquals(<Object?>[true]);
  });

  test('a prompt in a chat the app has left is not answered through it',
      () async {
    const left = 'chat-porch';
    seed(left);
    seed('chat-attic');
    await openInApp(left);
    final answers = <Object?>[];
    confirmationIn(left, answers);
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(left, (p) => p != null))).payload,
    ).prompt!;

    await openInApp('chat-attic', show: false);
    await hears(prompted(left, (p) => p == null));

    final decided = await prompts.decide(
      ChatPromptDecision(chatId: left, promptId: offered.id, approved: true),
    );
    check(decided.accepted).isFalse();
    check(answers).isEmpty();
  });

  test('a saved prompt stays offered when the app selects its chat again '
      'from the list', () async {
    const chatId = 'chat-shelf';
    seed(chatId, asking: true);
    await openInApp(chatId);
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;

    // As the sidebar does: the chat loads again, and is published while it
    // is still loading.
    final selection =
        NotifierProvider<
          ConversationSelectionController,
          ConversationSelectionState
        >(ConversationSelectionController.new);
    final summary = runtime.container.read(activeConversationProvider)!;
    final result = await runtime.container
        .read(selection.notifier)
        .select(summary);
    check(result.disposition).equals(ConversationSelectionDisposition.committed);

    check(prompts.current(chatId)?.id).equals(offered.id);
  });

  test('a live prompt of a turn a window started stays when the app opens '
      'that chat and leaves it', () async {
    const chatId = 'chat-loft';
    seed(chatId);
    seed('chat-cellar');
    await openInApp('chat-cellar', show: false);
    // A window's turn in the chat, in a scope of its own, held running.
    subscribeWindow(events, turns, 'window', const <String>[chatId]);
    final stream = owui.chats.holdStream = Completer<void>();
    final sent = await turns.send(
      const SendTurn(chatId: chatId, model: 'harbor-model', text: 'Sweep?'),
    );
    addTearDown(() async {
      if (!stream.isCompleted) stream.complete();
      await hears(
        (e) =>
            (e.event == ConduitEvents.turnCompleted ||
                e.event == ConduitEvents.turnFailed) &&
            e.payload['messageId'] == sent.assistantMessageId,
      );
    });
    await hears((e) => e.event == ConduitEvents.turnStarted);
    final scope = runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .singleWhere((s) => s.conversation?.id == chatId);
    final answers = <Object?>[];
    scope.container
        .read(openWebUiLivePromptProvider.notifier)
        .handleSocketRequest(
          conversationId: chatId,
          type: 'confirmation',
          data: const {'title': 'Sweep the loft?', 'message': ''},
          acknowledge: answers.add,
        );
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;

    await openInApp(chatId);
    await openInApp('chat-cellar', show: false);

    check(prompts.current(chatId)?.id).equals(offered.id);
    final decided = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: true),
    );
    check(decided.accepted).isTrue();
    check(answers).deepEquals(<Object?>[true]);
  });

  test('a saved prompt is offered before a live one, and the live one once '
      'the saved one is answered', () async {
    const chatId = 'chat-shelf';
    seed(chatId, asking: true);
    await openInApp(chatId);
    final saved = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;
    final answers = <Object?>[];
    confirmationIn(chatId, answers);
    // The app's page shows the saved one first.
    check(prompts.current(chatId)?.id).equals(saved.id);

    await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: saved.id, approved: true),
    );
    final stored = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final answer =
        (stored['history'] as Map<String, dynamic>)['messages']['a-shelf']
            as Map<String, dynamic>;
    (answer['output'] as List).first
      ..['status'] = 'queued'
      ..['approved'] = true;
    final live = ChatPromptState.fromJson(
      (await hears(
        prompted(chatId, (p) => p?.kind == ChatPromptKind.confirmation),
      )).payload,
    ).prompt!;
    check(live.title).equals('Empty the bin?');
    await hears(
      (e) =>
          (e.event == ConduitEvents.turnCompleted ||
              e.event == ConduitEvents.turnFailed) &&
          e.payload['messageId'] == 'a-shelf',
    );
    final decided = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: live.id, approved: false),
    );
    check(decided.accepted).isTrue();
    check(answers).deepEquals(<Object?>[false]);
  });

  test('a saved prompt the app offered first stays with the window\'s turn '
      'that waits on it when the app leaves the chat', () async {
    const chatId = 'chat-loft';
    seed(chatId);
    seed('chat-cellar');
    await openInApp('chat-cellar', show: false);
    subscribeWindow(events, turns, 'window', const <String>[chatId]);
    final stream = owui.chats.holdStream = Completer<void>();
    final sent = await turns.send(
      const SendTurn(chatId: chatId, model: 'harbor-model', text: 'Sweep?'),
    );
    addTearDown(() async {
      if (!stream.isCompleted) stream.complete();
      await hears(
        (e) =>
            (e.event == ConduitEvents.turnCompleted ||
                e.event == ConduitEvents.turnFailed) &&
            e.payload['messageId'] == sent.assistantMessageId,
      );
    });
    await hears((e) => e.event == ConduitEvents.turnStarted);
    final call = <String, dynamic>{
      'type': 'function_call',
      'id': 'fc-sweep',
      'call_id': 'call-sweep',
      'name': 'sweep_loft',
      'arguments': '{}',
      'status': 'pending',
    };
    // The server has saved the tool's request; the app opens the chat and
    // offers it first.
    final stored = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final answer =
        (stored['history'] as Map<String, dynamic>)['messages'][sent
                .assistantMessageId]
            as Map<String, dynamic>;
    answer['output'] = <Object>[Map<String, dynamic>.of(call)];
    await openInApp(chatId);
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;
    // Then the window's turn hears of it too.
    runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .singleWhere((s) => s.conversation?.id == chatId)
        .container
        .read(chatMessagesProvider.notifier)
        .updateMessageById(
          sent.assistantMessageId,
          (m) => m.copyWith(output: <Map<String, dynamic>>[call]),
        );

    await openInApp('chat-cellar', show: false);

    check(prompts.current(chatId)?.id).equals(offered.id);
  });

  test('a saved prompt a closed session offered goes once the app answers '
      'it on its own card', () async {
    const chatId = 'chat-porch';
    seed(chatId);
    seed('chat-cellar');
    await openInApp('chat-cellar', show: false);
    // A window's turn in the chat, in a scope of its own: the tool it calls
    // waits for approval, as the stream tells it and the server saves it.
    subscribeWindow(events, turns, 'window', const <String>[chatId]);
    final stream = owui.chats.holdStream = Completer<void>();
    final sent = await turns.send(
      const SendTurn(chatId: chatId, model: 'harbor-model', text: 'Paint?'),
    );
    await hears((e) => e.event == ConduitEvents.turnStarted);
    final call = <String, dynamic>{
      'type': 'function_call',
      'id': 'fc-paint',
      'call_id': 'call-paint',
      'name': 'paint_porch',
      'arguments': '{"colour":"green"}',
      'status': 'pending',
    };
    final scope = runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .singleWhere((s) => s.conversation?.id == chatId);
    scope.container
        .read(chatMessagesProvider.notifier)
        .updateMessageById(
          sent.assistantMessageId,
          (m) => m.copyWith(output: <Map<String, dynamic>>[call]),
        );
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;
    stream.complete();
    await hears(
      (e) =>
          e.event == ConduitEvents.turnCompleted &&
          e.payload['messageId'] == sent.assistantMessageId,
    );
    final stored = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final answer =
        (stored['history'] as Map<String, dynamic>)['messages'][sent
                .assistantMessageId]
            as Map<String, dynamic>;
    answer['output'] = <Object>[Map<String, dynamic>.of(call)];
    // The window's session lets go of the chat.
    turns.forgetIdle(chatId);
    check(
      runtime.container
          .read(chatSessionRegistryProvider)
          .scopes
          .where((s) => s.conversation?.id == chatId),
    ).isEmpty();

    // The app opens it and answers on its own card, as Flutter's does.
    await openInApp(chatId);
    check(prompts.current(chatId)?.id).equals(offered.id);
    final pending = findPendingOpenWebUiToolPrompt(
      runtime.container.read(chatMessagesProvider),
    )!;
    await resolvePersistedOpenWebUiPrompt(
      runtime.container,
      ownerConversationId: chatId,
      pending: pending,
      action: OpenWebUiToolCallAction.approve,
    );
    (answer['output'] as List).first
      ..['status'] = 'queued'
      ..['approved'] = true;

    await hears(prompted(chatId, (p) => p == null));
    check(prompts.current(chatId)).isNull();
    // The resumed answer ends before the test does.
    bool ended(EventEnvelope e) =>
        (e.event == ConduitEvents.turnCompleted ||
            e.event == ConduitEvents.turnFailed) &&
        e.payload['messageId'] == sent.assistantMessageId;
    await hears((e) => ended(e) && heard.where(ended).length >= 2);
  });

  test('a live prompt answered on the app\'s own card goes from the windows',
      () async {
    const chatId = 'chat-bin';
    seed(chatId);
    await openInApp(chatId);
    final answers = <Object?>[];
    confirmationIn(chatId, answers);
    final offered = ChatPromptState.fromJson(
      (await hears(prompted(chatId, (p) => p != null))).payload,
    ).prompt!;

    runtime.container
        .read(openWebUiLivePromptProvider.notifier)
        .decide(offered.id, false);

    await hears(prompted(chatId, (p) => p == null));
    check(answers).deepEquals(<Object?>[false]);
    final again = await prompts.decide(
      ChatPromptDecision(chatId: chatId, promptId: offered.id, approved: true),
    );
    check(again.accepted).isFalse();
  });

  test('signing out takes the open chat\'s prompts away', () async {
    const chatId = 'chat-shelf';
    seed(chatId, asking: true);
    await openInApp(chatId);
    await hears(prompted(chatId, (p) => p != null));

    await accounts.signOut(const AccountSignOut());

    await hears(prompted(chatId, (p) => p == null));
    check(prompts.current(chatId)).isNull();
    check(owui.chats.resolutions).isEmpty();
  });

  group('a question in the app\'s open chat', () {
    const questions = <String, dynamic>{
      'questions': <Object>[
        <String, dynamic>{
          'id': 'bed',
          'header': 'Bed',
          'question': 'Which bed gets the seeds?',
          'options': <Object>[
            <String, dynamic>{'label': 'North', 'description': 'More sun'},
            <String, dynamic>{'label': 'South', 'description': 'Less wind'},
          ],
        },
        <String, dynamic>{
          'id': 'rows',
          'header': 'Rows',
          'question': 'How many rows?',
          'options': <Object>[
            <String, dynamic>{'label': 'Two', 'description': 'A short bed'},
            <String, dynamic>{'label': 'Four', 'description': 'A full bed'},
          ],
        },
      ],
      'allow_other': true,
    };

    void asked(String chatId, List<Object?> answers) => runtime.container
        .read(openWebUiLivePromptProvider.notifier)
        .handleSocketRequest(
          conversationId: chatId,
          type: 'request:user_input',
          data: questions,
          acknowledge: answers.add,
        );

    test('asked live is answered once, with an option and the person\'s own '
        'words, as the app\'s card answers it', () async {
      const chatId = 'chat-beds';
      seed(chatId);
      await openInApp(chatId);
      final answers = <Object?>[];
      asked(chatId, answers);
      final offered = ChatPromptState.fromJson(
        (await hears(prompted(chatId, (p) => p != null))).payload,
      ).prompt!;
      check(offered.kind).equals(ChatPromptKind.askUser);
      check(offered.questions.map((q) => q.id)).deepEquals(['bed', 'rows']);

      final first = await prompts.answer(
        ChatPromptAnswer(
          chatId: chatId,
          promptId: offered.id,
          answers: const <ChatPromptAnswerItem>[
            ChatPromptAnswerItem(questionId: 'bed', optionIndex: 1),
            ChatPromptAnswerItem(questionId: 'rows', text: ' Three '),
          ],
        ),
      );
      check(first.accepted).isTrue();
      check(answers).length.equals(1);
      final sent = answers.single! as Map;
      check(sent['status']).equals('answered');
      check((sent['answers'] as Map)['bed']['option_index']).equals(1);
      check((sent['answers'] as Map)['rows']['text']).equals('Three');
      await hears(prompted(chatId, (p) => p == null));

      final again = await prompts.answer(
        ChatPromptAnswer(
          chatId: chatId,
          promptId: offered.id,
          answers: const <ChatPromptAnswerItem>[
            ChatPromptAnswerItem(questionId: 'bed', optionIndex: 0),
            ChatPromptAnswerItem(questionId: 'rows', optionIndex: 0),
          ],
        ),
      );
      check(again.accepted).isFalse();
      check(answers).length.equals(1);
    });

    test('asked live and declined is cancelled', () async {
      const chatId = 'chat-beds';
      seed(chatId);
      await openInApp(chatId);
      final answers = <Object?>[];
      asked(chatId, answers);
      final offered = ChatPromptState.fromJson(
        (await hears(prompted(chatId, (p) => p != null))).payload,
      ).prompt!;

      final declined = await prompts.decide(
        ChatPromptDecision(
          chatId: chatId,
          promptId: offered.id,
          approved: false,
        ),
      );
      check(declined.accepted).isTrue();
      check((answers.single! as Map)['status']).equals('cancelled');
      await hears(prompted(chatId, (p) => p == null));
    });

    test('saved in the answer is answered once on the server', () async {
      const chatId = 'chat-beds';
      seed(
        chatId,
        asking: true,
        call: <String, dynamic>{
          'type': 'function_call',
          'id': 'fc-ask',
          'call_id': 'call-ask',
          'name': 'ask_user',
          'arguments': jsonEncode(questions),
          'status': 'pending',
        },
      );
      await openInApp(chatId);
      final offered = ChatPromptState.fromJson(
        (await hears(prompted(chatId, (p) => p != null))).payload,
      ).prompt!;
      check(offered.kind).equals(ChatPromptKind.askUser);

      final first = await prompts.answer(
        ChatPromptAnswer(
          chatId: chatId,
          promptId: offered.id,
          answers: const <ChatPromptAnswerItem>[
            ChatPromptAnswerItem(questionId: 'bed', optionIndex: 0),
            ChatPromptAnswerItem(questionId: 'rows', optionIndex: 1),
          ],
        ),
      );
      check(first.accepted).isTrue();
      check(owui.chats.resolutions).deepEquals(<String>['$chatId/a-shelf']);
      final stored =
          owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
      final answer =
          (stored['history'] as Map<String, dynamic>)['messages']['a-shelf']
              as Map<String, dynamic>;
      (answer['output'] as List).first['status'] = 'completed';
      await hears(prompted(chatId, (p) => p == null));
      final again = await prompts.answer(
        ChatPromptAnswer(
          chatId: chatId,
          promptId: offered.id,
          answers: const <ChatPromptAnswerItem>[
            ChatPromptAnswerItem(questionId: 'bed', optionIndex: 0),
            ChatPromptAnswerItem(questionId: 'rows', optionIndex: 1),
          ],
        ),
      );
      check(again.accepted).isFalse();
      check(owui.chats.resolutions).length.equals(1);
      // The resumed answer ends before the test does.
      await hears(
        (e) =>
            (e.event == ConduitEvents.turnCompleted ||
                e.event == ConduitEvents.turnFailed) &&
            e.payload['messageId'] == 'a-shelf',
      );
    });
  });

  test('nothing is answered when the window goes', () async {
    const chatId = 'chat-gate';
    seed(chatId);
    await openInApp(chatId);
    final answers = <Object?>[];
    confirmationIn(chatId, answers);
    await hears(prompted(chatId, (p) => p != null));

    // The window closes as a session ends: the broker settles what it
    // holds with its defaults, and the prompt is not among them.
    events.detach('window');
    ui.onWindowsChanged();

    check(answers).isEmpty();
    check(
      runtime.container.read(openWebUiLivePromptProvider)?.prompt.title,
    ).equals('Empty the bin?');
  });
}
