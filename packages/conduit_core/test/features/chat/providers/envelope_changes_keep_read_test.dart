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
  ChatRows rows(String id) => ChatRows(
    chat: ChatRowData(
      id: id,
      title: 'Kite festival',
      createdAt: changedAt,
      updatedAt: changedAt,
    ),
    blobHadTitle: true,
    blobHadHistory: false,
  );

  final server = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.openWebUi,
  ).scopedId;
  final device = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.directLocal,
  ).scopedId;

  final changes =
      <
        String,
        (
          String,
          AppDatabase Function(),
          Future<void> Function(ProviderContainer),
        )
      >{
        'Open WebUI: pin': (
          server,
          () => serverDb,
          (c) => pinConversation(c, server, true),
        ),
        'Open WebUI: unpin': (
          server,
          () => serverDb,
          (c) => pinConversation(c, server, false),
        ),
        'Open WebUI: archive': (
          server,
          () => serverDb,
          (c) => archiveConversation(c, server, true),
        ),
        'Open WebUI: unarchive': (
          server,
          () => serverDb,
          (c) => archiveConversation(c, server, false),
        ),
        'Open WebUI: share': (
          server,
          () => serverDb,
          (c) => shareConversation(c, server),
        ),
        'Open WebUI: stop sharing': (
          server,
          () => serverDb,
          (c) => deleteSharedConversation(c, server),
        ),
        'on the device: pin': (
          device,
          () => directDb,
          (c) => pinConversation(c, device, true),
        ),
        'on the device: unpin': (
          device,
          () => directDb,
          (c) => pinConversation(c, device, false),
        ),
        'on the device: archive': (
          device,
          () => directDb,
          (c) => archiveConversation(c, device, true),
        ),
        'on the device: unarchive': (
          device,
          () => directDb,
          (c) => archiveConversation(c, device, false),
        ),
        'on the device: rename': (
          device,
          () => directDb,
          (c) => renameDirectLocalConversation(c, device, 'Kite day'),
        ),
      };

  for (final MapEntry(key: label, value: (id, db, change)) in changes.entries) {
    test('$label keeps a read chat read', () async {
      if (id == server) {
        await serverDb.chatsDao.upsertServerChat(
          rows: rows('chat-kite'),
          listLastReadAt: changedAt,
        );
      } else {
        await directDb.chatsDao.upsertLocalOnlyChat(
          rows: rows('chat-kite'),
          lastReadAt: changedAt,
        );
      }
      // The list, with the Archived section open, as the drawer shows it.
      Future<Conversation Function()> listed(ProviderContainer c) async {
        c.listen(conversationsProvider, (_, _) {});
        await c.read(conversationsProvider.future);
        await c
            .read(conversationsProvider.notifier)
            .setArchivedChatsVisible(true);
        bool isListed(Conversation chat) =>
            conversationMatchesScopedId(chat, id);
        for (var turn = 0; ; turn++) {
          final chats = c.read(conversationsProvider).value;
          if (chats != null && chats.any(isListed)) break;
          if (turn == 50) fail('the list never showed the chat');
          await pumpEventQueue();
        }
        return () =>
            c.read(conversationsProvider).requireValue.firstWhere(isListed);
      }

      final shown = await listed(container);
      expect(isConversationUnread(shown()), isFalse);

      await change(container);
      // The list's write of the change reaches the database.
      await pumpEventQueue();

      // The chat as the list now shows it, and as a list built from the
      // store again (the next launch, say) shows it.
      expect(isConversationUnread(shown()), isFalse);
      final relisted = await listed(signedIn());
      expect(isConversationUnread(relisted()), isFalse);
      final stored = (await db().chatsDao.getChatMeta('chat-kite'))!;
      expect(stored.updatedAt, changedAt);
    });
  }
}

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
