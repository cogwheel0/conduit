import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiNotConnectedException;
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show deliveredNotificationsPortProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_update_edits.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Garden server',
  url: 'https://garden.invalid',
);

/// Takes each change of the list, and notes it.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  final sent = <String>[];

  @override
  Future<void> archiveConversation(String id, bool archived) async =>
      sent.add('archive $id');

  @override
  Future<void> deleteConversation(String id) async {
    sent.add('delete $id');
    whileDeleting?.call();
  }

  void Function()? whileDeleting;

  @override
  Future<void> markAllConversationsRead() async {
    sent.add('mark all read');
    await markAllHeld?.future;
  }

  Completer<void>? markAllHeld;

  @override
  Future<void> markConversationUnread(String id) async {
    sent.add('unread $id');
    await unreadHeld?.future;
  }

  Completer<void>? unreadHeld;

  @override
  Future<void> pinConversation(String id, bool pinned) async =>
      sent.add('pin $id');

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async => sent.add('rename $id');

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    sent.add('new folder $name');
    return {'id': 'made', 'name': name, 'parent_id': parentId};
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    sent.add('rename folder $id');
    whileChangingFolder?.call();
    return null;
  }

  @override
  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => sent.add('move folder $id');

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    sent.add('delete folder $id');
    whileChangingFolder?.call();
    return true;
  }

  void Function()? whileChangingFolder;
}

final class _Sync implements PrimarySync {
  @override
  bool get canSync => true;

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}

  @override
  Future<void> reconcileNow() async {}

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

/// The notifications the system shows, by id.
final class _Notifications extends NoDeliveredNotifications {
  final shown = <String>{};

  @override
  Future<List<DeliveredNotification>> delivered() async => [
    for (final id in shown) (id: id, thread: 'owui:server-1|chat:chat'),
  ];

  @override
  Future<void> cancel(List<String> ids) async => shown.removeAll(ids);
}

/// The folders, whose reading a test can hold.
final class _HeldFolders extends Folders {
  static Completer<void>? held;

  @override
  Future<List<Folder>> build() async {
    final listed = super.build();
    await held?.future;
    return listed;
  }
}

/// Runs [next] as a chat is next looked for.
final class _ChatReads extends QueryInterceptor {
  void Function()? next;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('FROM "chats"')) {
      final now = next;
      next = null;
      now?.call();
    }
    return executor.runSelect(statement, args);
  }
}

