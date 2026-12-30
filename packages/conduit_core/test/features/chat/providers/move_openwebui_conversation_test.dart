import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

User _user(String id) =>
    User(id: id, username: 'user', email: 'user@example.test', role: 'user');

void main() {
  late AppDatabase db;
  late AppDatabase direct;
  late FakeOpenWebUiServer server;
  late _FolderApi api;
  late ProviderContainer container;

  /// Who is signed in: the one whose chats the server's are, unless said.
  late User reader;
  late bool warned;

  // Holds a read of the account's configuration.
  late Completer<ServerConfig?> configRead;

  final client = NotifierProvider<_Held<_FolderApi?>, _FolderApi?>(
    () => _Held(api),
  );
  final session = NotifierProvider<_Held<Object>, Object>(
    () => _Held(Object()),
  );

  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  PullSync pullThrough(SyncApiClient client) => PullSync(
    client: client,
    db: db,
    locks: container.read(chatLocksProvider),
  );

  setUp(() {
    reader = _user(FakeOpenWebUiServer.userId);
    db = AppDatabase(NativeDatabase.memory());
    direct = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer()
      ..seedFolder('folder-sea')
      ..seedFolder('folder-sky')
      ..seedFolder('folder-shore');
    api = _FolderApi(server);
    configRead = Completer<ServerConfig?>()..complete(null);
    container = ProviderContainer(
      overrides: [
        openWebUiStorageOpenOverrides(database: db).first,
        // Gone with the client, as while the configuration is read.
        appDatabaseProvider.overrideWith(
          (ref) => ref.watch(client) == null ? null : db,
        ),
        directLocalDatabaseProvider.overrideWithValue(direct),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWith((ref) => reader),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(
          () => _NamedPullsOnly(
            (id) => pullThrough(FakeSyncApiClient(server)).pullChat(id),
          ),
        ),
        reviewerModeProvider.overrideWithValue(false),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        apiServiceProvider.overrideWith((ref) => ref.watch(client)),
        activeServerProvider.overrideWith((ref) => configRead.future),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(session),
        ),
      ],
    );
    addTearDown(db.close);
    addTearDown(direct.close);
    addTearDown(api.dispose);
    addTearDown(container.dispose);
  });

  final id = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.openWebUi,
  ).scopedId;

  void seed(String? folderId, {int updatedAt = 100}) => server.seedChat(
    id: 'chat-kite',
    blob: {
      'title': 'Kite festival',
      'history': {
        'currentId': 'q1',
        'messages': {
          'q1': {
            'id': 'q1',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'When is the kite festival?',
            'timestamp': 1001,
          },
        },
      },
    },
    createdAt: 100,
    updatedAt: updatedAt,
    folderId: folderId,
  );

  Future<void> store(String? folderId) async {
    seed(folderId);
    await pullThrough(FakeSyncApiClient(server)).pullChat('chat-kite');
  }

  /// Sends what is queued, as the outbox does.
  Future<void> send() async {
    final client = FakeSyncApiClient(server);
    final locks = container.read(chatLocksProvider);
    final remapper = IdRemapper(db);
    await OutboxDrainer(
      db: db,
      clock: container.read(syncClockProvider),
      backoff: Backoff(jitter: () => 0.0),
      isOnline: () => true,
      completion: _NoCompletions(),
      adapters: [
        ChatAdapter(
          pull: pullThrough(client),
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: container.read(syncClockProvider),
            remapper: remapper,
          ),
        ),
      ],
    ).drain();
    await remapper.dispose();
    expect(await db.select(db.outboxOps).get(), isEmpty);
  }

  Future<String?> stored() async =>
      (await db.chatsDao.getChat('chat-kite'))!.folderId;

  for (final (label, before, after) in [
    ('into a folder', null, 'folder-sky'),
    ('to another folder', 'folder-sea', 'folder-sky'),
    ('out of its folder', 'folder-sea', null),
  ]) {
    test('a chat past the listed page moved $label is stored there', () async {
      await store(before);
      await db.batch(
        (batch) => batch.insertAll(db.chats, [
          for (var i = 0; i < 200; i++)
            ChatsCompanion.insert(
              id: 'newer-$i',
              title: 'Newer $i',
              createdAt: 200,
              updatedAt: 200,
            ),
        ]),
      );
      container.listen(conversationsProvider, (_, _) {});
      final listed = await container.read(conversationsProvider.future);
      expect(listed.map((chat) => chat.id), isNot(contains('chat-kite')));

      await moveOpenWebUiConversation(container, id, after);

      expect(await stored(), after);
      expect((await db.chatsDao.getChat('chat-kite'))!.updatedAt, 100);
      await send();
      expect(await stored(), after);
      expect(server.getChatById('chat-kite')!['folder_id'], after);
    });

    test('a chat moved $label before the list has loaded is stored '
        'there', () async {
      await store(before);

      await moveOpenWebUiConversation(container, id, after);

      expect(await stored(), after);
    });

    test('a pull that read the chat before it was moved $label does not put '
        'the old folder back', () async {
      await store(before);
      seed(before, updatedAt: 200);
      final late = _LateReadClient(server);
      final pulling = pullThrough(late).pullChat('chat-kite');
      await late.taken.future;

      await moveOpenWebUiConversation(container, id, after);
      late.released.complete();
      await pulling;

      expect(await stored(), after);
      await send();
      await pullThrough(FakeSyncApiClient(server)).pullChat('chat-kite');
      expect(await stored(), after);
    });
  }

  for (final sentBetween in [false, true]) {
    final when = sentBetween ? 'later' : 'right after';

    /// Where the chat is, here and there, once all is sent.
    Future<void> checkPlace({String? folderId, required bool archived}) async {
      await send();
      await pullThrough(FakeSyncApiClient(server)).pullChat('chat-kite');
      final here = (await db.chatsDao.getChat('chat-kite'))!;
      final there = server.getChatById('chat-kite')!;
      expect((here.folderId, here.archived), (folderId, archived));
      expect((there['folder_id'], there['archived']), (folderId, archived));
    }

    // Each does the other's opposite on the server: a move into a folder takes
    // the chat out of the archive, and the archive takes it out of its folder.
    test('a chat moved, and archived $when, ends in the archive', () async {
      await store('folder-sea');
      await moveOpenWebUiConversation(container, id, 'folder-sky');
      if (sentBetween) await send();
      await archiveConversation(container, id, true);

      expect((await db.chatsDao.getChat('chat-kite'))!.archived, isTrue);
      await checkPlace(archived: true);
    });

    test('a chat archived, and moved into a folder $when, ends in the '
        'folder', () async {
      await store(null);
      await archiveConversation(container, id, true);
      if (sentBetween) await send();
      await moveOpenWebUiConversation(container, id, 'folder-sky');

      expect((await db.chatsDao.getChat('chat-kite'))!.archived, isFalse);
      await checkPlace(folderId: 'folder-sky', archived: false);
    });
  }

  test('a chat whose first pull was under way as it was moved is stored in '
      'its new folder', () async {
    seed('folder-sea');
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;

    api.moved = () => seed('folder-sky');
    await moveOpenWebUiConversation(container, id, 'folder-sky');
    late.released.complete();
    await pulling;

    expect(await stored(), 'folder-sky');
  });

  test('a chat moved into a folder deleted here since it was offered is '
      'stored in none', () async {
    await store('folder-sea');
    db.foldersDao.noteDeletedHere({'folder-sky'});

    await moveOpenWebUiConversation(container, id, 'folder-sky');

    expect(await stored(), isNull);
  });

  test('a folder the server chose is no move made here: a pull under way '
      'stores the one it read', () async {
    await store('folder-sea');
    seed('folder-sky', updatedAt: 200);
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;

    await db.chatsDao.updateEnvelope('chat-kite', folderId: const Value(null));
    late.released.complete();
    await pulling;

    expect(await stored(), 'folder-sky');
  });

  test('a chat moved here and then elsewhere stays there as an older pull '
      'lands', () async {
    await store('folder-sea');
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;
    await moveOpenWebUiConversation(container, id, 'folder-sky');
    await send();

    await store('folder-shore');
    late.released.complete();
    await pulling;

    expect(await stored(), 'folder-shore');
  });

  test('a stale copy the merge refuses does not make its folder the latest '
      'known', () async {
    await store('folder-sea');
    await moveOpenWebUiConversation(container, id, 'folder-sky');
    await send();
    seed('folder-shore', updatedAt: 200);
    await pullThrough(FakeSyncApiClient(server)).pullChat('chat-kite');
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;

    final refused = await container
        .read(chatLocksProvider)
        .runExclusive(
          'chat-kite',
          () => db.chatsDao.mergeServerChat(
            server: const ChatRows(
              chat: ChatRowData(
                id: 'chat-kite',
                title: 'Kite festival',
                folderId: 'folder-sky',
                createdAt: 100,
                updatedAt: 100,
              ),
              blobHadTitle: true,
              blobHadHistory: false,
            ),
            readAt: db.chatsDao.beginServerRead(),
          ),
        );
    expect(refused.staleRead, isTrue);
    late.released.complete();
    await pulling;

    expect(await stored(), 'folder-shore');
  });

  test('a chat moved here into a folder deleted since does not go back to it '
      'as an older pull lands', () async {
    await store('folder-sea');
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;
    await moveOpenWebUiConversation(container, id, 'folder-sky');

    // As deleting a folder takes its chats out of it.
    await db.chatsDao.updateEnvelope('chat-kite', folderId: const Value(null));
    late.released.complete();
    await pulling;

    expect(await stored(), isNull);
  });

  test('a folder a pin refresh read is no move made here: a pull under way '
      'stores the one it read', () async {
    await store('folder-sea');
    await moveOpenWebUiConversation(container, id, 'folder-sky');
    await send();
    seed('folder-shore', updatedAt: 200);
    final late = _LateReadClient(server);
    final pulling = pullThrough(late).pullChat('chat-kite');
    await late.taken.future;

    await db.chatsDao.applyServerPinAndArchive(
      'chat-kite',
      folderId: const Value('folder-sea'),
    );
    late.released.complete();
    await pulling;

    expect(await stored(), 'folder-shore');
  });

  test('a listed chat moved here is stored once, so a pull waiting behind the '
      'move keeps the folder it read', () async {
    await store('folder-sea');
    container.listen(conversationsProvider, (_, _) {});
    await container.read(conversationsProvider.future);
    final locks = container.read(chatLocksProvider);

    await moveOpenWebUiConversation(container, id, 'folder-sky');
    // As a pull that read a later move of another device's stores it.
    await locks.runExclusive(
      'chat-kite',
      () => db.chatsDao.updateEnvelope(
        'chat-kite',
        folderId: const Value('folder-shore'),
      ),
    );
    await pumpEventQueue();
    await locks.runExclusive('chat-kite', () async {});

    expect(await stored(), 'folder-shore');
  });

  test('a chat this device does not hold is stored in the folder it was moved '
      'to', () async {
    seed('folder-sea');
    api.moved = () => seed('folder-sky');

    await moveOpenWebUiConversation(container, id, 'folder-sky');

    expect(await stored(), 'folder-sky');
  });

  test('a chat this device does not hold is stored once it was '
      'pinned', () async {
    seed(null);
    api.moved = () => server.togglePin('chat-kite');

    await pinConversation(container, id, true);

    expect((await db.chatsDao.getChat('chat-kite'))!.pinned, isTrue);
  });

  test('a chat this device did not hold is in its folder\'s listing once it '
      'was moved', () async {
    seed('folder-sea');
    api.moved = () => seed('folder-sky');
    final listing = folderConversationSummariesProvider('folder-sky');
    container.listen(listing, (_, _) {});
    expect(await container.read(listing.future), isEmpty);

    await moveOpenWebUiConversation(container, id, 'folder-sky');

    final listed = await container.read(listing.future);
    expect(listed.map((chat) => chat.id), ['chat-kite']);
  });

  test('a move of a server chat named by its raw id leaves an on-device chat '
      'with the same id where it is, listed and open', () async {
    await direct
        .into(direct.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'chat-kite',
            title: 'On this device',
            createdAt: 100,
            updatedAt: 100,
          ),
        );
    container.listen(conversationsProvider, (_, _) {});
    final listed = await container.read(conversationsProvider.future);
    expect(listed.single.title, 'On this device');
    container.read(activeConversationProvider.notifier).set(listed.single);

    await moveOpenWebUiConversation(container, 'chat-kite', 'folder-sky');

    expect(
      container.read(conversationsProvider).requireValue.single.folderId,
      isNull,
    );
    expect(container.read(activeConversationProvider)?.folderId, isNull);
  });

  for (final (label, onDevice) in [
    (
      'scoped to the device\'s store',
      const ChatStorageIdentity(
        rawId: 'chat-kite',
        storage: ChatStorageKind.directLocal,
      ).scopedId,
    ),
    ('made on the device', 'direct-local:kite'),
  ]) {
    test('a move of a chat with an id $label reaches no server chat', () async {
      await store('folder-sea');

      await expectLater(
        moveOpenWebUiConversation(container, onDevice, 'folder-sky'),
        throwsStateError,
      );

      expect(api.sent, isEmpty);
      expect(await stored(), 'folder-sea');
    });
  }

  // Only its server can say whether it may be changed.
  group("a chat of somebody else's", () {
    setUp(() => reader = _user('someone-else'));

    test('a refused move leaves the folder known', () async {
      await store('folder-sea');
      api.refused = StateError('refused');

      await expectLater(
        moveOpenWebUiConversation(container, id, 'folder-sky'),
        throwsA(same(api.refused)),
      );

      expect(await stored(), 'folder-sea');
    });

    for (final (label, change) in [
      ('move', () => moveOpenWebUiConversation(container, id, 'folder-sky')),
      ('pin', () => pinConversation(container, id, true)),
    ]) {
      test('a $label that waited for the chat goes through the client rebuilt '
          'meanwhile', () async {
        await store('folder-sea');
        final rebuilt = _FolderApi(server);
        addTearDown(rebuilt.dispose);
        final busy = Completer<void>();
        final save = container
            .read(chatLocksProvider)
            .runExclusive('chat-kite', () => busy.future);

        final changing = change();
        container.read(client.notifier).put(rebuilt);
        busy.complete();
        await save;
        await changing;

        expect(api.sent, isEmpty);
        expect(rebuilt.sent, [startsWith(label)]);
      });

      test('a $label whose turn comes while a route change reads the '
          'configuration goes through the client it brings', () async {
        await store('folder-sea');
        final rebuilt = _FolderApi(server);
        addTearDown(rebuilt.dispose);
        final busy = Completer<void>();
        final save = container
            .read(chatLocksProvider)
            .runExclusive('chat-kite', () => busy.future);

        final changing = change();
        configRead = Completer<ServerConfig?>();
        container.invalidate(activeServerProvider);
        container.read(client.notifier).put(null);
        busy.complete();
        await save;
        await pumpEventQueue();
        container.read(client.notifier).put(rebuilt);
        configRead.complete(null);
        await changing;

        expect(rebuilt.sent, [startsWith(label)]);
      });

      test('a $label started while a route change reads the configuration goes '
          'through the client it brings, and is stored', () async {
        await store('folder-sea');
        final rebuilt = _FolderApi(server);
        addTearDown(rebuilt.dispose);
        configRead = Completer<ServerConfig?>();
        container.invalidate(activeServerProvider);
        container.read(client.notifier).put(null);

        final changing = change();
        await pumpEventQueue();
        container.read(client.notifier).put(rebuilt);
        configRead.complete(null);
        await changing;

        expect(rebuilt.sent, [startsWith(label)]);
        final row = (await db.chatsDao.getChat('chat-kite'))!;
        expect(
          label == 'move' ? row.folderId == 'folder-sky' : row.pinned,
          isTrue,
        );
      });

      test('a $label that waited for the chat while the session changed is not '
          'sent', () async {
        await store('folder-sea');
        final busy = Completer<void>();
        final save = container
            .read(chatLocksProvider)
            .runExclusive('chat-kite', () => busy.future);

        final refused = expectLater(
          change(),
          throwsA(isA<OpenWebUiAccountChangedException>()),
        );
        container.read(session.notifier).put(Object());
        busy.complete();
        await save;
        await refused;

        expect(api.sent, isEmpty);
        expect(await stored(), 'folder-sea');
      });
    }
  });
}

