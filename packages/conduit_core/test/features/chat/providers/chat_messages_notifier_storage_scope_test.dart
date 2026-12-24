import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _CountingApi extends ApiService {
  _CountingApi({String account = 'server', String host = 'example.test'})
    : super(
        serverConfig: ServerConfig(
          id: account,
          name: 'Server',
          url: 'https://$host',
        ),
        workerManager: WorkerManager(),
      );

  int taskLookups = 0;
  int broadStops = 0;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    taskLookups++;
    return const [];
  }

  @override
  Future<void> stopTasksByChat(String chatId) async {
    broadStops++;
  }
}

final class _CountingSocket extends SocketService {
  _CountingSocket()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.test',
        ),
      );

  int handlers = 0;

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    handlers++;
    return SocketEventSubscription(() => handlers--);
  }
}

typedef _ContextValue = ({ApiService? api, User user});

User _user(String id) =>
    User(id: id, username: id, email: '$id@example.test', role: 'user');

final class _Context extends Notifier<_ContextValue> {
  @override
  _ContextValue build() => (api: _CountingApi(), user: _user('user'));

  void use(ApiService? api, User user) => state = (api: api, user: user);
}

Conversation _conversation(
  String id,
  ChatStorageKind storage,
  String content, {
  bool streaming = false,
}) {
  final now = DateTime.utc(2026, 7, 11);
  return withChatStorageProvenance(
    Conversation(
      id: id,
      title: storage.name,
      createdAt: now,
      updatedAt: now,
      messages: [
        ChatMessage(
          id: '${storage.name}-assistant',
          role: 'assistant',
          content: content,
          timestamp: now,
          isStreaming: streaming,
          metadata: streaming
              ? const {'transport': kDirectTransport}
              : const {},
        ),
      ],
    ),
    storage,
  );
}

ChatRows _rows(String id, String messageId, String content, int updatedAt) {
  return ChatBlobMapper.blobToRows(
    chatId: id,
    blob: {
      'title': id,
      'history': {
        'currentId': messageId,
        'messages': {
          messageId: {
            'id': messageId,
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': content,
            'timestamp': updatedAt,
          },
        },
      },
    },
    title: id,
    createdAt: updatedAt,
    updatedAt: updatedAt,
  );
}

Future<void> _settle() async {
  await Future<void>.delayed(const Duration(milliseconds: 30));
}