void main() {
  late AppDatabase db;
  late _ChatReads reads;
  late _Api asked;
  late _Api rebuilt;
  late _Api? client;
  late Object session;
  late PrimaryAccountKind kind;
  late User? user;
  late AppDatabase onDevice;
  late Completer<ServerConfig?> configRead;
  late AppDatabase Function() openDatabase;
  late _Notifications notifications;
  late ProviderContainer container;

  setUp(() async {
    reads = _ChatReads();
    db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    addTearDown(db.close);
    asked = _Api();
    addTearDown(asked.dispose);
    rebuilt = _Api();
    addTearDown(rebuilt.dispose);
    client = asked;
    session = Object();
    kind = PrimaryAccountKind.openWebUi;
    user = null;
    onDevice = AppDatabase(NativeDatabase.memory());
    addTearDown(onDevice.close);
    configRead = Completer()..complete(_server);
    openDatabase = () => db;
    _HeldFolders.held = null;
    notifications = _Notifications();
    await db.foldersDao.replaceServerFolders([
      for (final (id, parent) in [('work', null), ('q3', 'work')])
        {
          'id': id,
          'name': id,
          'parent_id': parent,
          'created_at': 1,
          'updated_at': 1,
        },
    ]);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith(
          (ref) =>
              ref.watch(apiServiceProvider) == null ? null : openDatabase(),
        ),
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) => configRead.future),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        primaryAccountKindProvider.overrideWith((ref) => kind),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWith((ref) => user),
        directLocalDatabaseProvider.overrideWithValue(onDevice),
        deliveredNotificationsPortProvider.overrideWithValue(notifications),
        foldersAvailableProvider.overrideWith(
          (ref) => ref.watch(apiServiceProvider) != null,
        ),
        foldersProvider.overrideWith(_HeldFolders.new),
        primarySyncProvider.overrideWithValue(_Sync()),
        syncEngineProvider.overrideWith(_Engine.new),
      ],
    );
    addTearDown(container.dispose);
    // The list on screen, and the account's id, which the app holds.
    container
      ..listen(foldersProvider, (_, _) {})
      ..listen(settledActiveAccountIdProvider, (_, _) {});
    await container.read(activeServerProvider.future);
    await container.read(foldersProvider.future);
  });

  void setClient(_Api? next) {
    client = next;
    container.invalidate(apiServiceProvider);
  }

  void changeAccount() {
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
  }

  Folders folders() => container.read(foldersProvider.notifier);

  for (final (sent, change) in <(String, Future<Object?> Function())>[
    ('archive chat', () => archiveConversation(container, 'chat', true)),
    ('delete chat', () => deleteConversation(container, 'chat')),
    ('unread chat', () => markConversationUnread(container, 'chat')),
    ('new folder Seeds', () => folders().createFolder('Seeds')),
    ('rename folder work', () => folders().renameFolder('work', 'Beds')),
    ('move folder q3', () => folders().moveFolder('q3', null)),
    ('delete folder work', () => folders().deleteFolder('work')),
  ]) {
    for (final accountChanges in [false, true]) {
      test(
        '$sent, asked for while the connection is made again, '
        '${accountChanges ? 'is not sent as another account' : 'waits for it'}',
        () async {
          setClient(null);
          configRead = Completer();
          container.invalidate(activeServerProvider);

          Object? refused;
          final changing = change().then<void>(
            (_) {},
            onError: (Object error) => refused = error,
          );
          await pumpEventQueue();
          if (accountChanges) {
            changeAccount();
          }
          setClient(rebuilt);
          configRead.complete(_server);
          await changing;

          check(asked.sent).isEmpty();
          check(rebuilt.sent).deepEquals([if (!accountChanges) sent]);
          if (accountChanges) {
            check(refused).isA<OpenWebUiAccountChangedException>();
          } else {
            check(refused).isNull();
          }
        },
      );
    }
  }

  test('a folder made while the connection is made again is listed', () async {
    setClient(null);
    configRead = Completer();
    container.invalidate(activeServerProvider);

    final making = folders().createFolder('Seeds', parentId: 'work');
    await pumpEventQueue();
    setClient(rebuilt);
    configRead.complete(_server);
    await making;

    final listed = await container.read(foldersProvider.future);
    check([for (final folder in listed) folder.name]).contains('Seeds');
  });

  for (final (sent, change) in <(String, Future<void> Function())>[
    ('delete', () => deleteConversation(container, 'local:new')),
  ]) {
    test('a chat created on the server while its $sent waits for it is known '
        'there by its new id, and has that one\'s lock', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'local:new',
        title: 'New',
        createdAt: 1,
        updatedAt: 1,
      );
      final locks = container.read(chatLocksProvider);
      final created = Completer<void>();
      final pulled = Completer<void>();
      final creating = locks.runExclusive('local:new', () => created.future);
      final pulling = locks.runExclusive('srv-new', () => pulled.future);

      final changing = change();
      await pumpEventQueue();
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      await remapper.remapChat(
        localId: 'local:new',
        serverId: 'srv-new',
        serverCreatedAt: 1,
        serverUpdatedAt: 1,
      );
      created.complete();
      await creating;
      await pumpEventQueue();
      // A pull still writes the chat under its new id.
      check(asked.sent).isEmpty();
      pulled.complete();
      await pulling;
      await changing;

      check(asked.sent).deepEquals(['$sent srv-new']);
    });
  }

  test('a pin of a chat not on this device is not sent as an account that '
      'took over while it was looked for', () async {
    reads.next = changeAccount;
    await check(
      pinConversation(container, 'elsewhere', true),
    ).throws<OpenWebUiAccountChangedException>();

    check(reads.next).isNull();
    check(asked.sent).isEmpty();
  });

  for (final (what, change, made)
      in <
        (
          String,
          Future<void> Function(),
          bool Function(ChatRow chat, ChatUpdateEdits edits),
        )
      >[
        (
          'pin',
          () => pinConversation(container, 'local:new', true),
          (chat, edits) => chat.pinned && edits.pin,
        ),
        (
          'archive',
          () => archiveConversation(container, 'local:new', true),
          (chat, edits) => chat.archived && edits.archive,
        ),
        (
          'rename',
          () => renameOpenWebUiConversation(container, 'local:new', 'Seeds'),
          (chat, edits) => chat.title == 'Seeds' && edits.title,
        ),
      ]) {
    test('a chat created on the server while its $what waits for it is changed '
        'and queued under its new id', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'local:new',
        title: 'New',
        createdAt: 1,
        updatedAt: 1,
      );
      final created = Completer<void>();
      final creating = container
          .read(chatLocksProvider)
          .runExclusive('local:new', () => created.future);

      final changing = change();
      await pumpEventQueue();
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      await remapper.remapChat(
        localId: 'local:new',
        serverId: 'srv-new',
        serverCreatedAt: 1,
        serverUpdatedAt: 1,
      );
      created.complete();
      await creating;
      await changing;

      final chat = (await db.chatsDao.getChat('srv-new'))!;
      final edits = await db.outboxDao.pendingChatEdits('srv-new');
      check(made(chat, edits)).isTrue();
      check(asked.sent).isEmpty();
    });
  }

  for (final (sent, change) in <(String, Future<Object?> Function())>[
    ('rename folder work', () => folders().renameFolder('work', 'Beds')),
    ('move folder q3', () => folders().moveFolder('q3', null)),
    ('delete folder work', () => folders().deleteFolder('work')),
  ]) {
    test('$sent is not sent as an account that took over while the folders '
        'were read', () async {
      final held = _HeldFolders.held = Completer<void>();
      container.invalidate(foldersProvider);
      final changing = check(change())
          .throws<OpenWebUiAccountChangedException>();
      await pumpEventQueue();
      changeAccount();
      held.complete();
      await changing;

      check(asked.sent).isEmpty();
    });

    test(
      '$sent waits when the connection goes while the folders are read',
      () async {
        final held = _HeldFolders.held = Completer<void>();
        container.invalidate(foldersProvider);
        final changing = change();
        await pumpEventQueue();
        setClient(null);
        configRead = Completer();
        container.invalidate(activeServerProvider);
        held.complete();
        await pumpEventQueue();
        setClient(rebuilt);
        configRead.complete(_server);
        await changing;

        check(asked.sent).isEmpty();
        check(rebuilt.sent).deepEquals([sent]);
      },
    );
  }

  test('a new folder is not listed by an account that took over while the '
      'folders were read', () async {
    final held = _HeldFolders.held = Completer<void>();
    container.invalidate(foldersProvider);
    final making = check(folders().createFolder('Seeds'))
        .throws<OpenWebUiAccountChangedException>();
    await pumpEventQueue();
    check(asked.sent).deepEquals(['new folder Seeds']);
    changeAccount();
    held.complete();
    await making;
    await pumpEventQueue();

    check(await db.foldersDao.getFolder('made')).isNull();
    final listed = await container.read(foldersProvider.future);
    check([for (final folder in listed) folder.id])
        .not((it) => it.contains('made'));
  });

  test('a delete whose connection goes while it waits for the chat is sent on '
      'the one that follows', () async {
    final busy = Completer<void>();
    final other = container
        .read(chatLocksProvider)
        .runExclusive('chat', () => busy.future);
    final deleting = deleteConversation(container, 'chat');
    await pumpEventQueue();
    setClient(null);
    configRead = Completer();
    container.invalidate(activeServerProvider);
    busy.complete();
    await other;
    await pumpEventQueue();
    setClient(rebuilt);
    configRead.complete(_server);
    await deleting;

    check(asked.sent).isEmpty();
    check(rebuilt.sent).deepEquals(['delete chat']);
  });

  test('nothing is done before a chat change for an account that took over '
      'while it waited for the chat', () async {
    final busy = Completer<void>();
    final other = container
        .read(chatLocksProvider)
        .runExclusive('chat', () => busy.future);
    var prepared = false;
    final changing = check(
      changeOpenWebUiChatOnServer(
        container,
        'chat',
        (api, id) => api.deleteConversation(id),
        before: (_) async => prepared = true,
      ),
    ).throws<OpenWebUiAccountChangedException>();
    await pumpEventQueue();
    changeAccount();
    busy.complete();
    await other;
    await changing;

    check(prepared).isFalse();
    check(asked.sent).isEmpty();
  });

  for (final sameDatabase in [true, false]) {
    test(
      'an answer that comes after the account changed is '
      '${sameDatabase ? 'not stored in a database the next one uses' : 'stored with its own chats'}',
      () async {
        final other = AppDatabase(NativeDatabase.memory());
        addTearDown(other.close);
        AppDatabase? storedIn;
        var shown = false;
        await changeOpenWebUiChatOnServer(
          container,
          'chat',
          (api, id) async {
            if (!sameDatabase) openDatabase = () => other;
            container.invalidate(appDatabaseProvider);
            changeAccount();
          },
          store: (database, _, _) async => storedIn = database,
          show: (_, _) => shown = true,
        );

        check(storedIn).identicalTo(sameDatabase ? null : db);
        check(shown).isFalse();
      },
    );
  }

  for (final (sent, change, locksOf, locked)
      in <
        (
          String,
          Future<Object?> Function(),
          ChatLocks Function(AppDatabase),
          String,
        )
      >[
        (
          'rename folder work',
          () => folders().renameFolder('work', 'Beds'),
          folderLocksOf,
          'work',
        ),
        (
          'delete folder work',
          () => folders().deleteFolder('work'),
          chatLocksOf,
          'chat',
        ),
      ]) {
    test('$sent, answered after the account changed, is stored under the locks '
        'of its own account', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'chat',
        title: 'Chat',
        createdAt: 1,
        updatedAt: 1,
        folderId: const Value('work'),
      );
      final other = AppDatabase(NativeDatabase.memory());
      addTearDown(other.close);
      asked.whileChangingFolder = () {
        openDatabase = () => other;
        container.invalidate(appDatabaseProvider);
        changeAccount();
      };
      Future<(String?, String?)> stored() async => (
        (await db.foldersDao.getFolder('work'))?.name,
        (await db.chatsDao.getChat('chat'))?.folderId,
      );
      final busy = Completer<void>();
      final writing = locksOf(db).runExclusive(locked, () => busy.future);

      final changing = change();
      await pumpEventQueue();
      check(asked.sent).deepEquals([sent]);
      final (nameWhileBusy, folderWhileBusy) = await stored();
      check(folderWhileBusy).equals('work');
      if (locked == 'work') check(nameWhileBusy).equals('work');

      busy.complete();
      await writing;
      await changing;
      check(await stored()).equals(
        locked == 'work' ? ('Beds', 'work') : (null, null),
      );
    });
  }

  test(
    'a change the server took stands when it cannot be stored here',
    () async {
      var shown = false;
      final done = await changeOpenWebUiChatOnServer(
        container,
        'chat',
        (api, id) async => 'taken',
        store: (_, _, _) => throw StateError('the disk is full'),
        show: (_, _) => shown = true,
      );

      check(done.answer).equals('taken');
      check(shown).isTrue();
    },
  );

  test('a chat is archived though the database here cannot open', () async {
    openDatabase = () => throw StateError('cannot open');
    container.invalidate(appDatabaseProvider);

    await changeOpenWebUiChatOnServer(
      container,
      'chat',
      (api, id) => api.archiveConversation(id, true),
      store: (_, _, _) async => throw StateError('nowhere to store'),
    );

    check(asked.sent).deepEquals(['archive chat']);
  });

  for (final id in [
    'direct-local:chat',
    for (final storage in [
      ChatStorageKind.directLocal,
      ChatStorageKind.libreChat,
    ])
      ChatStorageIdentity(rawId: 'chat', storage: storage).scopedId,
  ]) {
    test('$id is never changed on the Open WebUI server', () async {
      await check(
        changeOpenWebUiChatOnServer(
          container,
          id,
          (api, id) => api.deleteConversation(id),
        ),
      ).throws<StateError>();

      check(asked.sent).isEmpty();
    });
  }

  group('with the chat stored here', () {
    Future<void> store() => db.chatsDao.upsertEnvelopeStub(
      id: 'chat',
      title: 'Chat',
      createdAt: 1,
      updatedAt: 1,
    );

    setUp(store);

    test('an archive is stored though the chat is not listed', () async {
      await archiveConversation(container, 'chat', true);

      check((await db.chatsDao.getChat('chat'))!.archived).isTrue();
    });

    test('a delete of somebody else\'s leaves a chat of its id made since '
        'alone', () async {
      await db
          .update(db.chats)
          .write(const ChatsCompanion(userId: Value('mara')));
      // Next in the chat's lock, right behind the delete.
      late final Future<void> madeAgain;
      asked.whileDeleting = () => madeAgain = container
          .read(chatLocksProvider)
          .runExclusive('chat', () async {
            check(await db.chatsDao.getChat('chat')).isNull();
            await store();
          });
      await deleteConversation(container, 'chat');
      await madeAgain;
      await pumpEventQueue();

      check(await db.chatsDao.getChat('chat')).isNotNull();
    });
  });

  group('Mark All as Read', () {
    setUp(() async {
      user = const User(
        id: 'me',
        username: 'me',
        email: 'me@example.test',
        role: 'user',
      );
      container.invalidate(currentUserProvider2);
      for (final store in [db, onDevice]) {
        await store.chatsDao.upsertEnvelopeStub(
          id: 'chat',
          title: 'Chat',
          createdAt: 1,
          updatedAt: 50,
        );
      }
    });

    Future<bool> read(AppDatabase store) async =>
        (await store.chatsDao.getChat('chat'))!.lastReadAt == 50;

    void loseClient() {
      configRead = Completer();
      container.invalidate(activeServerProvider);
      setClient(null);
    }

    test("waits for the connection made again, and reads the account's chats "
        'through it, while a reply that arrives meanwhile keeps its '
        'notification', () async {
      notifications.shown.add('seen');
      container.read(settledActiveAccountIdProvider);
      loseClient();

      final marking = markAllConversationsRead(container);
      await pumpEventQueue();
      check(await read(onDevice)).isFalse();
      notifications.shown.add('late');
      setClient(rebuilt);
      configRead.complete(_server);
      await marking;

      check(rebuilt.sent).deepEquals(['mark all read']);
      check((await read(db), await read(onDevice))).equals((true, false));
      await pumpEventQueue();
      check(notifications.shown).deepEquals({'late'});
    });

    for (final (state, then, refused) in [
      (
        'whose connection does not come back',
        () {},
        (Subject<Future<void>> it) =>
            it.throws<OpenWebUiNotConnectedException>(),
      ),
      (
        'another took over from meanwhile',
        () {
          changeAccount();
          setClient(rebuilt);
        },
        (Subject<Future<void>> it) =>
            it.throws<OpenWebUiAccountChangedException>(),
      ),
    ]) {
      test('fails for an account $state, with nothing marked', () async {
        loseClient();

        final marking = refused(check(markAllConversationsRead(container)));
        await pumpEventQueue();
        then();
        configRead.complete(_server);
        await marking;

        check([...asked.sent, ...rebuilt.sent]).isEmpty();
        check((await read(db), await read(onDevice))).equals((false, false));
      });
    }

    for (final known in [true, false]) {
      test('with no account, ${known ? '' : 'though that is still being read, '}'
          'reads the chats on this device', () async {
        configRead = Completer()..complete(null);
        container.invalidate(activeServerProvider);
        setClient(null);
        await container.read(activeServerProvider.future);
        if (!known) loseClient();

        final marking = markAllConversationsRead(container);
        await pumpEventQueue();
        if (!known) configRead.complete(null);
        await marking;

        check((await read(db), await read(onDevice))).equals((false, true));
      });
    }

    for (final (state, then) in [
      // A switch puts Open WebUI's account away first, and only then says
      // that LibreChat is in charge.
      (
        'is being put away for LibreChat',
        () => PreferencesStore.put(PreferenceKeys.openWebUiParked, true),
      ),
      (
        'made way for LibreChat',
        () async {
          kind = PrimaryAccountKind.libreChat;
          container.invalidate(primaryAccountKindProvider);
        },
      ),
      ('was signed out of', () async => changeAccount()),
    ]) {
      test('pressed before its account is known, which then $state, marks '
          'nothing', () async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        addTearDown(PreferencesStore.debugReset);
        configRead = Completer()..complete(null);
        container.invalidate(activeServerProvider);
        await container.read(activeServerProvider.future);
        loseClient();
        check(container.read(settledActiveAccountIdProvider)).isNull();

        final marking = check(markAllConversationsRead(container))
            .throws<OpenWebUiAccountChangedException>();
        await pumpEventQueue();
        await then();
        configRead.complete(null);
        await marking;

        check([...asked.sent, ...rebuilt.sent]).isEmpty();
        check((await read(db), await read(onDevice))).equals((false, false));
      });
    }

    test('keeps its place before a Mark as Unread pressed on the connection '
        'made again', () async {
      loseClient();

      final marking = markAllConversationsRead(container);
      await pumpEventQueue();
      setClient(rebuilt);
      final unread = markConversationUnread(container, 'chat');
      await pumpEventQueue();
      check(rebuilt.sent).isEmpty();
      configRead.complete(_server);
      await marking;
      await unread;

      check(rebuilt.sent).deepEquals(['mark all read', 'unread chat']);
      check((await db.chatsDao.getChat('chat'))!.lastReadAt).equals(0);
    });

    test('pressed without a connection keeps its place before a Mark as Unread '
        'pressed once the account signed in anew', () async {
      loseClient();
      final marking = markAllConversationsRead(container);
      await pumpEventQueue();
      final held = rebuilt.markAllHeld = Completer<void>();
      setClient(rebuilt);
      configRead.complete(_server);
      await pumpEventQueue();
      check(rebuilt.sent).deepEquals(['mark all read']);

      changeAccount();
      final unread = markConversationUnread(container, 'chat');
      await pumpEventQueue();
      check(rebuilt.sent).deepEquals(['mark all read']);
      held.complete();
      await marking;
      await unread;

      check(rebuilt.sent).deepEquals(['mark all read', 'unread chat']);
      check((await db.chatsDao.getChat('chat'))!.lastReadAt).equals(0);
    });

    test('still out while the account signs in anew keeps its place before a '
        'Mark as Unread pressed without a connection', () async {
      final held = asked.markAllHeld = Completer<void>();
      final marking = markAllConversationsRead(container);
      await pumpEventQueue();
      check(asked.sent).deepEquals(['mark all read']);

      loseClient();
      changeAccount();
      final unread = markConversationUnread(container, 'chat');
      setClient(rebuilt);
      configRead.complete(_server);
      await pumpEventQueue();
      check(rebuilt.sent).isEmpty();
      held.complete();
      await marking;
      await unread;

      check(rebuilt.sent).deepEquals(['unread chat']);
      check((await db.chatsDao.getChat('chat'))!.lastReadAt).equals(0);
    });

    test('a Mark as Unread behind it is not sent once the account signed in '
        'anew, and the dot goes', () async {
      final held = asked.markAllHeld = Completer<void>();
      final marking = markAllConversationsRead(container);
      final unread = check(markConversationUnread(container, 'chat'))
          .throws<OpenWebUiAccountChangedException>();
      await pumpEventQueue();
      check((await db.chatsDao.getChat('chat'))!.lastReadAt).equals(0);

      changeAccount();
      held.complete();
      await marking;
      await unread;

      check(asked.sent).deepEquals(['mark all read']);
      check((await db.chatsDao.getChat('chat'))!.lastReadAt).isNull();
    });

    for (final (outcomes, readTaken, lastReadAt) in [
      (['refused'], true, 50),
      (['refused'], false, null),
      (['refused', 'refused'], true, 50),
      (['taken', 'refused'], true, 0),
    ]) {
      test('${readTaken ? 'taken' : 'refused'} by the server, with Mark as '
          'Unread ${outcomes.join(' and ')} after it, leaves the chat as the '
          'server has it', () async {
        final reading = asked.markAllHeld = Completer<void>();
        final marking = markAllConversationsRead(container);
        final sent = [
          for (final _ in outcomes) markConversationUnread(container, 'chat'),
        ];
        await pumpEventQueue();
        check((await db.chatsDao.getChat('chat'))!.lastReadAt).equals(0);

        final refusal = StateError('refused');
        var unread = asked.unreadHeld = Completer<void>();
        final read = check(marking);
        readTaken ? reading.complete() : reading.completeError(refusal);
        await (readTaken ? read.completes() : read.throws<StateError>());
        for (final (n, outcome) in outcomes.indexed) {
          await pumpEventQueue();
          final now = unread;
          unread = asked.unreadHeld = Completer<void>();
          final mark = check(sent[n]);
          outcome == 'taken' ? now.complete() : now.completeError(refusal);
          await (outcome == 'taken'
              ? mark.completes()
              : mark.throws<StateError>());
        }

        check((await db.chatsDao.getChat('chat'))!.lastReadAt)
            .equals(lastReadAt);
      });
    }

    test('that fails before its turn does not let a later Mark as Unread past '
        'an earlier one', () async {
      final held = asked.unreadHeld = Completer<void>();
      final earlier = markConversationUnread(container, 'chat');
      await pumpEventQueue();
      user = null;
      container.invalidate(currentUserProvider2);
      await check(markAllConversationsRead(container)).throws<StateError>();

      final later = markConversationUnread(container, 'chat');
      await pumpEventQueue();
      check(asked.sent).deepEquals(['unread chat']);
      held.complete();
      await earlier;
      await later;
      check(asked.sent).deepEquals(['unread chat', 'unread chat']);
    });
  });
}
