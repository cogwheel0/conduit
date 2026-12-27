import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/features/chat/providers/answer_requested_at.dart'
    show heldAnswersProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/models/chat_comparison.dart'
    show kEndUnknownMetadataKey, kMessageAuthorIdMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show HeldReplyUnresolved, kHeldReplyUnresolvedMessage;
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseFullConversationModel;
import 'package:conduit_core/services/streaming_response_controller.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// With no live connection Open WebUI writes an answer inside its request: no
/// task runs for it, and its copy is not done until all of it is there. This
/// device cannot tell it from one the server stopped in the middle of.
void main() {
  const chatId = 'chat-1';
  const answerId = 'answer-1';

  void run(
    void Function(FakeAsync async, _Bench bench) body, {
    String text = 'Two her',
  }) => fakeAsync((async) {
    final bench = _Bench(text);
    body(async, bench);
    bench.container.dispose();
    unawaited(bench.db.close());
    async.elapse(const Duration(seconds: 1));
  });

  for (final stopped in [false, true]) {
    test(
      'an answer that may still be written${stopped ? ', stopped here,' : ''} '
      'gets no error of this device\'s on the server, and is whole here once '
      'it is done',
      () {
        run((async, bench) {
          if (stopped) {
            bench.container.read(heldAnswersProvider.notifier).note([answerId]);
          }
          bench.pull(async);
          check(bench.open(async))
            ..has((it) => it.isStreaming, 'isStreaming').isFalse()
            ..has((it) => it.error?.content, 'error').equals(
              stopped
                  ? kHeldReplyUnresolvedMessage
                  : TemporaryChatResume.connectionLostMessage,
            );
          // Every other change of the chat sends the answer along.
          for (final change in [bench.rename, bench.asksOn]) {
            unawaited(change());
            bench.drain(async);
            check(bench.onServer)
              ..has((it) => it['content'], 'content').equals('Two her')
              ..has((it) => it['done'], 'done').equals(false)
              ..has((it) => it['error'], 'error').isNull();
          }
          check(bench.server.chatStops).isEmpty();
          final chat = bench.server.getChatById(chatId)!;
          check(chat['title']).equals('Shore birds');
          check(((chat['chat'] as Map)['history'] as Map)['messages'] as Map)
              .containsKey('question-2');

          bench.serverFinishes('Two herons on the pier.');
          bench.pull(async);
          check(bench.open(async))
            ..has(
              (it) => it.content,
              'content',
            ).equals('Two herons on the pier.')
            ..has((it) => it.error, 'error').isNull();
          bench.drain(async);
          check(bench.onServer)
            ..has(
              (it) => it['content'],
              'content',
            ).equals('Two herons on the pier.')
            ..has((it) => it['error'], 'error').isNull();
        });
      },
    );
  }

  test('an answer that may still be written stays out of a push where the '
      'server has none, and one asked for again is sent as any other', () {
    run((async, bench) {
      bench
        ..pull(async)
        ..open(async);
      Map<String, dynamic>? metadata() =>
          bench.stored(async).messages.last.metadata;
      check(metadata()).isNotNull().containsKey(kEndUnknownMetadataKey);
      bench.server.deleteChatMessage(chatId, answerId);
      unawaited(
        bench.db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId),
      );
      bench.drain(async);
      check(
        ((bench.server.getChatById(chatId)!['chat'] as Map)['history']
                as Map)['messages']
            as Map,
      ).not((it) => it.containsKey(answerId));

      unawaited(
        bench.db.messagesDao.markAssistantCompletionSubmitted(
          chatId: chatId,
          messageId: answerId,
        ),
      );
      async.flushMicrotasks();
      check(metadata())
          .isNotNull()
          .not((it) => it.containsKey(kEndUnknownMetadataKey));
    });
  });

  for (final keepsLeftOut in [true, false]) {
    test('a rename that finds the answer finished on the server stores it '
        'here, and asks for no Stop when another window goes on with it '
        '(${keepsLeftOut ? '' : 'not '}kept where left out)', () {
      run((async, bench) {
        bench
          ..client.keepsLeftOut = keepsLeftOut
          ..pull(async)
          ..open(async)
          ..serverFinishes('Two herons on the pier.');
        // Between this save's read of the chat and the save.
        bench.client.onUpdateChat = (_, _) => bench.serverSaves({
          'content': 'Two herons on the pier. And',
          'done': false,
        });
        unawaited(bench.rename());
        bench.drain(async);
        check(bench.server.chatStops).isEmpty();
        check(bench.server.getChatById(chatId)!['title']).equals('Shore birds');
        check(bench.stored(async).messages.last)
          ..has((it) => it.content, 'content').equals('Two herons on the pier.')
          ..has((it) => it.error, 'error').isNull()
          ..has(
            (it) => it.metadata?[kEndUnknownMetadataKey],
            'end unknown',
          ).isNull();
      });
    });
  }

  test('a rating given to an answer that may still be written goes to the '
      'server with the finished one', () {
    run((async, bench) {
      bench
        ..pull(async)
        ..open(async)
        ..rate(async)
        ..serverFinishes('Two herons on the pier.');
      unawaited(bench.rename());
      bench.drain(async);
      check(bench.onServer)
        ..has(
          (it) => it['content'],
          'content',
        ).equals('Two herons on the pier.')
        ..has(
          (it) => it['annotation'],
          'annotation',
        ).isA<Map>().deepEquals({'rating': 1});
    });
  });

  test('a Stop that is settled once the finished answer is stored leaves it '
      'as it is', () {
    run((async, bench) {
      bench
        ..serverFinishes('Two herons on the pier.')
        ..pull(async)
        ..settleHeld(async);
      check(bench.stored(async).messages.last)
        ..has((it) => it.content, 'content').equals('Two herons on the pier.')
        ..has((it) => it.error, 'error').isNull()
        ..has(
          (it) => it.metadata?[kEndUnknownMetadataKey],
          'end unknown',
        ).isNull();
    });
  });

  test('of an answer that may still be written, what the server has more by '
      'now is stored, and what is stored is never cut short', () {
    run((async, bench) {
      void stores(String text) => check(bench.stored(async).messages.last)
        ..has((it) => it.content, 'content').equals(text)
        ..has((it) => it.error, 'error').isNotNull()
        ..has(
          (it) => it.metadata?[kEndUnknownMetadataKey],
          'end unknown',
        ).equals(true);

      bench
        ..pull(async)
        ..open(async);
      stores('Two her');
      bench
        ..serverSaves({'content': 'Two herons'})
        ..open(async);
      stores('Two herons');

      // A pull overtakes the read this device makes as the chat opens.
      bench.api.afterRead = () {
        bench
          ..api.afterRead = null
          ..serverSaves({'content': 'Two herons on the'});
        return bench.pulled();
      };
      bench.open(async);
      stores('Two herons on the');
    });
  });

  test('a Stop of a held answer leaves another person\'s alone, and what is '
      'followed of it', () {
    run((async, bench) {
      bench
        ..user = const User(
          id: 'user-ada',
          username: 'Ada',
          email: 'ada@example.invalid',
          role: 'user',
        )
        ..pull(async);
      final container = bench.container;
      container
          .read(activeConversationProvider.notifier)
          .set(bench.stored(async));
      async.elapse(const Duration(milliseconds: 1));
      ChatMessage writtenBy(String id, String user) => ChatMessage(
        id: id,
        role: 'assistant',
        content: 'Two her',
        timestamp: DateTime.utc(2026, 12),
        isStreaming: true,
        metadata: {'parentId': 'question-1', kMessageAuthorIdMetadataKey: user},
      );
      final theirs = StreamController<String>();
      final followed = StreamingResponseController(
        stream: theirs.stream,
        onChunk: (_) {},
        onComplete: () {},
        onError: (_, _) {},
      );
      bench.api.held.add(answerId);
      container.read(chatMessagesProvider.notifier)
        ..setMessages([
          container.read(chatMessagesProvider).first,
          writtenBy(answerId, 'user-ada'),
          writtenBy('answer-2', 'user-bob'),
        ])
        ..setMessageStream('answer-2', followed)
        ..debugCancelRemoteTaskMonitorTimer();

      unawaited(container.read(stopGenerationSettledProvider)());
      async.elapse(const Duration(milliseconds: 1));

      final [_, mine, other] = container.read(chatMessagesProvider);
      check(mine)
        ..has((it) => it.isStreaming, 'isStreaming').isFalse()
        ..has(
          (it) => it.error?.content,
          'error',
        ).equals(kHeldReplyUnresolvedMessage);
      check(other)
        ..has((it) => it.isStreaming, 'isStreaming').isTrue()
        ..has((it) => it.error, 'error').isNull();
      check(followed.isActive).isTrue();
      unawaited(theirs.close());
    });
  });

  test('an edited answer that may still be written takes no error along', () {
    run((async, bench) {
      bench
        ..pull(async)
        ..open(async);
      unawaited(
        bench.db.chatsDao.saveAnswerTextWithOutbox(
          chatId,
          answerId,
          text: 'Three herons',
          updatedAt: 7001,
        ),
      );
      bench.drain(async);
      check(bench.onServer['error']).isNull();
      check(bench.stored(async).messages.last)
        ..has((it) => it.content, 'content').equals('Three herons')
        ..has((it) => it.error, 'error').isNull();
    });
  });

  const ended = {
    'meta': {'response_ended_at': 7000.5},
  };
  for (final (what, answer, shown) in [
    ('ended there', {'content': 'Two herons on the pier.', ...ended}, false),
    ('did not end there', {'content': 'Two her'}, true),
    ('ended there with no text', {'content': '', ...ended}, true),
    (
      'ended there with none, as a list',
      {'content': <Object>[], ...ended},
      true,
    ),
  ]) {
    test('"Connection lost" on an answer the server says $what '
        '${shown ? 'is' : 'is not'} shown', () {
      final read = parseFullConversationModel({
        'id': chatId,
        'title': 'Herons',
        'created_at': 1,
        'updated_at': 1,
        'chat': {
          'history': {
            'messages': {
              answerId: {
                'id': answerId,
                'role': 'assistant',
                'done': true,
                'error': {'content': TemporaryChatResume.connectionLostMessage},
                ...answer,
              },
            },
            'currentId': answerId,
          },
        },
      });
      check(read.messages.single.error != null).equals(shown);
    });
  }

  // The queue sends a new chat's message, and its answer shows running by the
  // queue's word alone: a Stop then finds no streaming message to end.
  for (final streaming in [true, false]) {
    test('a held answer says so once the queue has settled its stopped '
        'request, ${streaming ? 'streaming' : 'not streaming'} on screen, and '
        'as the chat opens again', () {
      run((async, bench) {
        bench.pull(async);
        final container = bench.container;
        container.read(heldAnswersProvider.notifier).note([answerId]);
        container
            .read(activeConversationProvider.notifier)
            .set(bench.stored(async));
        final messages = container.read(chatMessagesProvider.notifier);
        messages
          ..setMessages([
            for (final message in container.read(chatMessagesProvider))
              message.id == answerId
                  ? message.copyWith(isStreaming: streaming)
                  : message,
          ])
          ..failLastStreamingAssistant(
            const HeldReplyUnresolved(),
            assistantMessageId: answerId,
          )
          ..debugCancelRemoteTaskMonitorTimer();

        bench.settleHeld(async);
        check(container.read(chatMessagesProvider).last)
          ..has((it) => it.isStreaming, 'isStreaming').isFalse()
          ..has(
            (it) => it.error?.content,
            'error',
          ).equals(kHeldReplyUnresolvedMessage);
        check(bench.stored(async).messages.last.error?.content)
            .equals(kHeldReplyUnresolvedMessage);
        check(bench.open(async).error?.content)
            .equals(kHeldReplyUnresolvedMessage);
        bench.drain(async);
        check(bench.onServer['error']).isNull();

        // The server saves something beside the text, and a pull brings it.
        void says(ChatMessage answer, String when) => check(
          because: when,
          answer.error?.content,
        ).equals(kHeldReplyUnresolvedMessage);
        bench
          ..serverSaves({'contextBreakdown': <String, dynamic>{}})
          ..pull(async);
        says(container.read(chatMessagesProvider).last, 'after a pull');
        says(bench.open(async), 'opened after a pull');
        // Written on, inside the request.
        bench
          ..serverSaves({'content': 'Two her'})
          ..pull(async);
        check(bench.stored(async).messages.last)
          ..has((it) => it.content, 'content').equals('Two her')
          ..has(
            (it) => it.error?.content,
            'error',
          ).equals(kHeldReplyUnresolvedMessage);
        bench.restart();
        says(bench.open(async), 'after a restart of the app');
        bench.pull(async);
        says(bench.open(async), 'after a restart and a pull');

        bench.serverSaves({'content': 'Two herons on the pier.', 'done': true});
        for (final pulled in [false, true]) {
          if (pulled) bench.pull(async);
          check(because: 'pulled: $pulled', bench.open(async))
            ..has(
              (it) => it.content,
              'content',
            ).equals('Two herons on the pier.')
            ..has((it) => it.error, 'error').isNull();
        }
        bench.drain(async);
        check(bench.onServer['error']).isNull();
      }, text: '');
    });
  }
}

