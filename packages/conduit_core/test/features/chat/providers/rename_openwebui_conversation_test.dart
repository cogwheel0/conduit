import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/conversation_title_generation.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

import '../../../support/openwebui_session_tokens.dart';

const _chatId = 'chat-1';
const _title = 'The drawer';
const _renamed = 'The shelf question';

/// The title's own requests, against [server]: the rename held at [gate],
/// or refused with [failure].
final class _ServerApi extends ApiService {
  _ServerApi(this.server)
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final FakeOpenWebUiServer server;
  Completer<void>? gate;
  final Completer<void> asked = Completer<void>();
  Object? failure;

  final Completer<void> titleAsked = Completer<void>();

  /// Holds the model's title until completed, when set.
  Completer<void>? titleGate;

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) => _send('save', authSnapshot, () async {
    if (!asked.isCompleted) asked.complete();
    await gate?.future;
    final refused = failure;
    if (refused != null) throw refused;
    server.updateChat(id, {'title': title});
  });

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) => _send('read', authSnapshot, () => server.getChatById(id));

  @override
  Future<String?> generateChatTitle({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) => _send('title', authSnapshot, () async {
    if (!titleAsked.isCompleted) titleAsked.complete();
    await titleGate?.future;
    return generatedTitle;
  });

  /// The title the model writes.
  String generatedTitle = _renamed;

  /// The requests this client sent.
  final List<String> sent = [];

  /// Runs once the server has answered each, before the answer is in.
  void Function()? answered;

  /// Closed by a rebuild: it finishes what it sent, and sends no more.
  bool closed = false;

  Future<T> _send<T>(
    String request,
    ApiAuthSnapshot? authSnapshot,
    FutureOr<T> Function() answer,
  ) async {
    if (closed) throw StateError('the client is closed');
    if (authSnapshot != null && !authSnapshotIsCurrent(authSnapshot)) {
      throw StateError('the authorization changed');
    }
    sent.add(request);
    final result = await answer();
    answered?.call();
    return result;
  }
}

/// The signed-in account's database, which a sign-in elsewhere replaces.
final class _SignedInDatabase extends Notifier<AppDatabase> {
  _SignedInDatabase(this.initial);

  final AppDatabase initial;

  @override
  AppDatabase build() => initial;

  void set(AppDatabase database) => state = database;
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _SignedInApi extends Notifier<ApiService?> {
  _SignedInApi(this.initial);

  final ApiService initial;

  @override
  ApiService? build() => initial;

  void signInElsewhere() => state = _ServerApi(FakeOpenWebUiServer());

  void rebuild(_ServerApi? client) {
    (state as _ServerApi?)?.closed = true;
    state = client;
  }
}

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void change() => state = Object();
}

final class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

final class _NoConversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

/// Holds a read of a chat, of the chat list or of the archived list once
/// the server has answered it.
final class _HeldReadClient extends FakeSyncApiClient {
  _HeldReadClient(super.server);

  Future<void>? readGate;
  Completer<void> read = Completer<void>();
  Future<void>? listGate;
  Future<void>? archivedListGate;
  Completer<void> listRead = Completer<void>();

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final answer = await super.getChatRaw(id);
    if (!read.isCompleted) read.complete();
    await readGate;
    return answer;
  }

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) =>
      _held(super.getChatListPage(page), listGate);

  @override
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page) =>
      _held(super.getArchivedChatListPage(page), archivedListGate);

  Future<List<Map<String, dynamic>>> _held(
    Future<List<Map<String, dynamic>>> page,
    Future<void>? gate,
  ) async {
    final answer = await page;
    if (gate == null) return answer;
    if (!listRead.isCompleted) listRead.complete();
    await gate;
    return answer;
  }
}

/// Holds the first write of [title] to a chat row, once [hold] is set:
/// [reached] completes as it gets to the database.
final class _HeldTitleWrite extends QueryInterceptor {
  String? title;
  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final held = hold;
    if (held != null && statement.contains('"chats"') && args.contains(title)) {
      hold = null;
      reached.complete();
      await held.future;
    }
    return executor.runUpdate(statement, args);
  }
}

/// [inner], noting when a chat's lock is asked for: a test waits for the
/// moment a writer queues on a chat, not for turns of the event loop.
final class _LockRequests implements ConversationLocks {
  _LockRequests(this.inner);

  final ConversationLocks inner;
  final _asked = <String, Completer<void>>{};

