import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Pinning, archiving or sharing a chat changes nothing in it to read:
/// Open WebUI leaves `updated_at` alone for each (`toggle_chat_pinned_by_id`,
/// `toggle_chat_archive_by_id`, `insert_shared_chat_by_chat_id`), and a
/// chat on the device (Direct, Apple) has no server to follow. A read chat
/// stays read through each, both as listed and as stored. LibreChat's are
/// in `librechat_storage_wiring_test.dart`.
void main() {
  late AppDatabase serverDb;
  late AppDatabase directDb;
  late _EnvelopeApi api;
  late ProviderContainer container;

  ProviderContainer signedIn() {
    final signedIn = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: serverDb),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        isAuthenticatedProvider2.overrideWithValue(true),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        reviewerModeProvider.overrideWithValue(false),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        apiServiceProvider.overrideWithValue(api),
      ],
    );
    addTearDown(signedIn.dispose);
    return signedIn;
  }

  late bool warned;

  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() {
    serverDb = AppDatabase(NativeDatabase.memory());
    directDb = AppDatabase(NativeDatabase.memory());
    addTearDown(serverDb.close);
    addTearDown(directDb.close);
    api = _EnvelopeApi();
    addTearDown(api.dispose);
    container = signedIn();
  });

  // Read through its last change, a while ago.
  const changedAt = 1766300000;

  // What a change moves, and the chat before or after it.
  const plain = (
    title: 'Kite festival',
    pinned: false,
    archived: false,
    shareId: null,
  );
  const pinned = (
    title: 'Kite festival',
    pinned: true,
    archived: false,
    shareId: null,
  );
  const archived = (
    title: 'Kite festival',
    pinned: false,
    archived: true,
    shareId: null,
  );
  const shared = (
    title: 'Kite festival',
    pinned: false,
    archived: false,
    shareId: 'share-kite',
  );
  const renamed = (
    title: 'Kite day',
    pinned: false,
    archived: false,
    shareId: null,
  );
  _Envelope envelopeOf(Conversation chat) => (
    title: chat.title,
    pinned: chat.pinned,
    archived: chat.archived,
    shareId: chat.shareId,
  );

  final server = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.openWebUi,
  ).scopedId;
  final device = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.directLocal,
  ).scopedId;

  Future<void> pin(String id) => pinConversation(container, id, true);
  Future<void> unpin(String id) => pinConversation(container, id, false);
  Future<void> archive(String id) => archiveConversation(container, id, true);
  Future<void> unarchive(String id) =>
      archiveConversation(container, id, false);
  Future<void> share(String id) => shareConversation(container, id);
  Future<void> unshare(String id) => deleteSharedConversation(container, id);
  Future<void> rename(String id) =>
      renameDirectLocalConversation(container, id, renamed.title);

  final changes =
      <String, (String, _Envelope, _Envelope, Future<void> Function(String))>{
        'Open WebUI: pin': (server, plain, pinned, pin),
        'Open WebUI: unpin': (server, pinned, plain, unpin),
        'Open WebUI: archive': (server, plain, archived, archive),
        'Open WebUI: unarchive': (server, archived, plain, unarchive),
        'Open WebUI: share': (server, plain, shared, share),
        'Open WebUI: stop sharing': (server, shared, plain, unshare),
        'on the device: pin': (device, plain, pinned, pin),
        'on the device: unpin': (device, pinned, plain, unpin),
        'on the device: archive': (device, plain, archived, archive),
        'on the device: unarchive': (device, archived, plain, unarchive),
        'on the device: rename': (device, plain, renamed, rename),
      };

  for (final MapEntry(key: label, value: (id, before, after, change))
      in changes.entries) {
    test('$label keeps a read chat read', () async {
      final rows = ChatRows(
        chat: ChatRowData(
          id: 'chat-kite',
          title: before.title,
          pinned: before.pinned,
          archived: before.archived,
          createdAt: changedAt,
          updatedAt: changedAt,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      );
      final db = id == server ? serverDb : directDb;
      if (id == server) {
        await db.chatsDao.upsertServerChat(
          rows: rows,
          shareId: before.shareId,
          listLastReadAt: changedAt,
        );
      } else {
        await db.chatsDao.upsertLocalOnlyChat(
          rows: rows,
          lastReadAt: changedAt,
        );
      }
      Conversation chatIn(List<Conversation> chats) =>
          chats.firstWhere((chat) => conversationMatchesScopedId(chat, id));
      // The list, with the Archived section open, as the drawer shows it.
      Future<Conversation> listed(ProviderContainer container) async {
        container.listen(conversationsProvider, (_, _) {});
        // The first build closes the section; opening it builds again.
        await container.read(conversationsProvider.future);
        await container
            .read(conversationsProvider.notifier)
            .setArchivedChatsVisible(true);
        return chatIn(await container.read(conversationsProvider.future));
      }

      final start = await listed(container);
      expect(envelopeOf(start), before);
      expect(isConversationUnread(start), isFalse);

      await change(id);

      final shown = chatIn(container.read(conversationsProvider).requireValue);
      expect(envelopeOf(shown), after);
      expect(isConversationUnread(shown), isFalse);

      // The list stores the change under the chat's lock, asked for by now.
      await container
          .read(chatLocksProvider)
          .runExclusive('chat-kite', () async {});
      // A list built again from the store, as the next launch shows it.
      final relisted = await listed(signedIn());
      expect(envelopeOf(relisted), after);
      expect(isConversationUnread(relisted), isFalse);
      final stored = (await db.chatsDao.getChatMeta('chat-kite'))!;
      expect(stored.updatedAt, changedAt);
    });
  }

  // A chat found by search, in a folder further back than the list's page,
  // or opened before the list has loaded: the server's answer is stored all
  // the same, as no pull fetches a chat whose date has not moved.
  Future<void> seedLinked(String? shareId) =>
      serverDb.chatsDao.upsertServerChat(
        rows: ChatRows(
          chat: ChatRowData(
            id: 'chat-kite',
            title: plain.title,
            createdAt: changedAt,
            updatedAt: changedAt,
          ),
          blobHadTitle: true,
          blobHadHistory: false,
        ),
        shareId: shareId,
      );
  Future<void> newerChats(int count) => serverDb.batch(
    (batch) => batch.insertAll(serverDb.chats, [
      for (var i = 0; i < count; i++)
        ChatsCompanion.insert(
          id: 'newer-$i',
          title: 'Newer $i',
          createdAt: changedAt + 1,
          updatedAt: changedAt + 1,
        ),
    ]),
  );
  test('a link the device cannot store is still handed over', () async {
    await seedLinked(null);
    await serverDb.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE OF share_id ON chats '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );

    expect(await shareConversation(container, server), shared.shareId);
    expect((await serverDb.chatsDao.getChat('chat-kite'))!.shareId, isNull);
  });

  for (final (label, before, after, change) in [
    ('sharing', plain, shared, share),
    ('stop sharing', shared, plain, unshare),
  ]) {
    test('$label a chat past the listed page stores its link', () async {
      await seedLinked(before.shareId);
      await newerChats(200);
      container.listen(conversationsProvider, (_, _) {});
      final listed = await container.read(conversationsProvider.future);
      expect(listed, hasLength(200));
      expect(listed.map((chat) => chat.id), isNot(contains('chat-kite')));

      await change(server);

      final stored = (await serverDb.chatsDao.getChat('chat-kite'))!;
      expect(stored.shareId, after.shareId);
      expect(stored.updatedAt, changedAt);
    });

    test('$label a chat before the list has loaded stores its link', () async {
      await seedLinked(before.shareId);

      // Nothing has read the list yet: it starts loading after the change.
      await change(server);

      final stored = (await serverDb.chatsDao.getChat('chat-kite'))!;
      expect(stored.shareId, after.shareId);
      expect(stored.updatedAt, changedAt);
    });
  }
}

typedef _Envelope = ({
  String title,
  bool pinned,
  bool archived,
  String? shareId,
});

final class _EnvelopeApi extends ApiService {
  _EnvelopeApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-kite',
          name: 'Kite server',
          url: 'https://kite.example.test',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<void> pinConversation(String id, bool pinned) async {}

  @override
  Future<void> archiveConversation(String id, bool archived) async {}

  @override
  Future<String?> shareConversation(String id) async => 'share-kite';

  @override
  Future<void> deleteSharedConversation(String id) async {}
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}
