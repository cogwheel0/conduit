@TestOn('vm')
library;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open WebUI's search, answered by [server].
final class _SearchApi extends ApiService {
  _SearchApi(this.server)
    : super(
        serverConfig: const ServerConfig(
          id: 'account',
          name: 'Home',
          url: 'https://owui.example',
        ),
        workerManager: WorkerManager(),
      );

  final FakeOpenWebUiServer server;

  @override
  Future<List<Conversation>> searchChats({
    String? query,
    String? userId,
    String? model,
    String? tag,
    String? folderId,
    DateTime? fromDate,
    DateTime? toDate,
    bool? pinned,
    bool? archived,
    int? limit,
    int? offset,
    String? sortBy,
    String? sortOrder,
  }) async => parseConversationSummaryModels(<String, dynamic>{
    'regular': server.searchChats(query ?? ''),
  });
}

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

final class _Conversations extends Conversations {
  _Conversations(this.initial);

  final List<Conversation> initial;

  @override
  Future<List<Conversation>> build() async => initial;
}

Map<String, dynamic> _blob(String id, String text) => <String, dynamic>{
  'title': id,
  'history': <String, dynamic>{
    'currentId': '$id-m',
    'messages': <String, dynamic>{
      '$id-m': <String, dynamic>{
        'id': '$id-m',
        'parentId': null,
        'childrenIds': <String>[],
        'role': 'user',
        'content': text,
        'timestamp': 100,
      },
    },
  },
};

ChatRows _rows(String id, String text) => ChatBlobMapper.blobToRows(
  chatId: id,
  blob: _blob(id, text),
  title: id,
  createdAt: 100,
  updatedAt: 100,
);

/// `chats.search` is the core's one search: the server's answer while it
/// is reachable, merged with the chats kept on this device, and each hit
/// carries the chat's summary when the list holds it.
void main() {
  test('finds a message only the server holds and an on-device chat, with '
      'the listed chat\'s summary', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final accountDb = AppDatabase(NativeDatabase.memory());
    final deviceDb = AppDatabase(NativeDatabase.memory());
    addTearDown(accountDb.close);
    addTearDown(deviceDb.close);
    await accountDb.buildFtsIfNeeded();
    // Synced here, and listed.
    await accountDb.chatsDao.upsertServerChat(
      rows: _rows('chat-listed', 'the harbour at dawn'),
    );
    await deviceDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows('direct-local:trip', 'a harbour walk'),
    );
    final server = FakeOpenWebUiServer()
      ..seedChat(
        id: 'chat-listed',
        blob: _blob('chat-listed', 'the harbour at dawn'),
        createdAt: 100,
        updatedAt: 200,
      )
      // Never pulled to this device: only the server can find it.
      ..seedChat(
        id: 'chat-older',
        blob: _blob('chat-older', 'ferries leave the harbour'),
        createdAt: 50,
        updatedAt: 50,
      );
    final listed = Conversation(
      id: 'chat-listed',
      title: 'chat-listed',
      createdAt: DateTime.utc(2026, 11, 1),
      updatedAt: DateTime.utc(2026, 11, 2),
      pinned: true,
    );
    // Made here, its create still queued: listed as the core lists a chat
    // of the account's store.
    final queued = withChatStorageProvenance(
      Conversation(
        id: 'local:queued',
        title: 'Sketches',
        createdAt: DateTime.utc(2026, 11, 3),
        updatedAt: DateTime.utc(2026, 11, 3),
      ),
      ChatStorageKind.openWebUi,
    );
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        hermesOnlyModeProvider.overrideWithValue(false),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(accountDb),
        directLocalDatabaseProvider.overrideWithValue(deviceDb),
        apiServiceProvider.overrideWithValue(_SearchApi(server)),
        syncEngineProvider.overrideWith(_Engine.new),
        conversationsProvider.overrideWith(
          () => _Conversations([queued, listed]),
        ),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final repository = container.read(chatDatabaseRepositoryProvider);
    await repository.persistNewDirectChat(
      repository.openWebUiLocation!,
      _rows('local:queued', 'a harbour sketch'),
      openWebUiContentHash: 'hash',
    );
    await container.read(conversationsProvider.future);

    final found = await ChatsService(container)
        .search(const ChatSearchQuery(query: 'harbour'));

    expect(found.hits.map((hit) => hit.chatId), [
      'local:queued',
      'chat-listed',
      'chat-older',
      'direct-local:trip',
    ]);
    // Not on the server yet, and listed: its summary and the list's title.
    expect(found.hits.first.summary?.id, 'local:queued');
    expect(found.hits.first.title, 'Sketches');
    final hit = found.hits[1];
    expect(hit.summary?.pinned, isTrue);
    // This device's index gives the matching text of a chat it holds.
    expect(hit.snippet, contains('\u2068harbour\u2069'));
    // Not in the list: no summary to read a menu from.
    expect(found.hits[2].summary, isNull);
    expect(found.hits.last.summary, isNull);
  });
}
