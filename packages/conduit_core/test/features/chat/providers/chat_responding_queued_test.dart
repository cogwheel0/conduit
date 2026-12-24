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
    show
        AnswerState,
        queuedCompletionActionsProvider,
        queuedCompletionInfoByMessageProvider;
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
      'after it, in the open chat and in a stored one', () async {
    final messages = [
      _answer('a1', author: 'me'),
      _question('q2'),
      _answer('b2', author: 'bo'),
    ];
    await request('a1', submitted: true);
    open('c1');
    show(messages);
    await pumpEventQueue();
    check(shown()).equals(written);
    for (final (states, stop) in [
      (const {'a1': AnswerState.written}, true),
      (const {'a1': AnswerState.waiting}, false),
    ]) {
      check(
        storedReplyFacts(messages, userId: 'me', ownerId: 'me', states: states),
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

  test('in another person\'s chat a running reply the server names no author '
      'for is the owner\'s, and one made here is this account\'s', () async {
    final server = _Server()..tasks = ['task-1'];
    serverAt(server);
    container
        .read(activeConversationProvider.notifier)
        .set(_chat('c1').copyWith(userId: 'owner'));
    ChatMessage owners(String id) {
      final answer = _answer(id);
      return answer.copyWith(
        metadata: {
          ...?answer.metadata,
          kMessageServerUnfinishedMetadataKey: true,
        },
      );
    }

    for (final (messages, stop) in [
      ([owners('o1')], false),
      ([owners('o1'), _answer('b1', author: 'bo')], false),
      ([_answer('a1', task: 'task-1'), owners('o1')], true),
    ]) {
      show(messages);
      await pumpEventQueue();
      check(shown()).equals((responding: true, stop: stop));
      check(
        storedReplyFacts(
          messages,
          userId: 'me',
          ownerId: 'owner',
          states: const {},
        ),
      ).equals((answering: true, stop: stop));
    }

    // Beside the owner's reply, and with a question of theirs between.
    await request('a1', submitted: true);
    for (final between in [
      const <ChatMessage>[],
      [_question('q2')],
    ]) {
      server.tasks = ['task-1'];
      show([_answer('a1', task: 'task-1'), ...between, owners('o1')]);
      await pumpEventQueue();
      check(shown()).equals(written);
      await container.read(stopGenerationSettledProvider)();
      check({
        for (final message in container.read(chatMessagesProvider))
          if (message.role == 'assistant') message.id: message.isStreaming,
      }).deepEquals({'a1': false, 'o1': true});
      // Its request, stopped, says no more that it is being written.
      await db.delete(db.outboxOps).go();
      await request('a1', submitted: true);
    }
    check(server.chatStops).equals(2);
  });

  for (final way in ['Stop', 'Cancel']) {
    test('$way keeps an answer that a message on the page follows, though it '
        'is not stored yet', () async {
      serverAt(_Server());
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'c1',
              title: 'Seeds',
              createdAt: 1,
              updatedAt: 1,
              currentMessageId: const Value('a1'),
              bodySynced: const Value(true),
            ),
          );
      await seedFollowedAnswer(db, 'c1', 'a1');
      await (db.delete(
        db.messages,
      )..where((m) => m.id.equals('second-question'))).go();
      final seq = await request('a1');
      if (way == 'Cancel') await db.outboxDao.markParked(seq, error: 'refused');
      open('c1');
      show([
        _question('first-question'),
        _answer('a1'),
        _question('second-question').copyWith(metadata: {'parentId': 'a1'}),
      ]);
      await pumpEventQueue();

      if (way == 'Stop') {
        await container.read(stopGenerationSettledProvider)();
      } else {
        final infos = container.listen(
          queuedCompletionInfoByMessageProvider,
          (_, _) {},
        );
        await pumpEventQueue();
        check(
          await container
              .read(queuedCompletionActionsProvider)
              .cancel(infos.read().requireValue['a1']!),
        ).equals(1);
      }
      check(await requests()).isEmpty();
      final kept = await db.messagesDao.getMessage('c1', 'a1');
      check(kept).isNotNull();
      check((jsonDecode(kept!.payload) as Map)['done']).equals(true);
    });
  }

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

      await container.read(stop)();

      check(await requests()).deepEquals({'a1': true});
      check({
        for (final message in container.read(chatMessagesProvider))
          if (message.role == 'assistant') message.id: message.isStreaming,
      }).deepEquals({'a1': false, 'b2': true});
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