  /// Completes once the lock of [chatId] is next asked for.
  Future<void> askedFor(String chatId) =>
      (_asked[chatId] ??= Completer<void>()).future;

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runExclusive(chatId, action));

  @override
  Future<T> runTurnWrite<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runTurnWrite(chatId, action));

  @override
  Future<T> runInBackground<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runInBackground(chatId, action));

  @override
  Future<T> lend<T>(String chatId, Future<T> request) =>
      inner.lend(chatId, request);

  Future<T> _noted<T>(String chatId, Future<T> queued) {
    _asked.remove(chatId)?.complete();
    return queued;
  }

  @override
  int get generation => inner.generation;

  @override
  bool get barrierActive => inner.barrierActive;

  @override
  bool get isIdle => inner.isIdle;

  @override
  Future<T> runBarrier<T>(Future<T> Function() action) =>
      inner.runBarrier(action);

  @override
  void remapKeyInPlace({required String fromId, required String toId}) =>
      inner.remapKeyInPlace(fromId: fromId, toId: toId);
}

final class _NoPulls extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  /// The test sends what is queued.
  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

final class _NoCompletions implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw StateError('no answer is asked for here');
}

final class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

/// Somebody else than whose the chats are: those are renamed on their server
/// first.
const _guest = User(
  id: 'someone-else',
  username: 'user',
  email: 'user@example.test',
  role: 'user',
);