final class _NoCompletions implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw StateError('no answer is asked for here');
}

final class _Held<T> extends Notifier<T> {
  _Held(this._first);

  final T _first;

  @override
  T build() => _first;

  void put(T value) => state = value;
}

final class _FolderApi extends ApiService {
  _FolderApi(this.server)
    : super(
        serverConfig: const ServerConfig(
          id: 'server-kite',
          name: 'Kite server',
          url: 'https://kite.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final FakeOpenWebUiServer server;
  final sent = <String>[];
  Object? refused;

  /// Runs as the server takes a move.
  void Function()? moved;

  @override
  Future<void> moveConversationToFolder(String id, String? folderId) async {
    sent.add('move to $folderId');
    if (refused case final error?) throw error;
    moved?.call();
  }

  @override
  Future<void> pinConversation(String id, bool pinned) async {
    sent.add('pin $pinned');
    moved?.call();
  }
}

final class _LateReadClient extends FakeSyncApiClient {
  _LateReadClient(super.server);

  final taken = Completer<void>();
  final released = Completer<void>();

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final chat = await super.getChatRaw(id);
    if (!taken.isCompleted) taken.complete();
    await released.future;
    return chat;
  }
}

/// Fetches a chat asked for by name, and nothing on its own.
final class _NamedPullsOnly extends SyncEngine {
  _NamedPullsOnly(this._pull);

  final Future<Object?> Function(String chatId) _pull;

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    await _pull(chatId);
    return null;
  }

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  /// The test sends what is queued.
  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}