final class _Bench {
  _Bench(String text) {
    server.seedChat(
      id: 'chat-1',
      blob: {
        'title': 'Herons',
        'history': {
          'messages': {
            'question-1': {
              'id': 'question-1',
              'parentId': null,
              'childrenIds': ['answer-1'],
              'role': 'user',
              'content': 'Any herons?',
            },
            'answer-1': {
              'id': 'answer-1',
              'parentId': 'question-1',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': text,
              'done': false,
              'meta': {'response_started_at': 6999.5},
            },
          },
          'currentId': 'answer-1',
        },
      },
      createdAt: 1,
      updatedAt: 1,
    );
  }

  int _serverTime = 7000;
  late final server = FakeOpenWebUiServer(nowEpochSeconds: () => _serverTime);
  final db = AppDatabase(NativeDatabase.memory());
  late final client = FakeSyncApiClient(server);
  late final api = _Api(server);
  User? user;
  final _locks = ConversationLocks();
  final _clock = _Clock();
  late final _remapper = IdRemapper(db);
  late final _pull = PullSync(
    client: client,
    db: db,
    locks: _locks,
    remapper: _remapper,
  );
  late final _drainer = OutboxDrainer(
    db: db,
    clock: _clock,
    backoff: Backoff(jitter: () => 0.0),
    isOnline: () => true,
    completion: _NoCompletions(),
    adapters: [
      ChatAdapter(
        pull: _pull,
        push: PushSync(
          client: client,
          db: db,
          chatLocks: _locks,
          folderLocks: FolderLocks(),
          clock: _clock,
          remapper: _remapper,
        ),
      ),
    ],
  );
  late ProviderContainer container = _started();
  ProviderContainer _started() => ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
      ...openWebUiStorageOpenOverrides(database: db),
      syncEngineProvider.overrideWith(_IdleSync.new),
      activeConversationProvider.overrideWith(_NoneOpen.new),
      socketServiceProvider.overrideWithValue(null),
      apiServiceProvider.overrideWithValue(api),
      modelsProvider.overrideWith(_NoModels.new),
      currentUserProvider2.overrideWith((_) => user),
    ],
  )..read(chatMessagesProvider);

  Map<String, dynamic> get onServer =>
      ((server.getChatById('chat-1')!['chat'] as Map)['history']
              as Map)['messages']['answer-1']
          as Map<String, dynamic>;

  void serverFinishes(String text) =>
      serverSaves({'content': text, 'done': true});

  /// The server's own save of the answer, a second later.
  void serverSaves(Map<String, dynamic> fields) {
    _serverTime++;
    final chat = server.getChatById('chat-1')!['chat'] as Map<String, dynamic>;
    ((chat['history'] as Map)['messages'] as Map)['answer-1'] = {
      ...onServer,
      ...fields,
    };
    server.saveFromTask('chat-1', chat);
  }

  /// The app is ended and started again.
  void restart() {
    container.dispose();
    container = _started();
  }

  Future<void> rename() => db.chatsDao.updateEnvelopeWithOutbox(
    'chat-1',
    title: const Value('Shore birds'),
    enqueue: true,
  );

  Future<void> asksOn() => db.chatsDao.appendMessagesWithUpdateOp(
    chatId: 'chat-1',
    messages: [
      localEchoRowForMessage(
        'chat-1',
        ChatMessage(
          id: 'question-2',
          role: 'user',
          content: 'Any egrets?',
          timestamp: DateTime.utc(2026, 12),
          metadata: const {'parentId': 'answer-1'},
        ),
      ),
    ],
    updatedAt: 7001,
    enqueueCompletion: false,
  );

  /// The queue settles the request of the held answer, stopped here.
  void settleHeld(FakeAsync async) {
    unawaited(
      settleStoppedOpenWebUiCompletion(
        container,
        api: api,
        owner: captureOpenWebUiCompletionOwner(
          container,
          chatId: 'chat-1',
          api: api,
        ),
        assistantMessageIds: ['answer-1'],
        held: true,
      ),
    );
    async.elapse(const Duration(seconds: 1));
  }

  Future<void> pulled() => _pull.pullChat('chat-1');

  void rate(FakeAsync async) {
    unawaited(
      db.messagesDao.getMessage('chat-1', 'answer-1').then((row) async {
        final payload = jsonDecode(row!.payload) as Map<String, dynamic>;
        await db
            .update(db.messages)
            .replace(
              row.copyWith(
                payload: jsonEncode({
                  ...payload,
                  'annotation': {'rating': 1},
                }),
                dirty: true,
              ),
            );
      }),
    );
    async.flushMicrotasks();
  }

  void pull(FakeAsync async) {
    unawaited(pulled());
    async.elapse(Duration.zero);
  }

  void drain(FakeAsync async) {
    unawaited(_drainer.drain());
    async.elapse(const Duration(seconds: 1));
    _clock.now += 2;
  }

  /// The chat as this device stores it.
  Conversation stored(FakeAsync async) {
    late List<MessageRow> rows;
    unawaited(db.messagesDao.getForChat('chat-1').then((it) => rows = it));
    async.flushMicrotasks();
    return parseFullConversationModel({
      'id': 'chat-1',
      'title': 'Herons',
      'created_at': 1,
      'updated_at': 1,
      'chat': {
        'history': {
          'messages': {
            for (final row in rows)
              row.id: {
                ...jsonDecode(row.payload) as Map<String, dynamic>,
                'content': row.content,
              },
          },
          'currentId': 'answer-1',
        },
      },
    });
  }

  /// The answer shown as the chat opens again.
  ChatMessage open(FakeAsync async) {
    final active = container.read(activeConversationProvider.notifier)
      ..set(null);
    async.flushMicrotasks();
    active.set(stored(async));
    async.elapse(const Duration(milliseconds: 1));
    return container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.id == 'answer-1');
  }
}

/// A server that runs no task and holds [server]'s chats.
final class _Api extends ApiService {
  _Api(this.server)
    : super(
        serverConfig: const ServerConfig(
          id: 'home',
          name: 'Home',
          url: 'https://home.example.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final FakeOpenWebUiServer server;
  final held = <String>{};
  Future<void> Function()? afterRead;

  @override
  bool answerHeld(String messageId) => held.contains(messageId);

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final read = parseFullConversationModel(server.getChatById(id)!);
    await afterRead?.call();
    return read;
  }

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async => const [];
}

final class _NoneOpen extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _NoModels extends Models {
  @override
  Future<List<Never>> build() async => const [];
}

final class _IdleSync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainNowForDatabase(AppDatabase database) async {}
}

final class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

final class _NoCompletions implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => throw StateError('no completion was queued');
}