void main() {
  late AppDatabase serverDb;
  late AppDatabase directDb;
  late bool previousDontWarnAboutMultipleDatabases;

  setUpAll(() {
    previousDontWarnAboutMultipleDatabases =
        driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases =
        previousDontWarnAboutMultipleDatabases;
  });

  setUp(() {
    serverDb = AppDatabase(NativeDatabase.memory());
    directDb = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await serverDb.close();
    await directDb.close();
  });

  ProviderContainer containerFor(_CountingApi api, _CountingSocket socket) {
    final container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        ...openWebUiStorageOpenOverrides(database: serverDb),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(socket),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  for (final storage in [
    ChatStorageKind.openWebUi,
    ChatStorageKind.directLocal,
  ]) {
    for (final direct in [
      true,
      if (storage == ChatStorageKind.openWebUi) false,
    ]) {
      for (final timing in [
        'during',
        'before',
        if (storage == ChatStorageKind.openWebUi) 'after',
      ]) {
        test(
          'completion keeps envelope for $storage direct=$direct sync=$timing',
          () async {
            const id = 'sky-map';
            final local = storage == ChatStorageKind.directLocal;
            final db = local ? directDb : serverDb;
            final active = _conversation(id, storage, 'Stars', streaming: true);
            final rows = _rows(id, active.messages.single.id, 'Stars', 1);
            if (local) {
              await db.chatsDao.upsertLocalOnlyChat(rows: rows);
            } else {
              await db.chatsDao.upsertServerChat(rows: rows);
            }
            final container = containerFor(_CountingApi(), _CountingSocket());
            final locks = container.read(chatLocksProvider);
            final pinned = timing != 'before';
            final server = FakeOpenWebUiServer(nowEpochSeconds: () => 10);
            final client = FakeSyncApiClient(server);
            final remapper = IdRemapper(db);
            addTearDown(remapper.dispose);
            final pull = PullSync(
              client: client,
              db: db,
              locks: locks,
              remapper: remapper,
            );
            final adapter = ChatAdapter(
              pull: pull,
              push: PushSync(
                client: client,
                db: db,
                chatLocks: locks,
                folderLocks: FolderLocks(),
                clock: const SystemSyncClock(),
                remapper: remapper,
              ),
            );
            server.seedChat(
              id: id,
              blob: {...ChatBlobMapper.rowsToBlob(rows), 'title': 'Orbits'},
              createdAt: 1,
              updatedAt: 5,
              pinned: pinned,
              archived: true,
              folderId: 'atlas',
            );
            Future<void> change() async {
              if (local) {
                await locks.runExclusive(
                  id,
                  () => db.chatsDao.updateLocalOnlyEnvelope(
                    id,
                    title: const Value('Orbits'),
                    folderId: const Value('atlas'),
                    pinned: Value(pinned),
                    archived: const Value(true),
                  ),
                );
              } else {
                await adapter.mergeServer(server.getChatById(id)!);
              }
            }

            if (timing == 'before') await change();
            await container.read(conversationsProvider.future);
            container.read(activeConversationProvider.notifier).set(active);
            final notifier = container.read(chatMessagesProvider.notifier);
            notifier.setMessages(active.messages);
            Future<void>? syncing;
            await locks.runExclusive(id, () async {
              if (timing == 'during') syncing = change();
              if (direct) {
                notifier.completeDirectStreamingMessage(
                  active.messages.single,
                  ownerConversationId: directRunOwnerScopeForTest(
                    container,
                    active,
                  ),
                );
              } else {
                notifier.completeStreamingUi();
              }
              expect(
                container.read(chatMessagesProvider).single.isStreaming,
                isFalse,
              );
            });
            await syncing;
            if (!local) {
              await locks.runExclusive(
                id,
                () => db.chatsDao.appendMessagesWithUpdateOp(
                  chatId: id,
                  messages: rows.messages,
                  enqueueCompletion: false,
                ),
              );
              final op = (await db.outboxDao.pendingForChat(id)).single;
              await adapter.pushOp(op);
              await db.outboxDao.markDone(op.seq);
              final remote = server.getChatById(id)!;
              expect(
                [
                  remote['pinned'],
                  remote['archived'],
                  remote['folder_id'],
                  remote['title'],
                ],
                [pinned, true, 'atlas', 'Orbits'],
              );
              if (timing == 'after') await pull.pullChat(id);
            }
            final row = (await locks.runExclusive(
              id,
              () => db.chatsDao.getChat(id),
            ))!;
            expect(
              [row.pinned, row.archived, row.folderId, row.title],
              [pinned, true, 'atlas', 'Orbits'],
            );
            if (timing == 'before') {
              expect(
                container
                    .read(conversationsProvider)
                    .value!
                    .where((c) => c.id == id),
                isEmpty,
              );
            }
          },
        );
      }
    }
  }

  test(
    'finishStreaming dates the chat and keeps its confirmed folder',
    () async {
      const id = 'kelp';
      await serverDb.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: id,
          title: id,
          folderId: 'confirmed',
          createdAt: 1,
          updatedAt: 1,
          blob: {
            'title': id,
            'history': {'messages': {}},
          },
        ),
      );
      final container = containerFor(_CountingApi(), _CountingSocket());
      final summary = (await container.read(conversationsProvider.future))
          .singleWhere((c) => c.id == id);
      expect(summary.folderId, 'confirmed');
      final active = _conversation(
        id,
        ChatStorageKind.openWebUi,
        'Fronds',
        streaming: true,
      ).copyWith(folderId: 'unconfirmed');
      container.read(activeConversationProvider.notifier).set(active);
      final notifier = container.read(chatMessagesProvider.notifier);
      notifier.setMessages(active.messages);

      final reloaded = Completer<void>();
      ChatRow? persisted;
      bool matchesPersisted(AsyncValue<List<Conversation>> value) {
        final target = persisted;
        if (target == null) return false;
        final item = value.asData?.value.where((c) => c.id == id).firstOrNull;
        return item != null &&
            item.updatedAt.millisecondsSinceEpoch == target.updatedAt * 1000 &&
            item.folderId == target.folderId;
      }

      final sub = container.listen(conversationsProvider, (_, next) {
        if (matchesPersisted(next) && !reloaded.isCompleted) {
          reloaded.complete();
        }
      });
      addTearDown(sub.close);

      notifier.finishStreaming();
      await container.read(chatLocksProvider).runExclusive(id, () async {});
      final row = (await serverDb.chatsDao.getChat(id))!;
      persisted = row;
      if (!matchesPersisted(container.read(conversationsProvider))) {
        await reloaded.future;
      }

      // The list reloads from the row, which keeps whole seconds.
      final dated =
          container
              .read(activeConversationProvider)!
              .updatedAt
              .millisecondsSinceEpoch ~/
          1000;
      final listed = container
          .read(conversationsProvider)
          .requireValue
          .singleWhere((c) => c.id == id);
      expect(listed.updatedAt.millisecondsSinceEpoch ~/ 1000, dated);
      expect(listed.folderId, 'confirmed');
      expect(listed.messages, isEmpty);
      expect(row.updatedAt, dated);
      expect(row.folderId, 'confirmed');
    },
  );

  // As a sign-in proxy signed in to again brings a new client.
  for (final (what, id, user, account, stays) in [
    ('a chat the server has', 'sky-map', 'user', 'server', true),
    ('a chat not at the server yet', 'local:sky-map', 'user', 'server', true),
    ('a chat of somebody else', 'local:sky-map', 'other', 'server', false),
    // As on a server restored from the other's backup.
    ('a chat of an account with the same user id', 'local:sky-map', 'user',
        'restored', false),
  ]) {
    test('$what ${stays ? 'stays on the page' : 'leaves it'} as the client is '
        'replaced', () async {
      final active = _conversation(id, ChatStorageKind.openWebUi, 'Stars');
      if (id == 'sky-map') {
        await serverDb.chatsDao.upsertServerChat(
          rows: _rows(id, active.messages.single.id, 'Stars', 1),
        );
      }
      final context = NotifierProvider<_Context, _ContextValue>(_Context.new);
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(_ActiveConversation.new),
          ...openWebUiStorageOpenOverrides(database: serverDb),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          directLocalDatabaseProvider.overrideWithValue(directDb),
          apiServiceProvider.overrideWith((ref) => ref.watch(context).api),
          currentUserProvider2.overrideWith((ref) => ref.watch(context).user),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      // The chat was opened before anything was written in it.
      container
          .read(activeConversationProvider.notifier)
          .set(active.copyWith(messages: const []));
      container.listen(chatMessagesProvider, (_, _) {});
      container.read(chatMessagesProvider.notifier).setMessages([
        active.messages.single.copyWith(isStreaming: id != 'sky-map'),
      ]);

      // None while the account's server is read again.
      container.read(context.notifier).use(null, _user('user'));
      await _settle();
      container
          .read(activeConversationProvider.notifier)
          .set(
            container
                .read(activeConversationProvider)!
                .copyWith(title: 'Changed meanwhile'),
          );
      await _settle();
      container
          .read(context.notifier)
          .use(
            _CountingApi(account: account, host: 'moved.example.test'),
            _user(user),
          );
      await _settle();

      final shown = container.read(chatMessagesProvider);
      expect(shown.map((m) => m.content), stays ? ['Stars'] : isEmpty);

      // As its settings changed: the open chat still carries what it was
      // opened with.
      final open = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(open.copyWith(title: 'Changed'));
      await _settle();
      expect(
        container.read(chatMessagesProvider).map((m) => m.content),
        stays ? ['Stars'] : isEmpty,
      );
      expect(shown.where((m) => m.isStreaming), isEmpty);
    });
  }

  test('a queued list stub never undoes committed on-device edits', () async {
    const id = 'globe';
    final stale = _conversation(id, ChatStorageKind.directLocal, 'Maps');
    final selection = conversationScopedId(stale);
    await directDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows(id, 'map', 'Maps', 1),
    );
    final container = containerFor(_CountingApi(), _CountingSocket());
    await container.read(conversationsProvider.future);
    final locks = container.read(chatLocksProvider);
    late Future<List<void>> mutations;
    late Future<ChatRow?> observed;
    await locks.runExclusive(id, () async {
      mutations = Future.wait([
        renameDirectLocalConversation(container, selection, 'Islands'),
        pinConversation(container, selection, true),
        archiveConversation(container, selection, true),
      ]);
      container.read(conversationsProvider.notifier).upsertConversation(stale);
      // Already queued before any follow-up list write can hide a revert.
      observed = locks.runExclusive(id, () => directDb.chatsDao.getChat(id));
    });
    await mutations;
    final row = (await observed)!;
    expect([row.title, row.pinned, row.archived], ['Islands', true, true]);
  });

  test(
    'same raw id switches state and DB watch by storage provenance',
    () async {
      const id = 'collision';
      await serverDb.chatsDao.upsertServerChat(
        rows: _rows(id, 'server-db', 'server database', 1),
      );
      await directDb.chatsDao.upsertLocalOnlyChat(
        rows: _rows(id, 'direct-db', 'direct database', 2),
      );
      final api = _CountingApi();
      final socket = _CountingSocket();
      final container = containerFor(api, socket);

      container
          .read(activeConversationProvider.notifier)
          .set(_conversation(id, ChatStorageKind.openWebUi, 'server snapshot'));
      expect(
        container.read(chatMessagesProvider).single.content,
        'server snapshot',
      );

      final direct = _conversation(
        id,
        ChatStorageKind.directLocal,
        'direct snapshot',
      );
      container.read(activeConversationProvider.notifier).set(direct);
      expect(
        container.read(chatMessagesProvider).single.content,
        'direct snapshot',
      );
      expect(socket.handlers, 0);

      await directDb.chatsDao.upsertLocalOnlyChat(
        rows: _rows(id, 'direct-new', 'direct refreshed', 3),
      );
      await _settle();
      expect(
        container.read(chatMessagesProvider).single.content,
        'direct refreshed',
      );

      await serverDb.chatsDao.upsertServerChat(
        rows: _rows(id, 'server-new', 'wrong store', 4),
      );
      await _settle();
      expect(
        container.read(chatMessagesProvider).single.content,
        'direct refreshed',
      );
      expect(api.taskLookups, 0);
    },
  );

  test('stopping reserved direct preflight clears UI without server stop', () {
    final api = _CountingApi();
    final socket = _CountingSocket();
    final container = containerFor(api, socket);
    final conversation = _conversation(
      'direct-local:pending',
      ChatStorageKind.directLocal,
      'partial',
      streaming: true,
    );
    container.read(activeConversationProvider.notifier).set(conversation);
    final notifier = container.read(chatMessagesProvider.notifier);
    notifier.setMessages(conversation.messages);
    final assistantId = conversation.messages.single.id;
    final registry = container.read(directRunRegistryProvider);
    final reservation = registry.reserve((
      ownerConversationId: directRunOwnerScopeForTest(container, conversation),
      assistantMessageId: assistantId,
    ), 'profile');

    container.read(stopGenerationProvider)();

    expect(container.read(chatMessagesProvider).single.isStreaming, isFalse);
    expect(registry.isCancelled(reservation), isTrue);
    expect(api.broadStops, 0);
  });

  test('scoped completion cannot finalize a colliding store', () {
    final container = containerFor(_CountingApi(), _CountingSocket());
    const id = 'same-id';
    final direct = _conversation(
      id,
      ChatStorageKind.directLocal,
      'direct stream',
      streaming: true,
    );
    container.read(activeConversationProvider.notifier).set(direct);
    final notifier = container.read(chatMessagesProvider.notifier);
    notifier.setMessages(direct.messages);
    final serverBase = _conversation(
      id,
      ChatStorageKind.openWebUi,
      'server stream',
      streaming: true,
    );
    // This test isolates storage ownership, so represent the colliding server
    // turn as OpenWebUI-owned. An orphaned Direct checkpoint is now correctly
    // settled as soon as it is opened, before the scoped callback is exercised.
    final server = serverBase.copyWith(
      messages: [
        serverBase.messages.single.copyWith(
          metadata: const <String, dynamic>{},
        ),
      ],
    );
    container.read(activeConversationProvider.notifier).set(server);

    notifier.finishStreamingMessage(
      server.messages.single.id,
      ownerConversationId: ChatStorageIdentity(
        rawId: id,
        storage: ChatStorageKind.directLocal,
      ).scopedId,
      requireConversationOwner: true,
    );

    expect(
      container.read(chatMessagesProvider).single.content,
      'server stream',
    );
    expect(container.read(chatMessagesProvider).single.isStreaming, isTrue);
    notifier.finishStreaming();
  });
}
