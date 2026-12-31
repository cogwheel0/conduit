import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/database/local_conversation_loader.dart'
    show kOpenRefreshDirectPullMaxPayloadLength, readStoredConversation;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart'
    show kDirectAnswerLongest;
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart'
    show directMessageRow;
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/handed_back_chat.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/direct_replay_output.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        Value,
        driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Completes [armed] once a read of the messages table, made after it was
/// set, has returned its rows.
final class _MessageReadSignal extends QueryInterceptor {
  Completer<void>? armed;

  static final RegExp _fromMessages = RegExp(r'FROM\s+"?messages"?\b');

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final waiting = armed;
    if (waiting != null && _fromMessages.hasMatch(statement)) {
      armed = null;
      waiting.complete();
    }
    return rows;
  }
}

final class _NoActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The chat list as loaded so far: these chats and no others.
final class _LoadedList extends Conversations {
  _LoadedList(this.loaded);

  final List<Conversation> loaded;

  @override
  Future<List<Conversation>> build() async => loaded;
}

/// Records the background refresh an open schedules, without any network.
final class _RecordingSyncEngine extends SyncEngine {
  _RecordingSyncEngine(this.pulls, this.cycles);

  final List<String> pulls;
  final List<String> cycles;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    pulls.add(chatId);
    return null;
  }

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    cycles.add(reason);
    return null;
  }
}

/// Counts direct fetches; the open path should only use them as a fallback.
/// Over [wire], a fetch goes through the service's own HTTP client.
final class _CountingApi extends ApiService {
  _CountingApi({this.wire})
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'server-a',
          url: 'https://server-a.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final _BearerRecorder? wire;
  int getConversationCalls = 0;

  /// Whether the server has the chats asked for. Open WebUI answers 401 for
  /// a chat the account cannot reach.
  bool hasChats = true;

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    getConversationCalls++;
    if (!hasChats) {
      final request = RequestOptions(path: '/api/v1/chats/$id');
      throw DioException(
        requestOptions: request,
        response: Response<void>(requestOptions: request, statusCode: 401),
        type: DioExceptionType.badResponse,
      );
    }
    if (wire case final wire?) {
      dio.httpClientAdapter = wire;
      return super.getConversation(id, authSnapshot: authSnapshot);
    }
    return Conversation(
      id: id,
      title: 'Direct fetch',
      createdAt: DateTime.utc(2026, 10, 9),
      updatedAt: DateTime.utc(2026, 10, 9),
    );
  }
}

