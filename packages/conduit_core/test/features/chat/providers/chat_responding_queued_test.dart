import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show AnswerState;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/seed_turns.dart';

ChatMessage _question(String id) => ChatMessage(
  id: id,
  role: 'user',
  content: 'And the beans?',
  timestamp: DateTime(2026),
);

ChatMessage _answer(String id, {String? author, String? task}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: '',
  timestamp: DateTime(2026),
  isStreaming: true,
  metadata: {
    kMessageAuthorIdMetadataKey: ?author,
    'taskId': ?task,
    if (task != null) 'taskConversationId': 'c1',
  },
);

Conversation _chat(
  String id, [
  ChatStorageKind storage = ChatStorageKind.openWebUi,
]) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Seeds',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
    messages: const [],
  ),
  storage,
);

// Whether an answer is being written goes by its request in the outbox: the
// placeholder keeps `isStreaming` all along.
void main() {
  late AppDatabase db;
  late ProviderContainer container;
  ApiService? api;

  ProviderContainer app({
    bool seeded = true,
    Map<String, AnswerState>? knows,
  }) => ProviderContainer(
    overrides: [
      if (knows != null) openChatAnswersProvider.overrideWithValue(knows),
      ...openWebUiStorageOpenOverrides(database: db),
      currentUserProvider2.overrideWithValue(
        const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
      ),
      if (seeded) chatMessagesProvider.overrideWith(_Seeded.new),
      isOnlineProvider.overrideWith((ref) => true),
      apiServiceProvider.overrideWith((ref) => api),
    ],
  );

  setUp(() {
    api = null;
    db = AppDatabase(NativeDatabase.memory());
    container = app();
    container
      ..listen(isChatRespondingProvider, (_, _) {})
      ..listen(composerBusyFactsProvider, (_, _) {});
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
  });

  void open(String chatId) =>
      container.read(activeConversationProvider.notifier).set(_chat(chatId));

  void show(List<ChatMessage> messages) =>
      container.read(chatMessagesProvider.notifier).setMessages(messages);

  // The cases every UI with a copy of the rule runs.
  final shared = jsonDecode(
    File('test/fixtures/transcript/answer_owed.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final one in (shared['cases'] as List).cast<Map<String, dynamic>>()) {
    test('an answer is ${one['owed'] == true ? '' : 'not '}owed when '
        '${one['name']}', () {
      final ended = one['ended'] as List? ?? const [];
      final waiting = <String, AnswerState>{};
      final messages = <ChatMessage>[];
      for (final answer in (one['answers'] as List).cast<Map>()) {
        messages.add(_question('q-${answer['id']}'));
        for (final column in [answer, ...?answer['columns'] as List?]) {
          final id = column['id'] as String;
          if (column['leftOver'] == true) {
            messages.last = messages.last.copyWith(
              metadata: {
                kMessageUnfinishedAnswersMetadataKey: [id],
              },
            );
            continue;
          }
          messages.add(
            _answer(id).copyWith(
              isStreaming: column['streaming'] == true && !ended.contains(id),
            ),
          );
          if (column['waits'] == true) waiting[id] = AnswerState.waiting;
        }
      }
      final container = app(knows: waiting);
      addTearDown(container.dispose);
      container.read(activeConversationProvider.notifier).set(_chat('c1'));
      container.read(chatMessagesProvider.notifier).setMessages(messages);
      check(container.read(isChatStreamingProvider))
          .equals(one['writing'] as bool);
      check(container.read(isChatAnswerOwedProvider))
          .equals(one['owed'] as bool);
    });
  }

  void serverAt(_Server server) {
    final client = ApiService(
      serverConfig: const ServerConfig(
        id: 's',
        name: 'Marsh',
        url: 'https://marsh.invalid',
      ),
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = server;
    client.dio.interceptors.clear();
    addTearDown(client.dispose);
    api = client;
    container.invalidate(apiServiceProvider);
  }

  Future<int> request(String answerId, {bool submitted = false}) =>
      db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: RequestCompletionPayload(
          assistantMessageId: answerId,
          model: 'm',
          submitted: submitted,
        ).toJson(),
      );

  Future<void> claim() =>
      db.outboxDao.claimNextRunnable(nowEpochSeconds: 100, busyChatIds: {});

  Future<void> failed(int seq) => db.outboxDao.markFailedRetryable(
    seq,
    error: 'timeout',
    nextAttemptAt: 101,
  );

  Future<void> offline(String answerId) async => db.outboxDao
      .markOfflineDeferred(await request(answerId), nextAttemptAt: 90);

  ({bool responding, bool stop}) shown() => (
    responding: container.read(isChatRespondingProvider),
    stop: composerBusyActions(
      container.read(composerBusyFactsProvider),
      typed: false,
    ).stop,
  );

  const waiting = (responding: false, stop: false);
  const written = (responding: true, stop: true);

  for (final (name, submitted, step, expected)
      in <
        (
          String,
          bool,
          Future<void> Function(int seq),
          ({bool responding, bool stop}),
        )
      >[
        ('on its way', false, (_) async {}, written),
        ('being sent', false, (_) => claim(), written),
        // Its banner, and Cancel, come with the second failure: until then
        // Stop takes it back.
        ('to be tried again', false, (seq) => failed(seq), written),
        (
          'twice failed',
          false,
          (seq) async {
            await failed(seq);
            await failed(seq);
          },
          waiting,
        ),
        (
          'offline',
          false,
          (seq) => db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 130),
          waiting,
        ),
        (
          'given up on',
          false,
          (seq) => db.outboxDao.markParked(seq, error: 'refused'),
          waiting,
        ),
        ('accepted, as after a restart', true, (_) async {}, written),
        ('gone', false, (seq) => db.outboxDao.markDone(seq), written),
      ]) {
    test('an answer whose request is $name is '
        '${expected.stop ? '' : 'not '}being written', () async {
      open('c1');
      show([_answer('a1')]);
      await step(await request('a1', submitted: submitted));
      await pumpEventQueue();

      check(container.read(isChatAnswerOwedProvider)).isTrue();
      check(shown()).equals(expected);
      // The words typed meanwhile go out behind one that waits, and are not
      // sent past one being written.
      check(
        composerBusyActions(
          container.read(composerBusyFactsProvider),
          typed: true,
        ).returnKey,
      ).equals(
        expected == waiting
            ? ComposerBusyReturn.send
            : ComposerBusyReturn.nothing,
      );
    });
  }

  test(
    'an answer behind a save of its chat waits once the save does',
    () async {
      open('c1');
      show([_answer('a1')]);
      final save = await db.outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: const {},
      );
      await request('a1');
      await claim();
      await pumpEventQueue();
      check(shown()).equals(written);

      await db.outboxDao.markOfflineDeferred(save, nextAttemptAt: 90);
      await pumpEventQueue();
      check(shown()).equals(waiting);
    },
  );

  test('an answer of a chat kept on this device is shown being written '
      'before the outbox is read', () {
    container
        .read(activeConversationProvider.notifier)
        .set(_chat('c1', ChatStorageKind.directLocal));
    show([_answer('a1')]);
    check(shown()).equals(written);
  });

  for (final from in ['c0', null]) {
    test('a chat opened from ${from ?? 'the new-chat page'} with an answer '
        'waiting offers no Stop from the start', () async {
      await offline('a1');
      if (from != null) open(from);
      await pumpEventQueue();

      open('c1');
      show([_answer('a1')]);
      check(shown()).equals(waiting);
      await pumpEventQueue();
      check(shown()).equals(waiting);
    });
  }

  test('a new chat\'s answer keeps its Stop as the chat gets its ids, and '
      'as its request is queued and sent', () async {
    final seen = <bool>{};
    container.listen(isOwnChatStreamingProvider, (_, own) => seen.add(own));
    await pumpEventQueue();
    show([_answer('a1')]);
    await pumpEventQueue();
    check(shown()).equals(written);
    seen.clear();

    open('local:1');
    await pumpEventQueue();
    await request('a1');
    await pumpEventQueue();
    open('c1');
    await pumpEventQueue();
    await claim();
    await pumpEventQueue();
    check(shown()).equals(written);
    check(seen).isEmpty();
  });

  test(
    'a question the server holds leaves the answer it waits for its Stop',
    () async {
      ChatMessage held(String id) =>
          _question(id)
              .copyWith(metadata: {kMessageHeldByServerMetadataKey: true});
      final running = _answer('a1');
      final ended = running.copyWith(isStreaming: false);
      open('c1');
      for (final (messages, expected) in [
        ([running, held('q2')], written),
        ([running, held('q2'), held('q3')], written),
        ([ended, held('q2')], waiting),
        // Not held, it has been answered or sent on: that answer counts then.
        ([running, _question('q2')], waiting),
      ]) {
        show(messages);
        await pumpEventQueue();
        check(shown()).equals(expected);
        check(
          storedReplyFacts(
            messages,
            userId: 'me',
            ownerId: 'me',
            states: const {},
          ),
        ).equals((answering: expected.responding, stop: expected.stop));
      }
    },
  );

  test('another person\'s running answer is not this account\'s to stop, with '
      'one of its own waiting beside it', () async {
    open('c1');
    for (final messages in [
      [_answer('a1', author: 'me'), _answer('b1', author: 'bo')],
      [_answer('b1', author: 'bo'), _answer('a1', author: 'me')],
    ]) {
      await db.delete(db.outboxOps).go();
      await offline('a1');
      show(messages);
      await pumpEventQueue();
      check(shown()).equals((responding: true, stop: false));

      await claim();
      await pumpEventQueue();
      check(shown()).equals(written);
    }
  });

  test('this account\'s running answer keeps its Stop with another person\'s '
      'after it, in a stored chat too', () async {
    final messages = [
      _answer('a1', author: 'me'),
      _question('q2'),
      _answer('b2', author: 'bo'),
    ];
    for (final (state, stop) in [
      (AnswerState.written, true),
      (AnswerState.waiting, false),
    ]) {
      check(
        storedReplyFacts(
          messages,
          userId: 'me',
          ownerId: 'me',
          states: {'a1': state},
        ),
      ).equals((answering: true, stop: stop));
    }
  });

  for (final submitted in [false, true]) {
    test('an answer a waiting one follows is being written once its request '
        '${submitted ? 'was accepted, as after a restart' : 'goes'}, and is '
        'the one Stop stops', () async {
      if (submitted) {
        await request('a1', submitted: true);
      } else {
        await offline('a1');
      }
      await request('a2');
      open('c1');
      show([_answer('a1'), _question('q2'), _answer('a2')]);
      await pumpEventQueue();
      if (!submitted) {
        check(shown()).equals(waiting);
        await claim();
        await pumpEventQueue();
      }
      check(shown()).equals(written);
      check(
        answersBeingWritten(
          container.read(chatMessagesProvider),
          container.read(openChatAnswersProvider)!,
        ).map((answer) => answer.id),
      ).deepEquals(['a1']);
    });
  }

  for (final columns in [false, true]) {
    ChatMessage column(String id, int index) => _answer(id).copyWith(
      metadata: {
        kMessageModelIdxMetadataKey: index,
        'parentId': 'first-question',
      },
    );
    test(
      'an answer a message follows ends on the page once its request is done, '
      'beside the other model\'s'
      '${columns ? ', each in its own column' : ''}',
      () async {
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'c1',
                title: 'Seeds',
                createdAt: 1,
                updatedAt: 1,
                currentMessageId: const Value('second-question'),
                bodySynced: const Value(true),
              ),
            );
        await seedFollowedAnswer(db, 'c1', 'a1', other: 'b1');
        final seq = await request('a1', submitted: true);
        // The page, whose message box has the outbox read.
        final page = app(seeded: false);
        addTearDown(page.dispose);
        page.listen(chatMessagesProvider, (_, _) {});
        page.listen(composerBusyFactsProvider, (_, _) {});
        page
            .read(activeConversationProvider.notifier)
            .set(
              _chat('c1').copyWith(
                messages: [
                  _question('q1'),
                  if (columns) ...[
                    column('a1', 0),
                    column('b1', 1).copyWith(isStreaming: false),
                  ] else
                    _answer('a1'),
                  _question('q2'),
                ],
              ),
            );
        await pumpEventQueue();
        check(page.read(chatMessagesProvider).any((m) => m.id == 'b1'))
            .equals(columns);
        ChatMessage answer() =>
            page.read(chatMessagesProvider).singleWhere((m) => m.id == 'a1');
        check(answer().isStreaming).isTrue();

        // Its row stays as it is, so nothing but the request's end tells of it.
        final ended = Completer<void>();
        page.listen(chatMessagesProvider, (_, _) {
          if (!answer().isStreaming && !ended.isCompleted) ended.complete();
        });
        await db.outboxDao.markDone(seq);
        await ended.future;
        check(answer().versions.map((v) => (v.id, v.content)))
            .deepEquals([if (!columns) ('b1', 'In April.')]);
        check(page.read(chatMessagesProvider).any((m) => m.id == 'b1'))
            .equals(columns);
      },
    );
  }

  test('a refused Stop of an answer a waiting one follows is asked again, and '
      'stops its task', () async {
    final server = _Server()
      ..away = true
      ..tasks = ['task-1'];
    serverAt(server);
    await request('a1', submitted: true);
    await offline('a2');
    open('c1');
    show([_answer('a1', task: 'task-1'), _question('q2'), _answer('a2')]);
    await pumpEventQueue();
    check(await container.read(stopGenerationSettledProvider)()).isFalse();

    server.away = false;
    check(await container.read(stopOpenWebUiMainResponseProvider)()).isTrue();
    check(server.chatStops).equals(1);
  });

  /// The requests of the chat, by answer: whether each was stopped.
  Future<Map<String, bool>> requests() async => {
    for (final op in await db.outboxDao.chatQueueWithCompletions('c1'))
      if (jsonDecode(op.payload) case final Map<String, dynamic> payload)
        payload['assistantMessageId'] as String: payload['stopped'] == true,
  };

  final twoTurns = [
    _answer('a1', task: 'task-1'),
    _question('q2'),
    _answer('a2'),
  ];

  for (final runs in [true, false]) {
    test('Stop before the outbox was read stops '
        '${runs ? 'the answer that runs, not' : 'nothing, and keeps'} the ones '
        'that wait', () async {
      serverAt(_Server());
      runs ? await request('a1', submitted: true) : await offline('a1');
      await offline('a2');
      final page = app();
      addTearDown(page.dispose);
      page.listen(openChatAnswersProvider, (_, _) {});
      page.read(activeConversationProvider.notifier).set(_chat('c1'));
      page.read(chatMessagesProvider.notifier).setMessages(twoTurns);
      check(page.read(openChatAnswersProvider)).isNull();

      await page.read(stopGenerationSettledProvider)();
      check(await requests()).deepEquals({'a1': runs, 'a2': false});
      check([
        for (final message in page.read(chatMessagesProvider))
          if (message.isStreaming) message.id,
      ]).deepEquals([if (!runs) 'a1', 'a2']);
    });
  }

  for (final (name, step, followed, left) in [
    ('was not sent', (int _) async {}, false, ['q1', 'a0', 'q2']),
    ('is being sent', (int _) => claim(), false, ['q1', 'a0', 'q2', 'a1']),
    (
      'was not sent, with a message behind it',
      (int _) async {},
      true,
      ['q1', 'a0', 'q2', 'a1', 'q3'],
    ),
  ]) {
    test('Stop of an answer whose request $name leaves on the page what it '
        'leaves in the store', () async {
      serverAt(_Server());
      final parents = {
        'q1': null,
        'a0': 'q1',
        'q2': 'a0',
        'a1': 'q2',
        if (followed) 'q3': 'a1',
      };
      final shownMessages = [
        for (final MapEntry(key: id, value: parent) in parents.entries)
          (id.startsWith('q') ? _question(id) : _answer(id)).copyWith(
            content: id == 'a1' ? '' : 'Rows of $id',
            isStreaming: id == 'a1',
            metadata: {'parentId': ?parent},
          ),
      ];
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'c1',
              title: 'Seeds',
              createdAt: 1,
              updatedAt: 1,
              currentMessageId: Value(shownMessages.last.id),
              bodySynced: const Value(true),
            ),
          );
      for (final (index, message) in shownMessages.indexed) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: message.id,
                chatId: 'c1',
                parentId: Value(parents[message.id]),
                role: message.role,
                content: message.content,
                createdAt: index,
                orderIndex: index,
                payload: jsonEncode({
                  'id': message.id,
                  'role': message.role,
                  'parentId': parents[message.id],
                  'content': message.content,
                }),
              ),
            );
      }
      final seq = await request('a1');
      open('c1');
      show(shownMessages);
      await step(seq);
      await pumpEventQueue();

      check(await container.read(stopGenerationSettledProvider)()).isTrue();

      final stored = await db.select(db.messages).get();
      check({for (final row in stored) row.id}).deepEquals(left.toSet());
      for (final messages in [
        container.read(chatMessagesProvider),
        if (!left.contains('a1'))
          container.read(activeConversationProvider)!.messages,
      ]) {
        check([for (final message in messages) message.id]).deepEquals(left);
        check(messages.any((message) => message.isStreaming)).isFalse();
      }
    });
  }

  test('Stop leaves the next request alone when the answer it stops ends '
      'before the chat is free', () async {
    serverAt(_Server());
    final running = await request('a1', submitted: true);
    await request('a2');
    open('c1');
    show(twoTurns);
    await pumpEventQueue();
    check(shown()).equals(written);

    final busy = Completer<void>();
    final other = container
        .read(chatLocksProvider)
        .runExclusive('c1', () => busy.future);
    final stopping = container.read(stopGenerationSettledProvider)();
    await db.outboxDao.markDone(running);
    // It is the next one's turn, and no longer one that waits.
    await claim();
    await pumpEventQueue();
    busy.complete();
    await other;
    await stopping;
    check(await requests()).deepEquals({'a2': false});
  });

  test('one answer is stopped by its id, by the outbox as it is now, and no '
      'other in its place', () async {
    serverAt(_Server());
    await offline('a1');
    await offline('a2');
    await claim();
    // The page has not heard yet that the first was taken up.
    final page = app(
      knows: {'a1': AnswerState.waiting, 'a2': AnswerState.waiting},
    );
    addTearDown(page.dispose);
    page.read(activeConversationProvider.notifier).set(_chat('c1'));
    page.read(chatMessagesProvider.notifier).setMessages(twoTurns);
    final stop = page.read(stopAnswerProvider);
    check(await stop('a2')).isNull();
    check(await requests()).deepEquals({'a1': false, 'a2': false});
    check(await stop('a1')).isNotNull();
    check(await requests()).deepEquals({'a1': true, 'a2': false});
  });

  for (final (name, stop) in [
    ('Stop', stopGenerationSettledProvider),
    ('Stop & Send', stopOpenWebUiMainResponseProvider),
  ]) {
    test('$name ends this account\'s answer and its request, though another '
        'person\'s runs after it', () async {
      serverAt(_Server()..tasks = ['task-1']);
      await request('a1', submitted: true);
      open('c1');
      show([
        _answer('a1', author: 'me', task: 'task-1'),
        _question('q2'),
        _answer('b2', author: 'bo'),
      ]);
      await pumpEventQueue();
      check(shown().stop).isTrue();
      final marked = container.read(activeChatIdsProvider.notifier)
        ..setActive('c1');

      await container.read(stop)();

      check(await requests()).deepEquals({'a1': true});
      check(marked.endedHere).deepEquals({'c1'});
      check({
        for (final message in container.read(chatMessagesProvider))
          if (message.role == 'assistant') message.id: message.isStreaming,
      }).deepEquals({'a1': false, 'b2': true});
      check(shown().stop).isFalse();
    });
  }

  test('a message to a Direct model waits for an answer that waits, and is '
      'queued behind it', () async {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'shed',
        name: 'Shed',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://shed.invalid/v1',
      ),
      [DirectRemoteModel(id: 'finch', name: 'Finch')],
    ).single;
    await offline('a1');
    for (final direct in [false, true]) {
      final page = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          chatMessagesProvider.overrideWith(_Seeded.new),
          isOnlineProvider.overrideWith((ref) => true),
          apiServiceProvider.overrideWith((ref) => null),
          reviewerModeProvider.overrideWithValue(false),
          directModelRegistryProvider.overrideWithValue(registry),
          selectedModelProvider.overrideWithValue(
            direct ? model : const Model(id: 'm', name: 'M'),
          ),
        ],
      );
      addTearDown(page.dispose);
      page.listen(composerBusyFactsProvider, (_, _) {});
      page.read(activeConversationProvider.notifier).set(_chat('c1'));
      page.read(chatMessagesProvider.notifier).setMessages([_answer('a1')]);
      await pumpEventQueue();

      final box = composerBusyActions(
        page.read(composerBusyFactsProvider),
        typed: true,
      );
      check(box.returnKey)
          .equals(direct ? ComposerBusyReturn.queue : ComposerBusyReturn.send);
      check(box.queue).equals(direct);
      // Nothing runs: no Stop, nor Stop & Send.
      check(box.stop).isFalse();
      check(page.read(chatMainAnswerActiveProvider)).isFalse();
      if (!direct) continue;

      final queue = page.read(chatDraftQueueProvider.notifier);
      final draft = queue.enqueue('And egrets?')!;
      // The queue looks again whenever the chat's state changes.
      page.read(isLoadingConversationProvider.notifier)
        ..set(true)
        ..set(false);
      await pumpEventQueue();
      check(await queue.sendNow(draft.id))
          .equals(ChatDraftSendNowOutcome.unavailable);
      // It waits, whole, and leaves the request that waits alone.
      check(page.read(activeChatDraftQueueProvider)!)
        ..has(
          (q) => q.drafts.map((d) => d.text),
          'drafts',
        ).deepEquals(['And egrets?'])
        ..has((q) => q.phase, 'phase').equals(ChatDraftQueuePhase.idle)
        // No send was tried.
        ..has((q) => q.admissionFailed, 'admissionFailed').isFalse();
      check(await requests()).deepEquals({'a1': false});
    }
  });

  test('what the chat knows of the outbox does not keep the database open '
      'once nothing reads it', () async {
    open('c1');
    await offline('a1');
    final facts = container.listen(openChatAnswersProvider, (_, _) {});
    await pumpEventQueue();
    facts.close();
    await pumpEventQueue();
    await db.close();
  });

  test('a waiting comparison is not being written in any column', () async {
    open('c1');
    final seq = await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'c1',
      payload: RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'm',
        comparison: const ComparisonGroupSnapshot(
          userMessageId: 'u1',
          slots: [
            ComparisonSlotSnapshot(
              assistantMessageId: 'a1',
              model: 'm',
              modelIdx: 0,
            ),
            ComparisonSlotSnapshot(
              assistantMessageId: 'a2',
              model: 'n',
              modelIdx: 1,
            ),
          ],
        ),
      ).toJson(),
    );
    await db.outboxDao.markOfflineDeferred(seq, nextAttemptAt: 130);
    show([_answer('a1'), _answer('a2')]);
    await pumpEventQueue();
    check(shown()).equals(waiting);
  });
}

/// A server that runs [tasks], out of reach while [away].
class _Server implements HttpClientAdapter {
  bool away = false;
  List<String> tasks = const [];
  int chatStops = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (away) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }
    if (options.path == '/api/tasks/chat/c1/stop') {
      chatStops += 1;
      tasks = const [];
    }
    return ResponseBody.fromString(
      jsonEncode({'task_ids': tasks}),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Seeded extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }
}
