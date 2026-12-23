@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/answering_chats.dart'
    show answeringChatIdsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open WebUI's search, answered by [server]: [asked] counts its requests;
/// refused for the network while [offline], after [hold] when one is set.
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
  int asked = 0;
  bool offline = false;
  Completer<void>? hold;

  @override
  Future<List<Map<String, dynamic>>> addChatTag(
    String chatId,
    String name, {
    ApiAuthSnapshot? authSnapshot,
  }) async => const <Map<String, dynamic>>[];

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
  }) async {
    asked++;
    await hold?.future;
    if (offline) {
      throw DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/chats/search'),
        reason: 'offline',
      );
    }
    return parseConversationSummaryModels(<String, dynamic>{
      'regular': server.searchChats(query ?? ''),
    });
  }
}

/// A store whose sync markers cannot be read.
final class _MarkersUnreadable extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('sync_meta')) throw StateError('unreadable');
    return executor.runSelect(statement, args);
  }
}

/// A store whose search index cannot be read.
final class _SearchUnreadable extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('chat_fts')) throw StateError('unreadable');
    return executor.runSelect(statement, args);
  }
}

/// Calls [onRead] each time the store's sync markers are read.
final class _OnMarkerRead extends QueryInterceptor {
  /// Called with the statement's arguments (the marker's key among them).
  void Function(List<Object?> args)? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('sync_meta')) onRead?.call(args);
    return executor.runSelect(statement, args);
  }
}

/// Which account is in charge, and its session, as a test switches them.
final class _InCharge extends Notifier<(PrimaryAccountKind, Object)> {
  @override
  (PrimaryAccountKind, Object) build() =>
      (PrimaryAccountKind.libreChat, Object());

  void switchTo(PrimaryAccountKind kind) => state = (kind, Object());
}