/// Answers every request with an empty chat, keeping the bearer each came
/// with.
final class _BearerRecorder implements HttpClientAdapter {
  final bearers = <String?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    bearers.add(options.headers['Authorization'] as String?);
    return ResponseBody.fromString(
      jsonEncode({'id': 'chat-1', 'title': 'Direct fetch', 'chat': {}}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Runs [onRead] once, as the next read of the outbox returns.
final class _OutboxReadTap extends QueryInterceptor {
  void Function()? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final read = onRead;
    if (read != null && statement.contains('FROM "outbox_ops"')) {
      onRead = null;
      read();
    }
    return rows;
  }
}

User _user(String id) =>
    User(id: id, username: id, email: '$id@example.test', role: 'user');

Map<String, dynamic> _blob(String id, {String content = 'hello'}) => {
  'title': 'Title $id',
  'models': ['llama3'],
  'history': {
    'messages': {
      '$id-m1': {
        'id': '$id-m1',
        'parentId': null,
        'childrenIds': <String>[],
        'role': 'user',
        'content': content,
        'timestamp': 100,
      },
    },
    'currentId': '$id-m1',
  },
};

void main() {
  late AppDatabase db;
  late AppDatabase directDb;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late _CountingApi api;
  late bool previousWarning;

  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning;
  });

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    directDb = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    api = _CountingApi();
  });
  tearDown(() async {
    await db.close();
    await directDb.close();
  });

  ProviderContainer open({
    String currentUserId = FakeOpenWebUiServer.userId,
    bool useSyncClient = true,
    SyncEngine Function()? engine,
    List<Override> more = const [],
  }) {
    final container = ProviderContainer(
      overrides: [
        ...more,
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        activeConversationProvider.overrideWith(_NoActiveConversation.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(_user(currentUserId)),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWith(
          (ref) => useSyncClient ? client : null,
        ),
        if (engine != null) syncEngineProvider.overrideWith(engine),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  // Lets any fire-and-forget refresh the open scheduled reach the fakes.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  Future<void> store(
    String id, {
    String content = 'hello',
    AppDatabase? into,
  }) async {
    server.seedChat(
      id: id,
      blob: _blob(id, content: content),
      createdAt: 100,
      updatedAt: 150,
    );
    final stored = await PullSync(
      client: FakeSyncApiClient(server),
      db: into ?? db,
      locks: ConversationLocks(),
    ).pullChat(id);
    check(stored).isNotNull();
  }

  group('first open of a chat with no stored body', () {
    test('downloads it once and stores it for the next open', () async {
      server.seedChat(
        id: 'chat-1',
        blob: _blob('chat-1'),
        createdAt: 100,
        updatedAt: 150,
      );
      final container = open();

      final loaded = await container.read(
        loadConversationProvider('chat-1').future,
      );
      await settle();

      check(loaded.messages.single.content).equals('hello');
      check(chatStorageKindOf(loaded)).equals(ChatStorageKind.openWebUi);
      check(client.chatFetchStarts).deepEquals(['chat-1']);
      check(api.getConversationCalls).equals(0);
      check((await db.chatsDao.getChat('chat-1'))!.bodySynced).isTrue();
    });

    test(
      'downloads another user\'s shared chat once without storing it',
      () async {
        server.seedChat(
          id: 'shared-1',
          blob: _blob('shared-1'),
          createdAt: 100,
          updatedAt: 150,
        );
        final container = open(currentUserId: 'someone-else');

        final loaded = await container.read(
          loadConversationProvider('shared-1').future,
        );
        await settle();

        check(loaded.userId).equals(FakeOpenWebUiServer.userId);
        check(client.chatFetchStarts).deepEquals(['shared-1']);
        check(api.getConversationCalls).equals(0);
        check(await db.chatsDao.getChat('shared-1')).isNull();
      },
    );

    test(
      'falls back to a direct fetch when the sync engine has no client',
      () async {
        final container = open(useSyncClient: false);

        final loaded = await container.read(
          loadConversationProvider('chat-1').future,
        );
        await settle();

        check(loaded.title).equals('Direct fetch');
        check(api.getConversationCalls).equals(1);
      },
    );

    test('a direct fetch is made only as the account that opened it', () async {
      final reads = _OutboxReadTap();
      await db.close();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      final wire = _BearerRecorder();
      api = _CountingApi(wire: wire)..updateAuthToken('account-a');
      final container = open(useSyncClient: false);
      // The token is replaced, before the app's session says so, while the
      // deletes still to land are read.
      reads.onRead = () => api.updateAuthToken('account-b');

      final failure = await container
          .read(loadConversationProvider('chat-1').future)
          .then<Object?>((_) => null, onError: (Object error) => error);

      check(reads.onRead).isNull();
      check(wire.bearers).isEmpty();
      check(failure).isA<OpenWebUiConversationOwnershipException>();
    });
  });

  group('reopening a stored chat', () {
    late List<String> pulls;
    late List<String> cycles;

    setUp(() {
      pulls = <String>[];
      cycles = <String>[];
    });

    ProviderContainer openRecording() =>
        open(engine: () => _RecordingSyncEngine(pulls, cycles));

    test(
      'a large clean chat is checked with a pull cycle, not re-downloaded',
      () async {
        await store(
          'large',
          content: 'x' * (kOpenRefreshDirectPullMaxPayloadLength + 1),
        );
        final container = openRecording();

        final loaded = await container.read(
          loadConversationProvider('large').future,
        );
        await settle();

        check(loaded.messages.single.content.length)
            .equals(kOpenRefreshDirectPullMaxPayloadLength + 1);
        check(cycles).deepEquals(['open-large-chat']);
        check(pulls).isEmpty();
      },
    );

    test(
      'a small chat is pulled directly, as a pull costs less than a cycle',
      () async {
        await store('small');
        final container = openRecording();

        await container.read(loadConversationProvider('small').future);
        await settle();

        check(pulls).deepEquals(['small']);
        check(cycles).isEmpty();

        // A Hermes session's chat is its gateway's: a copy stored here
        // opens from this device, and no server is asked about its id.
        await store('local:hermes_sess_tide');
        final session = await container.read(
          loadConversationProvider('local:hermes_sess_tide').future,
        );

        // The open asks the engine for its refresh before it answers, so
        // there is nothing to wait for.
        check(session.messages.single.content).equals('hello');
        check(pulls).deepEquals(['small']);
        check(cycles).isEmpty();

        // Nor is it about one it has not made yet.
        await store('local:draft');
        await container.read(loadConversationProvider('local:draft').future);
        check(pulls).deepEquals(['small']);
        check(cycles).isEmpty();
      },
    );

    /// A chat whose Direct answer the server holds as still being written,
    /// as a host that quit or died mid-reply left it.
    Future<void> storeWriting(
      String id, {
      int updatedAt = 150,
      String content = 'The top',
      bool? done = false,
      int writtenAt = 101,
      Map<String, dynamic> parts = const {},
    }) async {
      server.seedChat(
        id: id,
        blob: <String, dynamic>{
          'title': 'Title $id',
          'models': ['llama3'],
          'history': {
            'messages': {
              '$id-q': {
                'id': '$id-q',
                'parentId': null,
                'childrenIds': ['$id-a'],
                'role': 'user',
                'content': 'Which shelf?',
                'timestamp': 100,
              },
              '$id-a': {
                'id': '$id-a',
                'parentId': '$id-q',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': content,
                'timestamp': writtenAt,
                'done': ?done,
                'isStreaming': done != true,
                'metadata': {'transport': 'direct'},
                ...parts,
              },
            },
            'currentId': '$id-a',
          },
        },
        createdAt: 100,
        updatedAt: updatedAt,
      );
      final stored = await PullSync(
        client: FakeSyncApiClient(server),
        db: db,
        locks: ConversationLocks(),
      ).pullChat(id);
      check(stored).isNotNull();
    }

    test('a Direct answer no run here writes opens finished, without moving '
        'the chat or queueing a push to the server', () async {
      await storeWriting('writing');
      final before = (await db.chatsDao.getChat('writing'))!;
      final container = openRecording();

      final loaded = await container.read(
        loadConversationProvider('writing').future,
      );

      final answer = loaded.messages.last;
      check(answer.content).equals('The top');
      check(answer.isStreaming).isFalse();
      final stored = await db.messagesDao.getMessage('writing', 'writing-a');
      check((jsonDecode(stored!.payload) as Map)['isStreaming']).equals(false);
      final after = (await db.chatsDao.getChat('writing'))!;
      check(after.updatedAt).equals(before.updatedAt);
      check(after.dirty).equals(before.dirty);
      check(await db.outboxDao.activeForChat('writing')).isEmpty();
    });

    test('a stuck Direct answer whose newer words are owed to the server '
        'keeps them, and the push that owes them, through a pull of the '
        'server\'s older copy', () async {
      await storeWriting('owed');
      final row = (await db.messagesDao.getMessage('owed', 'owed-a'))!;
      // A checkpoint stored here and not yet pushed, as an approval stores
      // one before the app quits: newer words, the row dirty, an update owed.
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'owed',
        messages: <MessageRowData>[
          MessageRowData(
            id: row.id,
            chatId: 'owed',
            parentId: row.parentId,
            role: row.role,
            content: 'The top one, by the',
            model: row.model,
            createdAt: row.createdAt,
            orderIndex: row.orderIndex,
            payload: <String, dynamic>{
              ...jsonDecode(row.payload) as Map<String, dynamic>,
              'content': 'The top one, by the',
              'isStreaming': true,
            },
          ),
        ],
        enqueueCompletion: false,
      );
      final container = openRecording();

      final loaded = await container.read(
        loadConversationProvider('owed').future,
      );
      check(loaded.messages.last.content).equals('The top one, by the');
      check(loaded.messages.last.isStreaming).isFalse();
      check((await db.messagesDao.getMessage('owed', 'owed-a'))!.dirty)
          .isTrue();

      // The server's copy changes again, its answer the older checkpoint.
      await storeWriting('owed', updatedAt: 160);
      final stored = (await db.messagesDao.getMessage('owed', 'owed-a'))!;
      check(stored.content).equals('The top one, by the');
      check((jsonDecode(stored.payload) as Map)['isStreaming']).equals(false);
      check(await db.outboxDao.activeForChat('owed')).isNotEmpty();
    });

    test('a Direct answer a run finishes while the chat opens opens as that '
        'run stored it', () async {
      await db.close();
      final reads = _MessageReadSignal();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      await storeWriting('racing');
      final container = openRecording();
      // The run holds the chat's lock, as runs do while they write.
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final held = container
          .read(chatLocksProvider)
          .runExclusive('racing', () => release.future);

      final snapshotRead = Completer<void>();
      reads.armed = snapshotRead;
      final loading = container.read(loadConversationProvider('racing').future);
      // The open has read the answer as still being written; the settle
      // then waits on the lock.
      await snapshotRead.future;
      // The run's own last write, under the chat's lock as runs take it.
      final row = (await db.messagesDao.getMessage('racing', 'racing-a'))!;
      await (db.update(
        db.messages,
      )..where((t) => t.id.equals('racing-a'))).write(
        MessagesCompanion(
          content: const Value('The top one.'),
          payload: Value(
            jsonEncode(<String, dynamic>{
              ...jsonDecode(row.payload) as Map<String, dynamic>,
              'content': 'The top one.',
              'isStreaming': false,
              'done': true,
            }),
          ),
        ),
      );
      release.complete();
      await held;

      final answer = (await loading).messages.last;
      check(answer.content).equals('The top one.');
      check(answer.isStreaming).isFalse();
    });

    int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

    /// When the run here began. Its answer keeps that.
    late int began;

    /// What a run here has stored of its answer by now, and the server has of it.
    Future<void> writeHere(String id, String words) async {
      began = now() - 60;
      // Conduit's own has no `done` until it ends.
      await storeWriting(id, content: '', done: null, writtenAt: began);
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: id,
        messages: [
          directMessageRow(
            chatId: id,
            message: ChatMessage(
              id: '$id-a',
              role: 'assistant',
              content: words,
              timestamp: DateTime.fromMillisecondsSinceEpoch(began * 1000),
              isStreaming: true,
              metadata: const {'transport': 'direct'},
            ),
            parentId: '$id-q',
            childrenIds: const [],
            orderIndex: 1,
          ),
        ],
        enqueueCompletion: false,
      );
    }

    Future<void> push(String id) async {
      final remapper = IdRemapper(db);
      await PushSync(
        client: FakeSyncApiClient(server),
        db: db,
        chatLocks: ConversationLocks(),
        folderLocks: FolderLocks(),
        clock: const SystemSyncClock(),
        remapper: remapper,
      ).pushUpdateChat(id);
      await remapper.dispose();
    }

    Future<Map<String, dynamic>> onServer(String id) async {
      final raw = await client.getChatRaw(id);
      final history = (raw!['chat'] as Map)['history'] as Map;
      return ((history['messages'] as Map)['$id-a'] as Map).cast();
    }

    /// The answer as an app started now shows it in the open chat.
    Future<ChatMessage> shown(String id) async {
      final container = openRecording();
      final loaded = await container.read(loadConversationProvider(id).future);
      container.read(activeConversationProvider.notifier).set(loaded);
      final answer = container.read(chatMessagesProvider).last;
      check(answer.isStreaming).equals(loaded.messages.last.isStreaming);
      return answer;
    }

    for (final words in ['The top', '']) {
      test('a Direct answer this device was cut off in, ${words.isEmpty ? 'empty' : 'with words'}, '
          'is ended for good, on the server too', () async {
        await writeHere('cut', words);
        await push('cut');
        check(await onServer('cut'))
          ..has((it) => it['content'], 'content').equals(words)
          ..has((it) => jsonEncode(it), 'all of it')
              .not((it) => it.contains('writtenHere'));
        // The server's copy of it, read again before the app is opened.
        await storeWriting(
          'cut',
          content: words,
          done: null,
          writtenAt: began,
        );

        final answer = await shown('cut');
        check(answer.isStreaming).isFalse();
        check(answer.content).equals(words);
        check(answer.error?.failure?.code)
            .equals(words.isEmpty ? AnswerErrorCode.cutOff.name : null);

        // And read again before its end was sent.
        await storeWriting(
          'cut',
          content: words,
          done: null,
          writtenAt: began,
          updatedAt: now(),
        );
        check((await shown('cut')).isStreaming).isFalse();

        await push('cut');
        check(await onServer('cut'))
          ..has((it) => it['done'], 'done').equals(true)
          ..has((it) => it['content'], 'content').equals(words)
          ..has((it) => jsonEncode(it), 'all of it')
              .not((it) => it.contains('Here'));
        check((await shown('cut')).isStreaming).isFalse();
      });
    }

    // Sent half way, thoughts end with a tag that what follows them doesn't have.
    test('thoughts that went up half way are no other answer', () async {
      String thought(String words) =>
          '<details type="reasoning" done="true">\n<summary>Thought</summary>\n'
          '> $words\n</details>\n';
      final whole = '${thought('The top or the end?')}The top';
      await writeHere('thought', whole);
      Future<void> earlier(int updatedAt) => storeWriting(
        'thought',
        content: thought('The top or'),
        done: null,
        writtenAt: began,
        updatedAt: updatedAt,
      );
      await earlier(150);
      check((await shown('thought')).isStreaming).isFalse();
      // Read again before its end was sent.
      await earlier(now());
      final answer = await shown('thought');
      check(answer.content).contains('the end?');
      check(answer.isStreaming).isFalse();
      await push('thought');
      check(await onServer('thought'))
        ..has((it) => it['content'], 'content').equals(whole)
        ..has((it) => it['done'], 'done').equals(true);
    });

    for (final (words, done) in [
      ('Left.', true),
      ('Left.', false),
      // Asked anew, and nothing written yet.
      ('', false),
    ]) {
      test('its end does not go over the answer another device '
          '${done ? 'wrote' : words.isEmpty ? 'begins' : 'writes'} anew '
          'meanwhile', () async {
        await writeHere('anew', 'The top one, by the');
        await push('anew');
        // Offline at the start: ended here at once.
        check((await shown('anew')).content).equals('The top one, by the');
        server.seedChat(
          id: 'anew',
          blob: _writtenAnew(
            await client.getChatRaw('anew'),
            words,
            done: done,
          ),
          createdAt: 100,
          updatedAt: now(),
        );

        await push('anew');

        check(await onServer('anew'))
          ..has((it) => it['content'], 'content').equals(words)
          ..has((it) => it['done'], 'done').equals(done ? true : null);
        final answer = await shown('anew');
        check(answer.content).equals(words);
        check(answer.isStreaming).equals(!done);
      });
    }

    test('a Direct answer another device may be writing stays running, until '
        'none can be', () async {
      await storeWriting('theirs', writtenAt: now());
      check((await shown('theirs')).isStreaming).isTrue();

      await storeWriting(
        'theirs',
        writtenAt: now() - kDirectAnswerLongest.inSeconds,
        updatedAt: now(),
      );
      final answer = await shown('theirs');
      check(answer.isStreaming).isFalse();
      check(answer.content).equals('The top');
      check(answer.error).isNull();
      check(await db.outboxDao.activeForChat('theirs')).isEmpty();
      // The server's copy, the same still, does not have it run again.
      await storeWriting(
        'theirs',
        writtenAt: now() - kDirectAnswerLongest.inSeconds,
        updatedAt: now() + 1,
      );
      check((await shown('theirs')).isStreaming).isFalse();

      // One that shows nothing says why there is none.
      for (final (id, parts, saysWhy) in [
        ('wordless', const <String, dynamic>{}, true),
        (
          'replayed',
          {
            'output': buildConduitDirectReplayOutput(
              assistantMessageId: 'replayed-a',
              rawContent: 'The top',
            ),
          },
          true,
        ),
        (
          'sourced',
          const {
            'sources': [
              {
                'source': {'name': 'Shelf list'},
              },
            ],
          },
          false,
        ),
        (
          'embedded',
          const {
            'embeds': ['<p>The shelf</p>'],
          },
          false,
        ),
      ]) {
        await storeWriting(
          id,
          content: '',
          writtenAt: now() - kDirectAnswerLongest.inSeconds,
          updatedAt: now(),
          parts: parts,
        );
        final error = (await shown(id)).error;
        check(because: id, error != null).equals(saysWhy);
      }
    });

    test('a large chat with unsent local edits is pulled directly', () async {
      await store(
        'edited',
        content: 'x' * (kOpenRefreshDirectPullMaxPayloadLength + 1),
      );
      await (db.update(db.chats)..where((chat) => chat.id.equals('edited')))
          .write(const ChatsCompanion(dirty: Value(true)));
      final container = openRecording();

      await container.read(loadConversationProvider('edited').future);
      await settle();

      check(pulls).deepEquals(['edited']);
      check(cycles).isEmpty();
    });
  });

  group('reading a chat\'s stored copy', () {
    late List<String> pulls;
    late List<String> cycles;

    setUp(() {
      pulls = <String>[];
      cycles = <String>[];
    });

    ProviderContainer openRecording() =>
        open(engine: () => _RecordingSyncEngine(pulls, cycles));

    test('reads a stored chat with no refresh and no download', () async {
      await store('small');
      final container = openRecording();

      final stored = await readStoredConversation(container, 'small');

      check(stored!.messages.single.content).equals('hello');
      check(chatStorageKindOf(stored)).equals(ChatStorageKind.openWebUi);
      check(pulls).isEmpty();
      check(cycles).isEmpty();
      check(client.chatFetchStarts).isEmpty();
      check(api.getConversationCalls).equals(0);
    });

    test('finds nothing for a chat with no stored body, and asks the server '
        'for nothing', () async {
      server.seedChat(
        id: 'chat-1',
        blob: _blob('chat-1'),
        createdAt: 100,
        updatedAt: 150,
      );
      final container = openRecording();

      check(await readStoredConversation(container, 'chat-1')).isNull();
      check(pulls).isEmpty();
      check(client.chatFetchStarts).isEmpty();
      check(api.getConversationCalls).equals(0);
    });
  });

  group('reopening a large stored chat with the real sync engine', () {
    final large = 'x' * (kOpenRefreshDirectPullMaxPayloadLength + 1);

    Future<void> waitFor(FutureOr<bool> Function() condition) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!await condition()) {
        if (DateTime.now().isAfter(deadline)) fail('waitFor timed out');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    // Waits for the cycle the open started: a list read after the open, then
    // the engine idle again. Requesting a cycle here would start one itself.
    Future<void> openCycleFinished(
      ProviderContainer container,
      int listReads,
    ) => waitFor(
      () =>
          client.chatListPageRequests > listReads &&
          container.read(syncEngineProvider).phase == SyncPhase.idle,
    );

    test('an edit made on the server reaches the open chat', () async {
      server.seedChat(
        id: 'large',
        blob: _blob('large', content: large),
        createdAt: 100,
        updatedAt: 150,
      );
      final container = open();
      final engine = container.read(syncEngineProvider.notifier);
      check((await engine.requestPull(reason: 'initial'))?.success)
          .equals(true);
      server.seedChat(
        id: 'large',
        blob: _blob('large', content: '${large}edited'),
        createdAt: 100,
        updatedAt: 300,
      );
      final listReads = client.chatListPageRequests;
      client.chatFetchStarts.clear();

      final opened = await container.read(
        loadConversationProvider('large').future,
      );
      await openCycleFinished(container, listReads);

      check(opened.messages.single.content).equals(large);
      final stored = await db.messagesDao.getForChat('large');
      check(stored.single.content).equals('${large}edited');
      check(client.chatFetchStarts).deepEquals(['large']);
    });

    test('an unchanged chat is not downloaded again', () async {
      server.seedChat(
        id: 'large',
        blob: _blob('large', content: large),
        createdAt: 100,
        updatedAt: 100,
      );
      // A newer chat moves the watermark past the overlap window, so the
      // cycle has no reason to re-read the large one.
      server.seedChat(
        id: 'newer',
        blob: _blob('newer'),
        createdAt: 200,
        updatedAt: 200,
      );
      final container = open();
      final engine = container.read(syncEngineProvider.notifier);
      check((await engine.requestPull(reason: 'initial'))?.success)
          .equals(true);
      final listReads = client.chatListPageRequests;
      client.chatFetchStarts.clear();

      final opened = await container.read(
        loadConversationProvider('large').future,
      );
      await openCycleFinished(container, listReads);

      check(opened.messages.single.content).equals(large);
      check(client.chatFetchStarts).not((it) => it.contains('large'));
    });
  });
  group('a chat a native screen hands back', () {
    const withChats = SidebarTabAvailability(
      hermesOnly: false,
      hasOpenWebUi: true,
      hermesEnabled: true,
      notesEnabled: false,
      terminalEnabled: false,
      channelsEnabled: false,
    );
    final listedChat = Conversation(
      id: 'chat-listed',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );

    ProviderContainer openWithList({
      SidebarTabAvailability availability = withChats,
      String currentUserId = FakeOpenWebUiServer.userId,
      List<Override> extra = const [],
    }) => open(
      currentUserId: currentUserId,
      more: [
        ...extra,
        conversationsProvider.overrideWith(() => _LoadedList([listedChat])),
        sidebarTabAvailabilityProvider.overrideWithValue(availability),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
      ],
    );

    Future<Conversation?> handBack(
      ProviderContainer container,
      String chatId, {
      bool sharing = false,
    }) async {
      await container.read(conversationsProvider.future);
      return resolveHandedBackChat(container, chatId, sharing: sharing);
    }

    // The one full read: the selection loads what it is given this way.
    Future<Conversation> openAsTheSelectionDoes(
      ProviderContainer container,
      Conversation chat,
    ) => container.read(
      loadConversationProvider(conversationScopedId(chat)).future,
    );

    test("a report's Thread in the chat on screen opens as its Open WebUI "
        "chat, whatever store the sidebar would choose", () async {
      // LibreChat in charge of the sidebar, and an on-device chat listed
      // under the same raw id.
      final onDevice = annotateConversationStorage(
        Conversation(
          id: 'chat-sub-1',
          title: 'Rock pools',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        ChatStorageKind.directLocal,
      );
      final container = open(
        more: [
          conversationsProvider.overrideWith(() => _LoadedList([onDevice])),
          sidebarTabAvailabilityProvider.overrideWithValue(withChats),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
        ],
      );
      await container.read(conversationsProvider.future);
      // The chat on screen, whose report names the sub-agent's chat.
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat-lead',
              title: 'Tide pool notes',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: [
                ChatMessage(
                  id: 's1',
                  role: 'user',
                  content:
                      '[ASYNC SUBAGENT COMPLETE - deleg_1]\n'
                      'Title: Tide pool facts\n'
                      'Original task: List three facts\n'
                      'Subagent chat: chat-sub-1\n'
                      'Status: completed   Duration: 1.0s\n'
                      '--- RESULT ---\n'
                      'Anemones close at low tide.',
                  timestamp: DateTime.utc(2026),
                  serverWritten: 'subagent',
                  serverWrittenChats: const {'deleg_1': 'chat-sub-1'},
                ),
              ],
            ),
          );

      final chat = await resolveNativeHandedChat(container, 'chat-sub-1');
      check(chat?.id).equals('chat-sub-1');
      check(chatStorageKindOf(chat)).equals(ChatStorageKind.openWebUi);
      // Any other id: as the sidebar would find it (LibreChat's, here).
      check(
        chatStorageKindOf(
          await resolveNativeHandedChat(container, 'chat-elsewhere'),
        ),
      ).equals(ChatStorageKind.libreChat);

      // A Thread inside that chat opened the next sub-agent's; Back from it
      // hands back its own parent, which no list or store holds.
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat-sub-2',
              title: 'Rock pool depths',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              metadata: const {
                kUnlistedChatMetadataKey: true,
                kUnlistedChatParentMetadataKey: 'chat-sub-1',
              },
            ),
          );
      final parent = await resolveNativeHandedChat(container, 'chat-sub-1');
      check(parent?.id).equals('chat-sub-1');
      check(chatStorageKindOf(parent)).equals(ChatStorageKind.openWebUi);
    });

    test('one in the loaded list answers at once', () async {
      final container = openWithList();
      await container.read(conversationsProvider.future);

      check(resolveHandedBackChat(container, 'chat-listed'))
          .identicalTo(listedChat);
    });

    test('one past the loaded list opens from the copy stored here', () async {
      await store('chat-stored');
      // Out of the server's reach: only the copy here can answer.
      server.deleteChat('chat-stored');
      api.hasChats = false;
      final container = openWithList();

      final chat = await handBack(container, 'chat-stored');
      check(chat?.title).equals('Title chat-stored');
      check(chatStorageKindOf(chat)).equals(ChatStorageKind.openWebUi);
      final opened = await openAsTheSelectionDoes(container, chat!);

      check(opened.messages.single.content).equals('hello');
    });

    test(
      'one deleted here, its delete not yet at the server, does not open',
      () async {
        await store('chat-deleted');
        await db.chatsDao.tombstoneWithOutbox('chat-deleted');
        final container = openWithList();

        check(await handBack(container, 'chat-deleted')).isNull();
        check(await handBack(container, 'chat-deleted', sharing: true))
            .isNull();
      },
    );

    test(
      'one deleted here while it is being looked up does not open',
      () async {
        await store('chat-going');
        await store('chat-going-too');
        final container = openWithList(
          extra: [
            chatDatabaseRepositoryProvider.overrideWithValue(
              _DeletedOnceFound(db, directDb, db.chatsDao.tombstoneWithOutbox),
            ),
          ],
        );

        check(await handBack(container, 'chat-going')).isNull();
        check(await handBack(container, 'chat-going-too', sharing: true))
            .isNull();
      },
    );

    test('one whose on-device copy goes while it is being looked up does '
        'not open from the server when the account deleted its own', () async {
      await store('chat-twin');
      await db.chatsDao.tombstoneWithOutbox('chat-twin');
      await store('chat-twin', into: directDb);
      final container = openWithList(
        extra: [
          chatDatabaseRepositoryProvider.overrideWithValue(
            _DeletedOnceFound(db, directDb, directDb.chatsDao.hardDelete),
          ),
        ],
      );

      check(await handBack(container, 'chat-twin')).isNull();
    });

    test('one stored on this device opens though the account has a deleted '
        'chat of the same id', () async {
      await store('chat-twin');
      await db.chatsDao.tombstoneWithOutbox('chat-twin');
      await store('chat-twin', into: directDb);
      final container = openWithList();

      final chat = await handBack(container, 'chat-twin');
      check(chat?.title).equals('Title chat-twin');
      check(chatStorageKindOf(chat)).equals(ChatStorageKind.directLocal);
    });

    test('one not stored here is fetched from its account\'s server once, '
        'by the open', () async {
      server.seedChat(
        id: 'chat-elsewhere',
        blob: _blob('chat-elsewhere'),
        createdAt: 100,
        updatedAt: 150,
      );
      final container = openWithList();

      final chat = await handBack(container, 'chat-elsewhere');
      check(chatStorageKindOf(chat)).equals(ChatStorageKind.openWebUi);
      final opened = await openAsTheSelectionDoes(container, chat!);

      check(opened.messages.single.content).equals('hello');
      check(client.chatFetchStarts).deepEquals(['chat-elsewhere']);
      check(api.getConversationCalls).equals(0);
    });

    test('another user\'s chat in a shared folder is fetched once, '
        'as the sidebar opens it, and not stored', () async {
      server.seedChat(
        id: 'chat-shared',
        blob: _blob('chat-shared'),
        createdAt: 100,
        updatedAt: 150,
      );
      final container = openWithList(currentUserId: 'someone-else');

      final chat = await handBack(container, 'chat-shared');
      final opened = await openAsTheSelectionDoes(container, chat!);

      check(opened.userId).equals(FakeOpenWebUiServer.userId);
      check(client.chatFetchStarts).deepEquals(['chat-shared']);
      check(api.getConversationCalls).equals(0);
      check(await db.chatsDao.getChat('chat-shared')).isNull();
    });

    test(
      'one shared is read in full once, as nothing reads it after',
      () async {
        server.seedChat(
          id: 'chat-elsewhere',
          blob: _blob('chat-elsewhere'),
          createdAt: 100,
          updatedAt: 150,
        );
        final container = openWithList();

        final chat = await handBack(container, 'chat-elsewhere', sharing: true);

        check(chat?.messages.single.content).equals('hello');
        check(client.chatFetchStarts).deepEquals(['chat-elsewhere']);
      },
    );

    test('one stored under another account does not open', () async {
      final otherAccount = AppDatabase(NativeDatabase.memory());
      addTearDown(otherAccount.close);
      await store('chat-other', into: otherAccount);
      // The account in charge now has never had it.
      server.deleteChat('chat-other');
      api.hasChats = false;
      final container = openWithList();

      final chat = await handBack(container, 'chat-other');
      await check(openAsTheSelectionDoes(container, chat!)).throws<Object>();
      check(await handBack(container, 'chat-other', sharing: true)).isNull();
    });

    test('with no account, one not stored here does not open: on-device '
        'chats have no server', () async {
      final container = openWithList(
        availability: const SidebarTabAvailability(
          hermesOnly: false,
          hasOpenWebUi: false,
          hermesEnabled: false,
          notesEnabled: false,
          terminalEnabled: false,
          channelsEnabled: false,
        ),
      );

      check(await handBack(container, 'chat-elsewhere')).isNull();
    });

    test('nothing opens while Hermes is the only backend', () async {
      await store('chat-stored');
      final container = openWithList(
        availability: const SidebarTabAvailability(
          hermesOnly: true,
          hasOpenWebUi: true,
          hermesEnabled: true,
          notesEnabled: false,
          terminalEnabled: false,
          channelsEnabled: false,
        ),
      );

      check(await handBack(container, 'chat-listed')).isNull();
      check(await handBack(container, 'chat-stored')).isNull();
      check(client.chatFetchStarts).isEmpty();
    });
  });
}

/// A repository whose chat is deleted on this device just after it was
/// found: a delete landing between a lookup's two reads.
class _DeletedOnceFound extends ChatDatabaseRepository {
  _DeletedOnceFound(AppDatabase account, AppDatabase onDevice, this._delete)
    : super(openWebUiDatabase: account, directLocalDatabase: onDevice);

  final Future<void> Function(String chatId) _delete;

  @override
  Future<ChatDatabaseLocation?> resolveChat(
    String chatId, {
    ChatStorageKind? preferred,
  }) async {
    final found = await super.resolveChat(chatId, preferred: preferred);
    if (found != null) await _delete(chatId);
    return found;
  }
}

/// The blob of [raw] with its answer written again by another device.
Map<String, dynamic> _writtenAnew(
  Map<String, dynamic>? raw,
  String words, {
  required bool done,
}) {
  final blob = jsonDecode(jsonEncode(raw!['chat'])) as Map<String, dynamic>;
  final messages = (blob['history'] as Map)['messages'] as Map;
  final answer = messages.values.last as Map;
  if (done) answer['done'] = true;
  answer
    ..['content'] = words
    ..['isStreaming'] = !done
    ..['timestamp'] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return blob;
}