void main() {
  late FakeOpenWebUiServer server;
  late _HeldReadClient client;
  late AppDatabase db;
  late _LockRequests locks;
  late IdRemapper remapper;
  late PullSync pull;
  late OutboxDrainer drainer;
  late _ServerApi api;
  late ProviderContainer container;
  late _HeldTitleWrite heldWrites;

  setUp(() async {
    server = FakeOpenWebUiServer();
    client = _HeldReadClient(server);
    heldWrites = _HeldTitleWrite();
    db = AppDatabase(NativeDatabase.memory().interceptWith(heldWrites));
    locks = _LockRequests(ConversationLocks());
    remapper = IdRemapper(db);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: _Clock(),
      backoff: Backoff(jitter: () => 0.0),
      isOnline: () => true,
      completion: _NoCompletions(),
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: _Clock(),
            remapper: remapper,
          ),
        ),
      ],
    );
    api = _ServerApi(server);
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        apiServiceProvider.overrideWithValue(api),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(_guest),
        chatLocksProvider.overrideWithValue(locks),
        modelsProvider.overrideWith(_NoModels.new),
        conversationsProvider.overrideWith(_NoConversations.new),
      ],
    );
    server.seedChat(
      id: _chatId,
      blob: {
        'title': _title,
        'history': {
          'currentId': 'm1',
          'messages': {
            'm1': {
              'id': 'm1',
              'parentId': null,
              'childrenIds': <String>[],
              'role': 'user',
              'content': 'Where did the drawer go?',
              'timestamp': 1000,
            },
          },
        },
      },
      createdAt: 100,
      updatedAt: 100,
    );
    await pull.pullChat(_chatId);
  });

  tearDown(() async {
    container.dispose();
    await remapper.dispose();
    await db.close();
  });

  /// A change of the chat's settings, queued to be saved: the save sends
  /// the whole chat, title included, as stored when it goes.
  Future<void> queueSave() => locks.runExclusive(
    _chatId,
    () => db.chatsDao.patchChatParamsWithOutbox(
      _chatId,
      set: const {'temperature': 0.4},
      updatedAt: 7000,
    ),
  );

  Future<String?> storedTitle() async =>
      (await db.chatsDao.getChat(_chatId))?.title;

  Future<Object?> storedServerTitle() async {
    final row = await db.chatsDao.getChat(_chatId);
    return (jsonDecode(row!.blobMeta) as Map)['blobTitleValue'];
  }

  Object? serverTitle() => server.getChatById(_chatId)!['title'];

  ({void Function() release, Future<void> reached}) holdSave(_ServerApi api) {
    final gate = api.gate = Completer<void>();
    return (release: gate.complete, reached: api.asked.future);
  }

  /// Each way this device writes a chat's title: what it does, whether the
  /// account it was made in is still signed in after it, and the longest
  /// request it waits on, held.
  final titleWrites =
      <
        ({
          String name,
          Future<bool> Function(ProviderContainer) write,
          ({void Function() release, Future<void> reached}) Function(_ServerApi)
          hold,
        })
      >[
        (
          name: 'a rename',
          write: (c) => renameOpenWebUiConversation(c, _chatId, _renamed),
          hold: holdSave,
        ),
        (
          name: 'a generated title',
          write: (c) async => (await generateConversationTitle(
            c,
            _chatId,
            selectedModelId: 'llama3',
          )).current,
          hold: holdSave,
        ),
      ];
  for (final (:name, :write, hold: _) in titleWrites) {
    test('a pull that read the chat before $name does not put the old title '
        'back, nor does the next save', () async {
      final released = Completer<void>();
      client
        ..readGate = released.future
        ..read = Completer<void>();
      final pulling = pull.pullChat(_chatId);
      await client.read.future;

      await write(container);
      released.complete();
      await pulling;

      expect(await storedTitle(), _renamed);
      expect(await storedServerTitle(), _renamed);
      await queueSave();
      await drainer.drain();
      expect(serverTitle(), _renamed);
    });
  }

  test('an archived chat listed before the rename does not get the old title '
      'back, and the rest of the list applies', () async {
    const archivedId = 'chat-archived';
    const otherId = 'chat-archived-elsewhere';
    for (final (id, title) in [
      (archivedId, _title),
      (otherId, 'Renamed elsewhere'),
    ]) {
      server.seedChat(
        id: id,
        blob: {'title': title},
        createdAt: 100,
        updatedAt: 100,
        archived: true,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: id,
        title: _title,
        createdAt: 100,
        updatedAt: 100,
        archived: true,
      );
    }
    final released = Completer<void>();
    client.archivedListGate = released.future;
    final pulling = pull.run();
    await client.listRead.future;

    await renameOpenWebUiConversation(container, archivedId, _renamed);
    released.complete();
    await pulling;

    expect((await db.chatsDao.getChat(archivedId))!.title, _renamed);
    expect((await db.chatsDao.getChat(otherId))!.title, 'Renamed elsewhere');
  });

  test(
    'the full list read before the rename does not put the old title '
    'back, nor does the next save, and the rest of the list applies',
    () async {
      const otherId = 'chat-elsewhere';
      server.seedChat(
        id: otherId,
        blob: {'title': _title},
        createdAt: 100,
        updatedAt: 100,
      );
      await pull.pullChat(otherId);
      server.updateChat(otherId, {'title': 'Renamed elsewhere'});
      final released = Completer<void>();
      client.listGate = released.future;
      final reconciling = DeletionReconcile(
        client: client,
        db: db,
        locks: locks,
        clock: _Clock(),
      ).run(ReconcileReason.manualRefresh);
      await client.listRead.future;

      await renameOpenWebUiConversation(container, _chatId, _renamed);
      released.complete();
      await reconciling;

      expect((await db.chatsDao.getChat(otherId))!.title, 'Renamed elsewhere');
      expect(await storedTitle(), _renamed);
      expect(await storedServerTitle(), _renamed);
      await queueSave();
      await drainer.drain();
      expect(serverTitle(), _renamed);
    },
  );

  test('a copy of the chat read before the rename and shown in the chat list '
      'does not put the old title back', () async {
    final chats = container.read(conversationsProvider.notifier);
    await container.read(conversationsProvider.future);
    final readBefore = Conversation(
      id: _chatId,
      title: _title,
      createdAt: DateTime.utc(2026, 11, 1),
      updatedAt: DateTime.utc(2026, 11, 1),
    );
    Future<void> written() => locks.runExclusive(_chatId, () async {});

    await renameOpenWebUiConversation(container, _chatId, _renamed);
    chats.upsertConversation(readBefore);
    await written();
    expect(await storedTitle(), _renamed);

    chats.updateConversation(_chatId, (_) => readBefore);
    await written();
    expect(await storedTitle(), _renamed);
  });

  test('a save of the chat on its way when it is renamed lands first, and '
      'the rename stays', () async {
    await queueSave();
    final held = Completer<void>();
    final sent = Completer<void>();
    client
      ..updateChatGate = held.future
      ..onUpdateChat = (_, _) => sent.complete();
    final draining = drainer.drain();
    await sent.future;

    final renaming = renameOpenWebUiConversation(container, _chatId, _renamed);
    held.complete();
    await draining;
    await renaming;

    expect(serverTitle(), _renamed);
    expect(await storedTitle(), _renamed);
  });

  test('a save queued when the chat is renamed sends the new title, which '
      'shows at once', () async {
    await queueSave();

    await renameOpenWebUiConversation(container, _chatId, _renamed);
    expect(await storedTitle(), _renamed);

    await drainer.drain();
    await pull.pullChat(_chatId);
    expect(serverTitle(), _renamed);
    expect(await storedTitle(), _renamed);
  });

  test('a rename that waited for a generated title is the title stored, '
      'shown, and sent by the next save', () async {
    const generated = 'Made by the model';
    api
      ..generatedTitle = generated
      ..gate = Completer<void>();
    final chats = container.read(conversationsProvider.notifier);
    await container.read(conversationsProvider.future);
    chats.upsertConversation(
      Conversation(
        id: _chatId,
        title: _title,
        createdAt: DateTime.utc(2026, 11, 1),
        updatedAt: DateTime.utc(2026, 11, 1),
      ),
    );
    final generating = generateConversationTitle(
      container,
      _chatId,
      selectedModelId: 'llama3',
    );
    await api.asked.future;
    // Behind the title generation's locks, which hold for its server write.
    final renaming = renameOpenWebUiConversation(container, _chatId, _renamed);
    api.gate!.complete();
    await generating;
    await renaming;
    await locks.runExclusive(_chatId, () async {});

    expect(serverTitle(), _renamed);
    expect(await storedTitle(), _renamed);
    expect(await storedServerTitle(), _renamed);
    expect(
      container.read(conversationsProvider).requireValue.single.title,
      _renamed,
    );
    await queueSave();
    await drainer.drain();
    expect(serverTitle(), _renamed);
  });

  test('a title event received while a rename waits for the chat does not '
      'replace the rename, stored or shown', () async {
    final chats = container.read(conversationsProvider.notifier);
    await container.read(conversationsProvider.future);
    chats.upsertConversation(
      Conversation(
        id: _chatId,
        title: _title,
        createdAt: DateTime.utc(2026, 11, 1),
        updatedAt: DateTime.utc(2026, 11, 1),
      ),
    );
    final saving = Completer<void>();
    final save = locks.runExclusive(_chatId, () => saving.future);
    final renameQueued = locks.askedFor(_chatId);
    final renaming = renameOpenWebUiConversation(container, _chatId, _renamed);
    await renameQueued;

    chats.applyServerGeneratedTitle(_chatId, 'Made by the server');
    saving.complete();
    await save;
    await renaming;
    await locks.runExclusive(_chatId, () async {});

    expect(await storedTitle(), _renamed);
    expect(await storedServerTitle(), _renamed);
    expect(
      container.read(conversationsProvider).requireValue.single.title,
      _renamed,
    );
    await queueSave();
    await drainer.drain();
    expect(serverTitle(), _renamed);
  });

  group('another device\'s title pulled while a title written here is still '
      'being stored', () {
    // The chat list as the apps have it: read from the database.
    late ProviderContainer listed;

    setUp(() {
      final onDevice = AppDatabase(NativeDatabase.memory());
      addTearDown(onDevice.close);
      listed = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          directLocalDatabaseProvider.overrideWithValue(onDevice),
          apiServiceProvider.overrideWithValue(api),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          chatLocksProvider.overrideWithValue(locks),
          modelsProvider.overrideWith(_NoModels.new),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(_guest),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(_NoPulls.new),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      addTearDown(listed.dispose);
    });

    for (final (:name, :write, hold: _) in titleWrites) {
      test('is the title kept, shown and saved after $name', () async {
        const elsewhere = 'Renamed on another device';
        final shown = listed.listen(conversationsProvider, (_, _) {});
        addTearDown(shown.close);
        await listed.read(conversationsProvider.future);
        server.tick(200);
        heldWrites
          ..title = _renamed
          ..hold = Completer<void>();
        final stored = heldWrites.hold!;

        final writing = write(listed);
        await heldWrites.reached.future;
        // Written on the server, and stored once the chat is free: another
        // device renames it meanwhile, and a pull reads that and waits.
        server
          ..tick()
          ..updateChat(_chatId, {'title': elsewhere});
        final pullQueued = locks.askedFor(_chatId);
        final pulling = pull.pullChat(_chatId);
        await pullQueued;
        stored.complete();
        await writing;
        // Shown again by the caller, as the phone does after a rename: the
        // list's copy of the title written here, written behind the pull.
        listed
            .read(conversationsProvider.notifier)
            .updateConversation(_chatId, (c) => c.copyWith(title: _renamed));
        await pulling;
        await locks.runExclusive(_chatId, () async {});

        expect(await storedTitle(), elsewhere);
        expect(await storedServerTitle(), elsewhere);
        // The list follows the database a moment after each write (a real
        // timer gathers them); read afresh, it shows what is stored.
        listed.invalidate(conversationsProvider);
        expect(
          (await listed.read(conversationsProvider.future)).single.title,
          elsewhere,
        );
        await queueSave();
        await drainer.drain();
        expect(serverTitle(), elsewhere);
      });
    }
  });

  test('the name a chat has, given again, is sent nowhere, and its waiting '
      'request asks for no other', () async {
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: _chatId,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'm2',
        model: 'llama3',
      ).toJson(),
    );

    await renameOpenWebUiConversation(container, _chatId, _title);

    expect(api.sent, isEmpty);
    expect(await db.outboxDao.completionNamed(_chatId, 'm2'), isTrue);
  });

  for (final (made, title) in [
    (ConversationTitleOutcome.saved, _renamed),
    (ConversationTitleOutcome.unchanged, _title),
  ]) {
  test('a title asked for by hand is a choice, ${made.name}: a waiting request '
      'asks for no other', () async {
    api.generatedTitle = title;
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: _chatId,
      payload: const RequestCompletionPayload(
        assistantMessageId: 'm2',
        model: 'llama3',
      ).toJson(),
    );

    final answer = await generateConversationTitle(
      container,
      _chatId,
      selectedModelId: 'llama3',
    );

    expect(answer.outcome, made);
    expect(await db.outboxDao.completionNamed(_chatId, 'm2'), isTrue);
  });
  }

  test('a rename the server refuses leaves the chat its title', () async {
    api.failure = Exception('refused');

    await expectLater(
      renameOpenWebUiConversation(container, _chatId, _renamed),
      throwsException,
    );
    expect(await storedTitle(), _title);
    expect(serverTitle(), _title);
  });

  group('a chat of the account\'s own is renamed here first', () {
    late ProviderContainer own;

    setUp(() async {
      own = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          apiServiceProvider.overrideWithValue(api),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          currentUserProvider2.overrideWithValue(
            _guest.copyWith(id: FakeOpenWebUiServer.userId),
          ),
          chatLocksProvider.overrideWithValue(locks),
          modelsProvider.overrideWith(_NoModels.new),
          conversationsProvider.overrideWith(_NoConversations.new),
          syncEngineProvider.overrideWith(_NoPulls.new),
        ],
      );
      addTearDown(own.dispose);
      await own.read(conversationsProvider.future);
      own
          .read(conversationsProvider.notifier)
          .upsertConversation(
            Conversation(
              id: _chatId,
              title: _title,
              createdAt: DateTime.utc(2026, 11, 1),
              updatedAt: DateTime.utc(2026, 11, 1),
            ),
          );
    });

    Future<void> rename() =>
        renameOpenWebUiConversation(own, _chatId, _renamed);

    /// Shown and stored here, before and after it was sent.
    Future<void> checkRenamed() async {
      for (final sent in [false, true]) {
        if (sent) {
          await drainer.drain();
          await pull.pullChat(_chatId);
          expect(serverTitle(), _renamed);
          expect(await storedServerTitle(), _renamed);
        }
        await locks.runExclusive(_chatId, () async {});
        expect(await storedTitle(), _renamed);
        expect(
          own.read(conversationsProvider).requireValue.single.title,
          _renamed,
        );
      }
      expect(api.sent, isNot(contains('save')));
    }

    test('also while a pull that read it before is stored', () async {
      final released = Completer<void>();
      client.readGate = released.future;
      final pulling = pull.pullChat(_chatId);
      await client.read.future;

      await rename();
      released.complete();
      await pulling;

      await checkRenamed();
    });

    test('also while a save of it is on its way', () async {
      await queueSave();
      final held = Completer<void>(), sent = Completer<void>();
      client
        ..updateChatGate = held.future
        ..onUpdateChat = (_, _) {
          if (!sent.isCompleted) sent.complete();
        };
      final draining = drainer.drain();
      await sent.future;

      await rename();
      expect(await storedTitle(), _renamed);
      held.complete();
      await draining;

      await checkRenamed();
    });

    test('and an older title from its server doesn\'t replace it', () async {
      await rename();
      own
          .read(conversationsProvider.notifier)
          .applyServerGeneratedTitle(_chatId, 'Made by the server');

      await checkRenamed();
    });

    test('and a title being generated leaves it', () async {
      api
        ..generatedTitle = 'Made by the model'
        ..titleGate = Completer<void>();
      final generating = generateConversationTitle(
        own,
        _chatId,
        selectedModelId: 'llama3',
      );
      await api.titleAsked.future;
      await rename();
      api.titleGate!.complete();

      expect((await generating).outcome, ConversationTitleOutcome.kept);
      await checkRenamed();
    });

    for (final (how, titles) in [
      ('chosen', [_renamed]),
      ('chosen again after another', [_renamed, _title]),
      ('confirmed', [_title]),
    ]) {
      test('and a title $how while the server takes the model\'s stays, there '
          'too', () async {
        api
          ..generatedTitle = 'Made by the model'
          ..gate = Completer<void>();
        final generating = generateConversationTitle(
          own,
          _chatId,
          selectedModelId: 'llama3',
        );
        await api.asked.future;
        for (final title in titles) {
          await renameOpenWebUiConversation(own, _chatId, title);
        }
        api.gate!.complete();

        expect((await generating).outcome, ConversationTitleOutcome.kept);
        expect(await storedTitle(), titles.last);
        expect(
          own.read(conversationsProvider).requireValue.single.title,
          titles.last,
        );
        await drainer.drain();
        await pull.pullChat(_chatId);
        expect(serverTitle(), titles.last);
        expect(await storedTitle(), titles.last);
      });
    }

    test('and a later one of another device stays', () async {
      const elsewhere = 'Renamed on another device';
      await rename();
      await drainer.drain();
      server
        ..tick(200)
        ..updateChat(_chatId, {'title': elsewhere});
      await pull.pullChat(_chatId);

      expect(await storedTitle(), elsewhere);
      await queueSave();
      await drainer.drain();
      expect(serverTitle(), elsewhere);
    });

    test('with the name it has, it sends nothing, and its waiting request '
        'asks for no other', () async {
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: _chatId,
        payload: const RequestCompletionPayload(
          assistantMessageId: 'm2',
          model: 'llama3',
        ).toJson(),
      );

      await renameOpenWebUiConversation(own, _chatId, _title);

      expect((await db.outboxDao.pendingChatEdits(_chatId)).title, isFalse);
      expect(await db.outboxDao.completionNamed(_chatId, 'm2'), isTrue);
    });
  });

  group('in the database of the account the title was written in', () {
    late bool warnedOfReopening;
    late Directory folder;
    late DatabaseManager databases;
    late NotifierProvider<_SignedInApi, ApiService?> signedInApi;
    late NotifierProvider<_SignedInDatabase, AppDatabase> signedInDatabase;
    late NotifierProvider<_Session, Object> session;
    late ProviderContainer signedIn;
    // Holds a read of the account's configuration.
    late Completer<ServerConfig?> configRead;

    // The account's database is opened again once it has closed.
    setUpAll(() {
      warnedOfReopening = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    });

    tearDownAll(() {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnedOfReopening;
    });

    setUp(() async {
      configRead = Completer<ServerConfig?>()..complete(null);
      folder = Directory.systemTemp.createTempSync('conduit_rename');
      databases = DatabaseManager(
        databaseDirectory: () async => folder,
        openDatabase: (name) =>
            AppDatabase(NativeDatabase(File('${folder.path}/$name.sqlite'))),
      );
      final accountA = databases.openForServerId('account-a');
      await PullSync(
        client: FakeSyncApiClient(server),
        db: accountA,
        locks: ConversationLocks(),
      ).pullChat(_chatId);
      signedInApi = NotifierProvider<_SignedInApi, ApiService?>(
        () => _SignedInApi(api),
      );
      signedInDatabase = NotifierProvider<_SignedInDatabase, AppDatabase>(
        () => _SignedInDatabase(accountA),
      );
      session = NotifierProvider<_Session, Object>(_Session.new);
      signedIn = ProviderContainer(
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWith(
            (ref) => ref.watch(signedInDatabase),
          ),
          databaseManagerProvider.overrideWithValue(databases),
          apiServiceProvider.overrideWith((ref) => ref.watch(signedInApi)),
          activeServerProvider.overrideWith((ref) => configRead.future),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(session),
          ),
        ],
      );
    });

    tearDown(() async {
      signedIn.dispose();
      await databases.closeAll();
      folder.deleteSync(recursive: true);
    });

    test('a save drained by the account signed in to again does not land '
        'over a rename made before the switches', () async {
      final accountA = signedIn.read(appDatabaseProvider)!;
      // The locks the rename takes.
      final renameLocks = signedIn.read(chatLocksProvider);
      final remapper = IdRemapper(accountA);
      addTearDown(remapper.dispose);
      final saves = FakeSyncApiClient(server);
      await signedIn
          .read(chatLocksProvider)
          .runExclusive(
            _chatId,
            () => accountA.chatsDao.patchChatParamsWithOutbox(
              _chatId,
              set: const {'temperature': 0.4},
              updatedAt: 7000,
            ),
          );
      api.gate = Completer<void>();
      final renaming = renameOpenWebUiConversation(signedIn, _chatId, _renamed);
      await api.asked.future;

      // Away and back while the rename is out: the account's database comes
      // back as it was, leased.
      final accountB = databases.openForServerId('account-b');
      signedIn.read(signedInDatabase.notifier).set(accountB);
      // The other account's sync takes its locks.
      signedIn.read(chatLocksProvider);
      expect(databases.openForServerId('account-a'), same(accountA));
      signedIn.read(signedInDatabase.notifier).set(accountA);

      // The account's sync, as it starts again, drains the queued save.
      final saveHeld = Completer<void>();
      saves.updateChatGate = saveHeld.future;
      final locks = _LockRequests(signedIn.read(chatLocksProvider));
      final drainQueued = locks.askedFor(_chatId);
      final draining = OutboxDrainer(
        db: accountA,
        clock: _Clock(),
        backoff: Backoff(jitter: () => 0.0),
        isOnline: () => true,
        completion: _NoCompletions(),
        adapters: [
          ChatAdapter(
            pull: PullSync(client: saves, db: accountA, locks: locks),
            push: PushSync(
              client: saves,
              db: accountA,
              chatLocks: locks,
              folderLocks: signedIn.read(folderLocksProvider),
              clock: _Clock(),
              remapper: remapper,
            ),
          ),
        ],
      ).drain();
      await drainQueued;
      api.gate!.complete();
      await renaming;
      saveHeld.complete();
      await draining;

      expect(serverTitle(), _renamed);
      expect((await accountA.chatsDao.getChat(_chatId))!.title, _renamed);
      expect(locks.inner, same(renameLocks));
    });

    test('a rename answered once the session\'s client was rebuilt is the '
        'signed-in account\'s', () async {
      final gate = api.gate = Completer<void>();
      final renaming = renameOpenWebUiConversation(signedIn, _chatId, _renamed);
      await api.asked.future;
      signedIn.read(signedInApi.notifier).rebuild(_ServerApi(server));
      gate.complete();

      expect(await renaming, isTrue);
      final chats = signedIn.read(appDatabaseProvider)!.chatsDao;
      expect((await chats.getChat(_chatId))!.title, _renamed);
    });

    test('a rename that waited for the chat goes through the client rebuilt '
        'meanwhile', () async {
      final busy = Completer<void>();
      final save = signedIn
          .read(chatLocksProvider)
          .runExclusive(_chatId, () => busy.future);
      final rebuilt = _ServerApi(server);

      final renaming = renameOpenWebUiConversation(signedIn, _chatId, _renamed);
      signedIn.read(signedInApi.notifier).rebuild(rebuilt);
      busy.complete();
      await save;

      expect(await renaming, isTrue);
      expect(rebuilt.asked.isCompleted, isTrue);
      expect(api.asked.isCompleted, isFalse);
      expect(serverTitle(), _renamed);
    });

    test('a rename whose turn comes while a route change reads the '
        'configuration goes through the client it brings', () async {
      final busy = Completer<void>();
      final save = signedIn
          .read(chatLocksProvider)
          .runExclusive(_chatId, () => busy.future);
      final rebuilt = _ServerApi(server);

      final renaming = renameOpenWebUiConversation(signedIn, _chatId, _renamed);
      configRead = Completer<ServerConfig?>();
      signedIn.invalidate(activeServerProvider);
      signedIn.read(signedInApi.notifier).rebuild(null);
      busy.complete();
      await save;
      await pumpEventQueue();
      signedIn.read(signedInApi.notifier).rebuild(rebuilt);
      configRead.complete(null);

      expect(await renaming, isTrue);
      expect(rebuilt.asked.isCompleted, isTrue);
      expect(serverTitle(), _renamed);
    });

    test('a rename of a chat the server does not have that waited while the '
        'session changed is not stored', () async {
      const unsent = 'local:drawer';
      final account = signedIn.read(appDatabaseProvider)!;
      await account.chatsDao.upsertEnvelopeStub(
        id: unsent,
        title: _title,
        createdAt: 100,
        updatedAt: 100,
      );
      final busy = Completer<void>();
      final save = signedIn
          .read(chatLocksProvider)
          .runExclusive(unsent, () => busy.future);

      final refused = expectLater(
        renameOpenWebUiConversation(signedIn, unsent, _renamed),
        throwsA(isA<OpenWebUiAccountChangedException>()),
      );
      signedIn.read(session.notifier).change();
      busy.complete();
      await save;
      await refused;

      expect((await account.chatsDao.getChat(unsent))!.title, _title);
      expect(await account.outboxDao.activeForChat(unsent), isEmpty);
    });

    test('a rename that waited for the chat while the session changed is not '
        'sent', () async {
      final busy = Completer<void>();
      final save = signedIn
          .read(chatLocksProvider)
          .runExclusive(_chatId, () => busy.future);

      final refused = expectLater(
        renameOpenWebUiConversation(signedIn, _chatId, _renamed),
        throwsA(isA<OpenWebUiAccountChangedException>()),
      );
      signedIn.read(session.notifier).change();
      busy.complete();
      await save;
      await refused;

      expect(api.asked.isCompleted, isFalse);
      expect(serverTitle(), _title);
    });

    for (final (:point, :before, :after) in [
      (
        point: 'while the model writes',
        before: ['read', 'title'],
        after: ['read', 'save'],
      ),
      (
        point: 'just before the title is saved',
        before: ['read', 'title', 'read'],
        after: ['save'],
      ),
      (
        point: 'as the title is saved',
        before: ['read', 'title', 'read', 'save'],
        after: <String>[],
      ),
    ]) {
      /// Generates a title, with [change] made as the last of [before] is
      /// answered.
      Future<GeneratedConversationTitle> generate(void Function() change) {
        api.answered = () {
          if (api.sent.length == before.length) change();
        };
        return generateConversationTitle(
          signedIn,
          _chatId,
          selectedModelId: 'llama3',
        );
      }

      for (final reads in [false, if (after.isNotEmpty) true]) {
        test('a title is saved through the client rebuilt $point'
            '${reads ? ', once the configuration was read' : ''}', () async {
          final rebuilt = _ServerApi(server);

          final generated = await generate(() {
            final client = signedIn.read(signedInApi.notifier);
            if (!reads) return client.rebuild(rebuilt);
            configRead = Completer<ServerConfig?>();
            signedIn.invalidate(activeServerProvider);
            client.rebuild(null);
            unawaited(
              pumpEventQueue().then((_) {
                client.rebuild(rebuilt);
                configRead.complete(null);
              }),
            );
          });

          expect(generated.outcome, ConversationTitleOutcome.saved);
          expect(generated.current, isTrue);
          expect(api.sent, before);
          expect(rebuilt.sent, after);
          expect(serverTitle(), _renamed);
          final chats = signedIn.read(appDatabaseProvider)!.chatsDao;
          expect((await chats.getChat(_chatId))!.title, _renamed);
        });
      }

      test('a title is saved with the token renewed $point', () async {
        String token(int exp) =>
            sessionToken(user: 'user', session: 'session', exp: exp);
        api.updateAuthToken(token(4102444800));
        final generated = await generate(
          () => api.updateAuthToken(token(4102444860)),
        );

        expect(generated.outcome, ConversationTitleOutcome.saved);
        expect(generated.current, isTrue);
        expect(api.sent, [...before, ...after]);
        expect(serverTitle(), _renamed);
      });

      if (after.isEmpty) continue;
      // The client may be the one kept, or another: neither is asked.
      for (final rebuilds in [false, true]) {
        test('nothing more is sent once the session changed $point'
            '${rebuilds ? ', with a new client' : ''}', () async {
          final next = _ServerApi(server);

          await expectLater(
            generate(() {
              signedIn.read(session.notifier).change();
              if (rebuilds) signedIn.read(signedInApi.notifier).rebuild(next);
            }),
            throwsA(isA<OpenWebUiAccountChangedException>()),
          );

          expect(api.sent, before);
          expect(next.sent, isEmpty);
          expect(serverTitle(), _title);
        });
      }
    }

    for (final (label, title) in [('no title', ''), ('the same title', _title)]) {
      test('$label written for a session that has changed since is nothing to '
          'tell the next one', () async {
        api
          ..generatedTitle = title
          ..answered = () {
            if (api.sent.last == 'title') {
              signedIn.read(session.notifier).change();
            }
          };

        await expectLater(
          generateConversationTitle(
            signedIn,
            _chatId,
            selectedModelId: 'llama3',
          ),
          throwsA(isA<OpenWebUiAccountChangedException>()),
        );
        expect(api.sent, ['read', 'title']);
      });
    }

    for (final (:name, :write, :hold) in titleWrites) {
      test(
        '$name the server took as another server\'s account was signed '
        'in to is stored with the chats it was made in, and succeeds',
        () async {
          final held = hold(api);
          final writing = write(signedIn);
          await held.reached;
          final accountB = databases.openForServerId('account-b');
          signedIn.read(session.notifier).change();
          signedIn.read(signedInApi.notifier).signInElsewhere();
          signedIn.read(signedInDatabase.notifier).set(accountB);
          // No milestone to wait for: room for a database closed under the
          // write, were it not leased, to finish closing first.
          await pumpEventQueue();
          held.release();

          expect(await writing, isFalse);
          expect(serverTitle(), _renamed);
          // Nothing of it in the other account's chats, which can hold
          // another chat under the same id.
          expect(await accountB.chatsDao.getChat(_chatId), isNull);
          expect(accountB.chatsDao.titleWrittenSince(_chatId, 0), isFalse);
          if (databases.openForServerIdIfReady('account-a')
              case DatabaseOpenDeferred(:final retryAfter)) {
            await retryAfter;
          }
          final accountA = databases.openForServerId('account-a');
          expect((await accountA.chatsDao.getChat(_chatId))!.title, _renamed);
        },
      );

      test('$name asked for once another server\'s account was signed in to '
          'is not sent', () async {
        databases.openForServerId('account-b');

        await expectLater(
          write(signedIn),
          throwsA(isA<OpenWebUiAccountChangedException>()),
        );
        expect(api.asked.isCompleted, isFalse);
        expect(api.titleAsked.isCompleted, isFalse);
        expect(serverTitle(), _title);
      });
    }
  });
}
