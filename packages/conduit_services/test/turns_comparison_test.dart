@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/chat/utils/openwebui_tasks.dart'
    show kOpenWebUiTasksMetadataKey;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        modelsProvider,
        openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

void main() {
  for (final shown in [0, 1]) {
    test(
      'comparison settles when the server reloads slot $shown as the current answer',
      () async {
        final dir = Directory.systemTemp.createTempSync('comparison');
        addTearDown(() => dir.delete(recursive: true));
        final runtime = await startTestCore(dir);
        addTearDown(runtime.dispose);
        final events = EventBus();
        final heard = <EventEnvelope>[];
        events.attach('window', heard.add);
        final turns = TurnsService(
          runtime.container,
          events,
          followsAppChat: true,
        );
        addTearDown(turns.dispose);
        final now = DateTime.utc(2026, 1, 1);
        final question = ChatMessage(
          id: 'question',
          role: 'user',
          timestamp: now,
          content: 'Trees',
        );
        ChatMessage answer(int slot) => ChatMessage(
          id: 'slot-$slot',
          role: 'assistant',
          timestamp: now,
          content: 'Part',
          isStreaming: true,
          model: 'lab/model-$slot',
          metadata: {
            'parentId': question.id,
            kMessageModelIdxMetadataKey: slot,
          },
        );
        final chat = Conversation(
          id: 'wood',
          title: 'Garden',
          createdAt: now,
          updatedAt: now,
          messages: [question],
        );
        runtime.container.read(activeConversationProvider.notifier).set(chat);
        subscribeWindow(events, turns, 'window', [chat.id]);
        final notifier = runtime.container.read(chatMessagesProvider.notifier);
        notifier.setMessages([question, answer(0), answer(1)]);
        expect(turns.isRunning(chat.id), isTrue);
        // Each column by the core's rule, as it is named once it is stored.
        expect(
          heard
              .firstWhere((e) => e.event == ConduitEvents.turnStarted)
              .payload['displayNames'],
          {'slot-0': 'model-0', 'slot-1': 'model-1'},
        );
        final other = 1 - shown;
        void reload({required bool writing, bool shownWriting = false}) {
          notifier.setMessages([
            question,
            answer(shown).copyWith(
              isStreaming: false,
              content: shownWriting ? 'Part' : 'Tree $shown',
              metadata: {
                ...?answer(shown).metadata,
                if (writing)
                  kMessageUnfinishedAnswersMetadataKey: [
                    'slot-$other',
                    if (shownWriting) 'slot-$shown',
                  ],
              },
              versions: [
                ChatMessageVersion(
                  id: 'slot-$other',
                  timestamp: now,
                  modelIdx: other,
                  model: 'lab/retired',
                  modelName: 'Old Helper',
                  content: writing ? 'Part' : 'Tree $other',
                ),
              ],
            ),
          ]);
        }

        reload(writing: true, shownWriting: true);
        expect(
          heard.where((e) => e.event == ConduitEvents.turnCompleted),
          isEmpty,
        );
        // The column that ended says so by itself, the chat still answering.
        reload(writing: true);
        expect(turns.isRunning(chat.id), isTrue);
        // Folded into a version, the other column goes by the name it stored.
        expect(turns.writtenNames(chat.id), {
          'slot-$shown': 'model-$shown',
          'slot-$other': 'Old Helper',
        });
        List<Object?> ids(List<EventEnvelope> to, String event) => [
          for (final e in to)
            if (e.event == event) e.payload['messageId'],
        ];
        expect(ids(heard, ConduitEvents.turnCompleted), ['slot-$shown']);
        expect(ids(heard, ConduitEvents.turnFinished), isEmpty);
        // A window that opens the chat now hears which column is over.
        final late = <EventEnvelope>[];
        events.attach('late', late.add);
        subscribeWindow(events, turns, 'late', [chat.id]);
        expect(ids(late, ConduitEvents.turnStarted), ['slot-0']);
        expect(ids(late, ConduitEvents.turnDelta), ['slot-$other']);
        expect(
          late
              .firstWhere((e) => e.event == ConduitEvents.turnStarted)
              .payload['over'],
          ['slot-$shown'],
        );
        expect(ids(late, ConduitEvents.turnCompleted), ['slot-$shown']);
        heard.removeWhere((e) => e.event != ConduitEvents.turnCompleted);
        reload(writing: false);
        expect(ids(heard, ConduitEvents.turnFinished), ['slot-0']);
        expect(ids(heard, ConduitEvents.turnBlocks), [
          'slot-$other',
        ], reason: 'nothing more of the column already over');
        expect(turns.isRunning(chat.id), isFalse);
        final ended = heard.where(
          (e) => e.event == ConduitEvents.turnCompleted,
        );
        expect(
          ended.map((e) => e.payload['text']),
          unorderedEquals(['Tree 0', 'Tree 1']),
        );
      },
    );
  }

  /// A comparison of two columns in the app's open chat, still being written:
  /// what a window hears of it, and its first answer.
  Future<
    ({
      TurnsService turns,
      CoreRuntime runtime,
      void Function(String window, void Function(EventEnvelope) hears) follow,
      List<EventEnvelope> heard,
      void Function(ChatMessage first, ChatMessage second) show,
      ChatMessage Function(int slot) answer,
    })
  >
  comparing({bool followed = true}) async {
    final dir = Directory.systemTemp.createTempSync('comparison');
    addTearDown(() => dir.delete(recursive: true));
    final runtime = await startTestCore(dir);
    addTearDown(runtime.dispose);
    final events = EventBus();
    final heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    final turns = TurnsService(runtime.container, events, followsAppChat: true);
    addTearDown(turns.dispose);
    final now = DateTime.utc(2026, 1, 1);
    final question = ChatMessage(
      id: 'question',
      role: 'user',
      timestamp: now,
      content: 'Trees',
    );
    ChatMessage answer(int slot) => ChatMessage(
      id: 'slot-$slot',
      role: 'assistant',
      timestamp: now,
      content: 'Part',
      isStreaming: true,
      model: 'model-$slot',
      metadata: {'parentId': question.id, kMessageModelIdxMetadataKey: slot},
    );
    final app = runtime.container;
    app
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'wood',
            title: 'Garden',
            createdAt: now,
            updatedAt: now,
            messages: [question],
          ),
        );
    if (followed) subscribeWindow(events, turns, 'window', ['wood']);
    void show(ChatMessage first, ChatMessage second) => app
        .read(chatMessagesProvider.notifier)
        .setMessages([question, first, second]);
    show(answer(0), answer(1));
    if (followed) expect(turns.isRunning('wood'), isTrue);
    return (
      follow: (String window, void Function(EventEnvelope) hears) {
        if (window != 'window') events.attach(window, hears);
        subscribeWindow(events, turns, window, ['wood']);
      },
      turns: turns,
      runtime: runtime,
      heard: heard,
      show: show,
      answer: answer,
    );
  }

  List<Object?> told(List<EventEnvelope> heard, String event, String field) => [
    for (final e in heard)
      if (e.event == event) e.payload[field],
  ];

  // The server writes on in a column whose call waits for the user, or was
  // just answered, though it does not look written.
  const call = <String, dynamic>{
    'type': 'function_call',
    'call_id': 'call-dust',
    'name': 'dust_shelf',
    'arguments': '{}',
  };
  for (final (label, output) in [
    (
      'waits',
      [
        {...call, 'status': 'pending'},
      ],
    ),
    (
      'was answered',
      [
        {...call, 'status': 'completed'},
        {'type': 'function_call_output', 'call_id': 'call-dust'},
      ],
    ),
    (
      'was refused',
      [
        {...call, 'status': 'rejected'},
      ],
    ),
  ]) {
    test('a first column whose tool call $label ends with the comparison, '
        'any other on its own', () async {
      final c = await comparing();
      final first = c.answer(0).copyWith(isStreaming: false, output: output);
      c.show(first, c.answer(1));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), isEmpty);
      final late = <EventEnvelope>[];
      c.follow('late', late.add);
      expect(told(late, ConduitEvents.turnStarted, 'over'), [isEmpty]);

      final whole = first.copyWith(content: 'Part, and the shelf is dusted.');
      c.show(whole, c.answer(1).copyWith(isStreaming: false, output: output));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), [
        'slot-1',
        'slot-0',
      ]);
      expect(
        told(c.heard, ConduitEvents.turnCompleted, 'text').last,
        'Part, and the shelf is dusted.',
      );
      expect(c.turns.isRunning('wood'), isFalse);
    });
  }

  test(
    'a first column\'s token counts that come after its end are told',
    () async {
      final c = await comparing();
      final over = c.answer(0).copyWith(isStreaming: false);
      c.show(over, c.answer(1));
      c.show(over.copyWith(usage: {'total_tokens': 7}), c.answer(1));
      // Read again with the same counts: nothing new.
      c.show(over.copyWith(usage: {'total_tokens': 7}), c.answer(1));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'usage'), [
        null,
        {'total_tokens': 7},
      ]);
    },
  );

  test('a first column whose text or error comes after its end is told again, '
      'and the turn ends by its message', () async {
    final c = await comparing();
    final over = c.answer(0).copyWith(isStreaming: false, content: '');
    c.show(over, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['']);
    // The same message read again says nothing new.
    c.show(over.copyWith(), c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['']);

    final recovered = over.copyWith(content: 'Tree 0');
    c.show(recovered, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['', 'Tree 0']);

    final failed = recovered.copyWith(
      error: const ChatMessageError(content: 'The model is busy.'),
    );
    c.show(failed, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnFailed, 'partialText'), ['Tree 0']);

    // A window that comes now is told how it ended, not as if it were still
    // being written.
    final late = <EventEnvelope>[];
    c.follow('late', late.add);
    final own = [
      for (final e in late)
        if (e.payload['messageId'] == 'slot-0') e,
    ];
    expect(own.map((e) => e.event), [
      ConduitEvents.turnStarted,
      ConduitEvents.turnBlocks,
      ConduitEvents.turnFailed,
    ]);
    expect(own.last.payload['partialText'], 'Tree 0');

    c.show(failed, c.answer(1).copyWith(isStreaming: false));
    expect(told(c.heard, ConduitEvents.turnFinished, 'ok'), [false]);
    expect(told(c.heard, ConduitEvents.turnFailed, 'messageId'), ['slot-0']);
  });

  test('a column already over tells what the server adds to it or takes back, '
      'also to a window that comes later', () async {
    final c = await comparing();
    const status = ChatStatusUpdate(description: 'Read the shelf', done: true);
    final over = c
        .answer(1)
        .copyWith(
          isStreaming: false,
          content: 'Tree 1',
          statusHistory: const [status],
          error: const ChatMessageError(content: 'The model is busy.'),
        );
    c.show(c.answer(0), over);
    c.show(c.answer(0), over.copyWith());
    expect(told(c.heard, ConduitEvents.turnFailed, 'messageId'), ['slot-1']);

    final whole = over.copyWith(
      error: null,
      sources: const [ChatSourceReference(id: 'oak', title: 'Oak')],
    );
    c.show(c.answer(0), whole);
    c.show(c.answer(0), whole.copyWith());
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-1']);

    // As the server's copy keeps it: a version, which has no status lines.
    c.show(
      c
          .answer(0)
          .copyWith(
            versions: [
              ChatMessageVersion(
                id: 'slot-1',
                timestamp: whole.timestamp,
                modelIdx: 1,
                content: 'Tree 1',
                sources: whole.sources,
              ),
            ],
          ),
      c.answer(0),
    );
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-1']);

    final late = <EventEnvelope>[];
    c.follow('late', late.add);
    final own = [
      for (final e in late)
        if (e.payload['messageId'] == 'slot-1') e,
    ];
    expect(own.map((e) => e.event), [
      ConduitEvents.turnBlocks,
      ConduitEvents.turnCompleted,
    ]);
    expect([
      for (final b in own.first.payload['blocks'] as List) (b as Map)['kind'],
    ], containsAll(<String>['status', 'sources']));
  });

  for (final finished in [false, true]) {
    for (final (what, last, told) in [
      ('changed', 'completed', ['completed']),
      ('removed', null, <String>[]),
    ]) {
      test('a window that comes ${finished ? 'after a comparison' : 'later'} '
          'gets no task list from when the first column ended: it was $what '
          'since', () async {
        final c = await comparing();
        final app = c.runtime.container;
        void tasks(String? status) {
          final chat = app.read(activeConversationProvider)!;
          app
              .read(activeConversationProvider.notifier)
              .set(
                chat.copyWith(
                  metadata: {
                    if (status != null)
                      kOpenWebUiTasksMetadataKey: [
                        {'id': 't1', 'content': 'Plant', 'status': status},
                      ],
                  },
                ),
              );
        }

        tasks('pending');
        final first = c.answer(0).copyWith(isStreaming: false);
        c.show(first, c.answer(1));
        tasks(last);
        if (finished) c.show(first, c.answer(1).copyWith(isStreaming: false));
        expect(c.turns.isRunning('wood'), !finished);
        final late = <EventEnvelope>[];
        c.follow('late', late.add);
        final blocks = late.firstWhere(
          (e) =>
              e.event == ConduitEvents.turnBlocks &&
              e.payload['messageId'] == 'slot-0',
        );
        expect([
          for (final task in blocks.payload['tasks'] as List)
            (task as Map)['status'],
        ], told);
      });
    }
  }

  test('a comparison without a task list says nothing of one to a window '
      'that comes later', () async {
    final c = await comparing();
    c.show(c.answer(0).copyWith(isStreaming: false), c.answer(1));
    final late = <EventEnvelope>[];
    c.follow('late', late.add);
    expect(told(late, ConduitEvents.turnBlocks, 'tasks'), everyElement(isNull));
  });

  test('the first window to follow a comparison hears the end of a column '
      'already over once', () async {
    final c = await comparing(followed: false);
    c.show(
      c.answer(0).copyWith(isStreaming: false, content: 'Tree 0'),
      c.answer(1),
    );
    c.follow('window', (_) {});
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-0']);
    expect(told(c.heard, ConduitEvents.turnDelta, 'messageId'), [
      'slot-1',
    ], reason: 'nothing of it as if it were still being written');
    // It did not wait for that one, and is told so with the start.
    expect(told(c.heard, ConduitEvents.turnStarted, 'over'), [
      ['slot-0'],
    ]);
  });

  test('an account change tells the end of every column still being written, '
      'and of none twice', () async {
    final c = await comparing();
    c.show(
      c.answer(0).copyWith(isStreaming: false, content: 'Tree 0'),
      c.answer(1),
    );
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-0']);
    final app = c.runtime.container;
    app.invalidate(openWebUiAuthSessionEpochProvider);
    app.read(openWebUiAuthSessionEpochProvider);
    await pumpEventQueue();
    expect(told(c.heard, ConduitEvents.turnFailed, 'messageId'), ['slot-1']);
    expect(told(c.heard, ConduitEvents.turnFinished, 'messageId'), ['slot-0']);
  });

  test('Regenerate With runs a comparison\'s answer on the model it names, '
      'and a Regenerate after it on the answer\'s own', () async {
    final dir = Directory.systemTemp.createTempSync('comparison');
    addTearDown(() => dir.delete(recursive: true));
    final runtime = await startTestCore(dir);
    addTearDown(runtime.dispose);
    final app = runtime.container;
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const ['oak', 'elm', 'yew'];
    final events = EventBus();
    final turns = TurnsService(app, events);
    addTearDown(turns.dispose);
    final accounts = AccountsService(app, events: events, turns: turns);
    addTearDown(accounts.dispose);
    final auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Garden', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final account = (await accounts.list()).activeAccountId;
    final ready = Completer<void>();
    final watch = app.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == account && !ready.isCompleted) ready.complete();
      },
      fireImmediately: true,
    );
    await ready.future;
    watch.close();
    await app.read(modelsProvider.future);

    Map<String, dynamic> stored(String id, Map<String, dynamic> more) => {
      'id': id,
      'parentId': null,
      'childrenIds': <String>[],
      'content': id,
      'timestamp': 1764000000,
      ...more,
    };
    owui.chats.seed('wood', userId: 'user-ada', title: 'Garden');
    (owui.chats.stored['wood']!['chat']
        as Map<String, dynamic>)['history'] = <String, dynamic>{
      'currentId': 'a1',
      'messages': {
        'q': stored('q', {
          'role': 'user',
          'models': ['oak', 'elm'],
          'childrenIds': ['a0', 'a1'],
        }),
        for (final (slot, model) in ['oak', 'elm'].indexed)
          'a$slot': stored('a$slot', {
            'role': 'assistant',
            'parentId': 'q',
            'model': model,
            'modelIdx': slot,
            'done': true,
          }),
      },
    };
    await app.read(syncEngineProvider.notifier).pullChatNow('wood');

    Future<(String, Object?)> again(String answer, {String? model}) async {
      final sent = await turns.regenerate(
        RegenerateTurn(chatId: 'wood', messageId: answer, model: model),
      );
      await turns.settled('wood');
      return (
        sent.assistantMessageId,
        owui.chats.completions.last['model'],
      );
    }

    final (named, asked) = await again('a1', model: 'yew');
    expect(asked, 'yew');
    expect((await again(named)).$2, 'yew');
    expect(owui.chats.completions, hasLength(2));
  });
}