final _inCharge = NotifierProvider<_InCharge, (PrimaryAccountKind, Object)>(
  _InCharge.new,
);

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  /// Where a test's remapper reports a chat given its server id, as the
  /// engine forwards its own.
  final StreamController<RemapEvent> remaps =
      StreamController<RemapEvent>.broadcast(sync: true);

  @override
  Stream<RemapEvent> get remapEvents => remaps.stream;

  void report(SyncStatus status) => state = status;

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
        userPermissionsProvider.overrideWith(
          (_) async => {
            'chat': {'delete': false},
          },
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(userPermissionsProvider.future);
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
    // Whether it may be deleted is said all the same: this account may delete
    // none its server has. The other two are only on this device.
    expect(found.hits.map((hit) => hit.deletable), [true, false, false, true]);
  });

  test('a chat still called New Chat has no title of its own, and its hit '
      'does not repeat the stored one', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final db = AppDatabase(NativeDatabase.memory());
    final deviceDb = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    addTearDown(deviceDb.close);
    await db.buildFtsIfNeeded();
    await db.chatsDao.upsertServerChat(rows: _rows('New Chat', 'the harbour'));
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        hermesOnlyModeProvider.overrideWithValue(false),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        appDatabaseProvider.overrideWithValue(db),
        directLocalDatabaseProvider.overrideWithValue(deviceDb),
        apiServiceProvider.overrideWithValue(
          _SearchApi(FakeOpenWebUiServer())..offline = true,
        ),
        syncEngineProvider.overrideWith(_Engine.new),
        conversationsProvider.overrideWith(
          () => _Conversations([
            Conversation(
              id: 'New Chat',
              title: 'New Chat',
              createdAt: DateTime.utc(2026, 11),
              updatedAt: DateTime.utc(2026, 11),
            ),
          ]),
        ),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(conversationsProvider.future);
    Future<ChatSearchHit> hit(String query) async => (await ChatsService(
      container,
    ).search(ChatSearchQuery(query: query))).hits.single;

    // By its stored title, as before.
    final byTitle = await hit('new');
    expect((byTitle.title, byTitle.summary?.title), ('', ''));
    expect(byTitle.snippet, isNull);
    expect((await hit('harbour')).snippet, contains('\u2068harbour\u2069'));
  });

  group('an answer from this device', () {
    late AppDatabase deviceDb;
    late _SearchApi api;

    setUp(() {
      final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      addTearDown(
        () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
      );
      deviceDb = AppDatabase(NativeDatabase.memory());
      addTearDown(deviceDb.close);
      api = _SearchApi(FakeOpenWebUiServer());
    });

    ProviderContainer host({AppDatabase? accountDb}) {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          hermesOnlyModeProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          appDatabaseProvider.overrideWithValue(accountDb),
          directLocalDatabaseProvider.overrideWithValue(deviceDb),
          apiServiceProvider.overrideWithValue(api),
          syncEngineProvider.overrideWith(_Engine.new),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('is not complete while the account\'s store is not open', () async {
      api.offline = true;
      final container = host();
      // A whole copy, as far as the sync knows: the store is what is
      // missing.
      (container.read(syncEngineProvider.notifier) as _Engine).report(
        const SyncStatus(lastSuccessUpdatedAtWatermark: 1),
      );

      final found = await ChatsService(container)
          .search(const ChatSearchQuery(query: 'harbour'));

      expect(found.complete, isFalse);
    });

    test(
      'is not complete when the first sync ends while it searches',
      () async {
        final accountDb = AppDatabase(NativeDatabase.memory());
        addTearDown(accountDb.close);
        final container = host(accountDb: accountDb);
        final engine = container.read(syncEngineProvider.notifier) as _Engine;
        engine.report(const SyncStatus(phase: SyncPhase.running));
        api
          ..offline = true
          ..hold = Completer<void>();

        final searching = ChatsService(container)
            .search(const ChatSearchQuery(query: 'harbour'));
        // The index was read before the sync finished.
        engine.report(const SyncStatus(lastSuccessUpdatedAtWatermark: 1));
        api.hold!.complete();

        expect((await searching).complete, isFalse);
      },
    );

    test('is not complete when a pull starts while it searches', () async {
      final accountDb = AppDatabase(NativeDatabase.memory());
      addTearDown(accountDb.close);
      final container = host(accountDb: accountDb);
      final engine = container.read(syncEngineProvider.notifier) as _Engine;
      // Whole as the search begins.
      engine.report(const SyncStatus(lastSuccessUpdatedAtWatermark: 1));
      api
        ..offline = true
        ..hold = Completer<void>();

      final searching = ChatsService(container)
          .search(const ChatSearchQuery(query: 'harbour'));
      // A pull starts while the server is asked, and has not finished when
      // this device's copy answers.
      engine.report(
        const SyncStatus(
          phase: SyncPhase.running,
          lastSuccessUpdatedAtWatermark: 1,
        ),
      );
      api.hold!.complete();

      expect((await searching).complete, isFalse);
    });

    test('asks the server again after a change made here', () async {
      final container = host(accountDb: AppDatabase(NativeDatabase.memory()));
      addTearDown(container.read(appDatabaseProvider)!.close);
      final chats = ChatsService(container);
      const query = ChatSearchQuery(query: 'harbour');

      await chats.search(query);
      await chats.search(query);
      expect(api.asked, 2, reason: 'the second reuses the first answer');

      await chats.addTag(const ChatTagEdit(chatId: 'chat-1', name: 'trips'));
      await chats.search(query);
      expect(api.asked, 4);
    });

    test('from LibreChat\'s stored copy is complete only once its first '
        'pull has succeeded', () async {
      final libreChatDb = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChatDb.close);
      final client = LibreChatHttpClient(
        server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
      );
      addTearDown(client.close);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          hermesOnlyModeProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatDatabaseProvider.overrideWithValue(libreChatDb),
          directLocalDatabaseProvider.overrideWithValue(deviceDb),
          libreChatApiServiceProvider.overrideWithValue(
            LibreChatApiService(client),
          ),
          // Its server cannot search: the stored copy answers.
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => LibreChatCapabilities.minimal,
          ),
          libreChatSyncEngineProvider.overrideWithValue(null),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final chats = ChatsService(container);
      const query = ChatSearchQuery(query: 'harbour');

      expect((await chats.search(query)).complete, isFalse);

      await libreChatDb.syncMetaDao.setValue(
        LibreChatSyncEngine.watermarkKey,
        '1',
      );
      // The archive has a pull and a marker of its own, and its first pull
      // has not succeeded yet.
      expect((await chats.search(query)).complete, isFalse);

      await libreChatDb.syncMetaDao.setValue(
        LibreChatSyncEngine.archivedWatermarkKey,
        '1',
      );
      expect((await chats.search(query)).complete, isTrue);
    });

    test('from LibreChat\'s stored copy is asked for again once the pull '
        'under way has ended', () async {
      final fake = FakeLibreChatServer()..addUser();
      const server = LibreChatServer(baseUrl: 'https://chat.example.com');
      final auth = LibreChatAuthService(server, adapter: fake);
      addTearDown(auth.close);
      final signedIn =
          await auth.signIn(email: 'dev@example.com', password: 'devpassword')
              as LibreChatSignedIn;
      final client = LibreChatHttpClient(
        server: server,
        adapter: fake,
        session: LibreChatSessionHandle(
          session: signedIn.session,
          store: InMemoryLibreChatSessionStore(),
          renew: auth.renew,
        ),
      );
      addTearDown(client.close);
      final libreChatDb = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChatDb.close);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          hermesOnlyModeProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatDatabaseProvider.overrideWithValue(libreChatDb),
          libreChatDatabaseHoldProvider.overrideWithValue((_) => null),
          directLocalDatabaseProvider.overrideWithValue(deviceDb),
          libreChatApiServiceProvider.overrideWithValue(
            LibreChatApiService(client),
          ),
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => LibreChatCapabilities.minimal,
          ),
          activeLibreChatAccountProvider.overrideWithValue(null),
          isOnlineProvider.overrideWithValue(true),
          syncEngineProvider.overrideWith(_Engine.new),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final events = EventBus();
      final chats = ChatsService(container, events: events);
      // A window: it searches again when the sync's state moves.
      var last = chats.syncState();
      final answers = <bool>[];
      final whole = Completer<void>();
      Future<void> look() async {
        final found = await chats.search(const ChatSearchQuery(query: 'harbour'));
        answers.add(found.complete);
        if (found.complete && !whole.isCompleted) whole.complete();
      }

      final looked = Completer<void>();
      events.attach('window', (e) {
        if (e.event != ConduitEvents.syncStatus) return;
        final next = SyncState.fromJson(e.payload);
        final moved =
            next.running != last.running ||
            next.everCompleted != last.everCompleted;
        final first = next.everCompleted && !last.everCompleted;
        last = next;
        if (!moved) return;
        unawaited(
          look().whenComplete(() {
            if (first && !looked.isCompleted) looked.complete();
          }),
        );
      });

      // The first pull, asked for again while it runs, as at a start: its
      // second pass goes on after both lists were read once.
      final again = Completer<void>();
      fake.beforeAnswer = (request) async {
        final read = await libreChatDb.syncMetaDao.getValue(
          LibreChatSyncEngine.archivedWatermarkKey,
        );
        if (request.path == '/api/convos' && read != null) await again.future;
      };
      final sync = container.read(libreChatPrimarySyncProvider);
      final pulls = [
        sync.requestPull(reason: 'start'),
        sync.requestPull(reason: 'chats.list'),
      ];
      await looked.future;
      expect(answers, isNot(contains(true)));

      again.complete();
      await Future.wait(pulls);
      await whole.future;
      expect(last.running, isFalse);
    });

    test('asks the server again once an answer lands', () async {
      final server = FakeOpenWebUiServer()
        ..seedChat(
          id: 'chat-quiet',
          blob: _blob('chat-quiet', 'a quiet morning'),
          createdAt: 100,
          updatedAt: 100,
        );
      api = _SearchApi(server);
      final container = host(accountDb: AppDatabase(NativeDatabase.memory()));
      addTearDown(container.read(appDatabaseProvider)!.close);
      var now = DateTime.utc(2026, 12, 6, 12);
      final chats = ChatsService(container, events: EventBus(), now: () => now);
      const query = ChatSearchQuery(query: 'harbour');

      expect((await chats.search(query)).hits, isEmpty);
      expect(api.asked, 2);

      // The chat answers, and its answer mentions the harbour.
      container.read(activeChatIdsProvider.notifier).setActive('chat-quiet');
      // Read, as a window's list does, so the change is seen before the
      // next: a real answer takes far longer than this.
      container.read(answeringChatIdsProvider);
      // A window searches while it answers: the server's answer, from
      // before the answer lands, is kept.
      now = now.add(const Duration(seconds: 1));
      expect((await chats.search(query)).hits, isEmpty);
      expect(api.asked, 4);
      server.seedChat(
        id: 'chat-quiet',
        blob: _blob('chat-quiet', 'a quiet morning by the harbour'),
        createdAt: 100,
        updatedAt: 110,
      );
      container.read(activeChatIdsProvider.notifier).setInactive('chat-quiet');
      container.read(answeringChatIdsProvider);

      // Searched again at once, as a window does on the chats.changed that
      // follows.
      now = now.add(const Duration(seconds: 1));
      final found = await chats.search(query);
      expect(api.asked, 6);
      expect(found.hits.map((hit) => hit.chatId), ['chat-quiet']);
    });

    test('a failed read of whether the copy is whole is not left unhandled '
        'when the search itself fails', () async {
      final libreChatDb = AppDatabase(
        NativeDatabase.memory().interceptWith(_MarkersUnreadable()),
      );
      addTearDown(libreChatDb.close);
      final client = LibreChatHttpClient(
        server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
      );
      addTearDown(client.close);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          hermesOnlyModeProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatDatabaseProvider.overrideWithValue(libreChatDb),
          directLocalDatabaseProvider.overrideWithValue(deviceDb),
          libreChatApiServiceProvider.overrideWithValue(
            LibreChatApiService(client),
          ),
          libreChatCapabilitiesProvider.overrideWith(
            (ref) async => LibreChatCapabilities.minimal,
          ),
          libreChatSyncEngineProvider.overrideWithValue(null),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
        ],
      );
      addTearDown(container.dispose);

      // No Open WebUI account to answer tag:, so the search fails before
      // the read is awaited.
      await expectLater(
        ChatsService(container)
            .search(const ChatSearchQuery(query: 'tag:trips')),
        throwsA(isA<RpcError>()),
      );
    });

    test(
      'asks the server again once a chat made here is stored there',
      () async {
        final server = FakeOpenWebUiServer();
        api = _SearchApi(server);
        final accountDb = AppDatabase(NativeDatabase.memory());
        addTearDown(accountDb.close);
        await accountDb.buildFtsIfNeeded();
        final container = host(accountDb: accountDb);
        var now = DateTime.utc(2026, 12, 7, 12);
        final chats = ChatsService(
          container,
          events: EventBus(),
          now: () => now,
        );
        final repository = container.read(chatDatabaseRepositoryProvider);
        await repository.persistNewDirectChat(
          repository.openWebUiLocation!,
          _rows('local:sketch', 'a harbour sketch'),
          openWebUiContentHash: 'hash',
        );
        const query = ChatSearchQuery(query: 'harbour');

        // Not on the server yet: found as made here.
        expect((await chats.search(query)).hits.map((hit) => hit.chatId), [
          'local:sketch',
        ]);
        expect(api.asked, 2);

        // The upload succeeds: the server holds it under its own id, and this
        // device's rows move to that id.
        server.seedChat(
          id: 'chat-sketch',
          blob: _blob('chat-sketch', 'a harbour sketch'),
          createdAt: 120,
          updatedAt: 120,
        );
        final engine = container.read(syncEngineProvider.notifier) as _Engine;
        final remapper = IdRemapper(accountDb);
        final forwarding = remapper.remapEvents.listen(engine.remaps.add);
        addTearDown(forwarding.cancel);
        await remapper.remapChat(
          localId: 'local:sketch',
          serverId: 'chat-sketch',
          serverCreatedAt: 120,
          serverUpdatedAt: 120,
        );

        now = now.add(const Duration(seconds: 1));
        final found = await chats.search(query);
        expect(api.asked, 4);
        expect(found.hits.map((hit) => hit.chatId), ['chat-sketch']);
      },
    );

    test(
      'is not complete when this device\'s chats could not be read',
      () async {
        api.offline = true;
        final accountDb = AppDatabase(NativeDatabase.memory());
        addTearDown(accountDb.close);
        final unreadable = AppDatabase(
          NativeDatabase.memory().interceptWith(_SearchUnreadable()),
        );
        addTearDown(unreadable.close);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            hermesOnlyModeProvider.overrideWithValue(false),
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.openWebUi,
            ),
            appDatabaseProvider.overrideWithValue(accountDb),
            directLocalDatabaseProvider.overrideWithValue(unreadable),
            apiServiceProvider.overrideWithValue(api),
            syncEngineProvider.overrideWith(_Engine.new),
            conversationsProvider.overrideWith(() => _Conversations(const [])),
            currentUserProvider2.overrideWithValue(null),
          ],
        );
        addTearDown(container.dispose);
        // The account's copy is whole, as far as its sync knows.
        (container.read(syncEngineProvider.notifier) as _Engine).report(
          const SyncStatus(lastSuccessUpdatedAtWatermark: 1),
        );

        final found = await ChatsService(container)
            .search(const ChatSearchQuery(query: 'harbour'));

        expect(found.complete, isFalse);
      },
    );

    // The stored copy's first marker is read before the search and again
    // before a local-only answer is called complete.
    for (final (moment, read) in [
      ('while it checks the stored copy', 1),
      ('while it checks the stored copy again, after searching', 2),
    ]) {
      test('does not answer, or send the words to, another account that '
          'takes charge $moment', () async {
        final markers = _OnMarkerRead();
        final libreChatDb = AppDatabase(
          NativeDatabase.memory().interceptWith(markers),
        );
        addTearDown(libreChatDb.close);
        final client = LibreChatHttpClient(
          server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
        );
        addTearDown(client.close);
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            hermesOnlyModeProvider.overrideWithValue(false),
            primaryAccountKindProvider.overrideWith(
              (ref) => ref.watch(_inCharge).$1,
            ),
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_inCharge).$2,
            ),
            libreChatDatabaseProvider.overrideWithValue(libreChatDb),
            appDatabaseProvider.overrideWithValue(null),
            directLocalDatabaseProvider.overrideWithValue(deviceDb),
            libreChatApiServiceProvider.overrideWithValue(
              LibreChatApiService(client),
            ),
            libreChatCapabilitiesProvider.overrideWith(
              (ref) async => LibreChatCapabilities.minimal,
            ),
            libreChatSyncEngineProvider.overrideWithValue(null),
            apiServiceProvider.overrideWithValue(api),
            syncEngineProvider.overrideWith(_Engine.new),
            conversationsProvider.overrideWith(() => _Conversations(const [])),
            currentUserProvider2.overrideWithValue(null),
          ],
        );
        addTearDown(container.dispose);
        for (final key in const [
          LibreChatSyncEngine.watermarkKey,
          LibreChatSyncEngine.archivedWatermarkKey,
        ]) {
          await libreChatDb.syncMetaDao.setValue(key, '1');
        }
        // Open WebUI takes charge while LibreChat's markers are read.
        var reads = 0;
        markers.onRead = (args) {
          if (!args.contains(LibreChatSyncEngine.watermarkKey)) return;
          if (++reads != read) return;
          container
              .read(_inCharge.notifier)
              .switchTo(PrimaryAccountKind.openWebUi);
        };

        await expectLater(
          ChatsService(container).search(const ChatSearchQuery(query: 'harbour')),
          throwsA(
            isA<RpcError>().having(
              (error) => error.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
        expect(reads, read);
        expect(api.asked, 0);
      });
    }

    test('tag: with no Open WebUI account is refused as signed out', () async {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          hermesOnlyModeProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          appDatabaseProvider.overrideWithValue(null),
          directLocalDatabaseProvider.overrideWithValue(deviceDb),
          apiServiceProvider.overrideWithValue(null),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
        ],
      );
      addTearDown(container.dispose);

      await expectLater(
        ChatsService(container)
            .search(const ChatSearchQuery(query: 'tag:trips')),
        throwsA(
          isA<RpcError>().having(
            (error) => error.code,
            'code',
            ConduitErrorCodes.unauthenticated,
          ),
        ),
      );
    });
  });
}
