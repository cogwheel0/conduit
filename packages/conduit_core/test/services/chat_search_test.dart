import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_search.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/worker_manager.dart';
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
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open WebUI's search, answered by [server]; refused for the network while
/// [offline], and held at [holds] for a query listed there. [asked] records
/// each request's text, and [answered] completes once that text is answered.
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
  bool offline = false;
  final Map<String, Completer<void>> holds = <String, Completer<void>>{};
  final List<String> asked = <String>[];
  final Map<String, Completer<void>> answered = <String, Completer<void>>{};

  /// Completes once a request for these words has been sent.
  final Map<String, Completer<void>> sent = <String, Completer<void>>{};

  /// Tag lookups asked, by name.
  final List<String> taggedAsked = <String>[];

  @override
  Future<List<Map<String, dynamic>>> getChatsByTag(
    String name, {
    int limit = 50,
  }) async {
    taggedAsked.add(name);
    return const <Map<String, dynamic>>[];
  }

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
    asked.add(query ?? '');
    final out = sent[query ?? ''] ??= Completer<void>();
    if (!out.isCompleted) out.complete();
    await holds[query]?.future;
    if (offline) {
      throw DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/chats/search'),
        reason: 'offline',
      );
    }
    final found = parseConversationSummaryModels(<String, dynamic>{
      'regular': server.searchChats(query ?? ''),
    });
    final signal = answered[query ?? ''] ??= Completer<void>();
    if (!signal.isCompleted) signal.complete();
    return found;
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

List<String> _ids(ChatSearchAnswer answer) => [
  for (final found in answer.chats) found.conversation.id,
];

/// The one chat search behind the phone's sidebar and `chats.search`.
void main() {
  late AppDatabase accountDb;
  late AppDatabase deviceDb;
  late FakeOpenWebUiServer server;
  late _SearchApi api;

  setUp(() async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    accountDb = AppDatabase(NativeDatabase.memory());
    deviceDb = AppDatabase(NativeDatabase.memory());
    addTearDown(accountDb.close);
    addTearDown(deviceDb.close);
    await accountDb.buildFtsIfNeeded();
    // Pulled to this device.
    await accountDb.chatsDao.upsertServerChat(
      rows: _rows('chat-pulled', 'the harbour at dawn'),
    );
    await deviceDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows('direct-local:trip', 'a harbour walk'),
    );
    server = FakeOpenWebUiServer()
      ..seedChat(
        id: 'chat-pulled',
        blob: _blob('chat-pulled', 'the harbour at dawn'),
        createdAt: 100,
        updatedAt: 200,
      )
      // Never pulled: only the server can find it, by a message.
      ..seedChat(
        id: 'chat-older',
        blob: _blob('chat-older', 'ferries leave the harbour'),
        createdAt: 50,
        updatedAt: 50,
      );
    api = _SearchApi(server);
  });

  ChatSearchSources openWebUi() => ChatSearchSources(
    repository: ChatDatabaseRepository(
      openWebUiDatabase: accountDb,
      directLocalDatabase: deviceDb,
    ),
    account: ChatStorageKind.openWebUi,
    openWebUi: api,
  );

  test('online, the server finds a message this device never pulled, and '
      'the on-device chat comes after its hits', () async {
    final answer = await searchChats(openWebUi(), 'harbour');

    check(_ids(answer))
        .deepEquals(['chat-pulled', 'chat-older', 'direct-local:trip']);
    check(answer.localOnly).isFalse();
    check(answer.chats.map((found) => chatStorageKindOf(found.conversation)))
        .deepEquals([
          ChatStorageKind.openWebUi,
          ChatStorageKind.openWebUi,
          ChatStorageKind.directLocal,
        ]);
    // The matching text where this device holds the chat.
    check(answer.chats[0].snippet).isNotNull().contains('\u2068harbour\u2069');
    check(answer.chats[1].snippet).isNull();
  });

  test('online, a chat made here whose upload is still queued is found once, '
      'with its matching text, before the server\'s hits', () async {
    final repository = ChatDatabaseRepository(
      openWebUiDatabase: accountDb,
      directLocalDatabase: deviceDb,
    );
    // Made here, its createChat still in the outbox: the server cannot
    // know it.
    await repository.persistNewDirectChat(
      repository.openWebUiLocation!,
      _rows('local:queued', 'a harbour sketch'),
      openWebUiContentHash: 'hash',
    );

    final answer = await searchChats(
      ChatSearchSources(
        repository: repository,
        account: ChatStorageKind.openWebUi,
        openWebUi: api,
      ),
      'harbour',
    );

    check(_ids(answer)).deepEquals([
      'local:queued',
      'chat-pulled',
      'chat-older',
      'direct-local:trip',
    ]);
    check(chatStorageKindOf(answer.chats.first.conversation))
        .equals(ChatStorageKind.openWebUi);
    check(answer.chats.first.snippet)
        .isNotNull()
        .contains('\u2068harbour\u2069');
  });

  test('online, a chat deleted here while the server is answering stays '
      'out', () async {
    final answer = Completer<void>();
    api.holds['harbour'] = answer;

    final searching = searchChats(openWebUi(), 'harbour');
    await (api.sent['harbour'] ??= Completer<void>()).future;
    await accountDb.chatsDao.tombstoneWithOutbox('chat-pulled');
    answer.complete();

    check(_ids(await searching)).not((it) => it.contains('chat-pulled'));
  });

  test('a chat made here is found when only one may be listed, though a '
      'stored chat the server lacks and a chat changed here that the server '
      'finds both rank above it', () async {
    final repository = ChatDatabaseRepository(
      openWebUiDatabase: accountDb,
      directLocalDatabase: deviceDb,
    );
    // Stored, clean, and not on the server.
    await accountDb.chatsDao.upsertServerChat(
      rows: _rows('harbour-notes', 'harbour harbour harbour harbour'),
    );
    // Changed here and not sent, and still found by the server.
    await accountDb.chatsDao.updateEnvelopeWithOutbox(
      'chat-pulled',
      title: const Value('Harbour harbour harbour'),
      enqueue: true,
    );
    await repository.persistNewDirectChat(
      repository.openWebUiLocation!,
      _rows('local:queued', 'a sketch of the harbour'),
      openWebUiContentHash: 'hash',
    );

    final answer = await searchChats(
      ChatSearchSources(
        repository: repository,
        account: ChatStorageKind.openWebUi,
        openWebUi: api,
      ),
      'harbour',
      limit: 1,
    );

    check(_ids(answer)).contains('local:queued');
    check(_ids(answer).where((id) => id == 'chat-pulled')).length.equals(1);
  });

  test('offline, one store that cannot be read does not hide the other\'s '
      'chats', () async {
    api.offline = true;
    final unreadable = AppDatabase(
      NativeDatabase.memory().interceptWith(_SearchUnreadable()),
    );
    addTearDown(unreadable.close);

    final answer = await searchChats(
      ChatSearchSources(
        repository: ChatDatabaseRepository(
          openWebUiDatabase: accountDb,
          directLocalDatabase: unreadable,
        ),
        account: ChatStorageKind.openWebUi,
        openWebUi: api,
      ),
      'harbour',
    );

    check(_ids(answer)).deepEquals(['chat-pulled']);
    check(answer.localOnly).isTrue();
    check(answer.unreadStore).isTrue();
  });

  test('online, a chat this device holds with no change made here, that '
      'the server no longer returns (deleted there), is left out', () async {
    await accountDb.chatsDao.upsertServerChat(
      rows: _rows('chat-gone', 'the harbour wall'),
    );

    final answer = await searchChats(openWebUi(), 'harbour');

    check(_ids(answer)).not((it) => it.contains('chat-gone'));
  });

  test('online, an archived chat that matches is found and marked '
      'archived', () async {
    server.seedChat(
      id: 'chat-shelved',
      blob: _blob('chat-shelved', 'the harbour in winter'),
      createdAt: 80,
      updatedAt: 80,
      archived: true,
    );

    final answer = await searchChats(openWebUi(), 'harbour');

    final shelved = answer.chats.singleWhere(
      (found) => found.conversation.id == 'chat-shelved',
    );
    check(shelved.conversation.archived).isTrue();
    check(
      answer.chats
          .where((found) => found.conversation.id != 'chat-shelved')
          .map((found) => found.conversation.archived),
    ).every((it) => it.isFalse());
  });

  test(
    'a chat both requests find, archived between them, shows once',
    () async {
      final archivedAsk = Completer<void>();
      api.holds['harbour archived:true'] = archivedAsk;

      final searching = searchChats(openWebUi(), 'harbour');
      await (api.answered['harbour'] ??= Completer<void>()).future;
      server.toggleArchive('chat-pulled');
      archivedAsk.complete();
      final answer = await searching;

      check(_ids(answer).where((id) => id == 'chat-pulled')).length.equals(1);
    },
  );

  test('the same words again within a few seconds reuse the server\'s '
      'answer; new words, or later, ask again', () async {
    var now = DateTime.utc(2026, 12, 6, 12);
    final recent = RecentServerSearch(now: () => now);

    await searchChats(openWebUi(), 'harbour', recent: recent);
    check(api.asked).deepEquals(['harbour', 'harbour archived:true']);

    now = now.add(const Duration(seconds: 4));
    // The on-device chats are searched each time: one made since is found.
    await deviceDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows('direct-local:pier', 'the harbour pier'),
    );
    final again = await searchChats(openWebUi(), 'harbour', recent: recent);
    check(api.asked).length.equals(2);
    check(_ids(again)).contains('direct-local:pier');

    await searchChats(openWebUi(), 'ferries', recent: recent);
    check(api.asked).length.equals(4);

    now = now.add(const Duration(seconds: 5));
    final expired = await searchChats(openWebUi(), 'ferries', recent: recent);
    check(api.asked).length.equals(6);
    // Answered by the server again, not by this device's copy.
    check(expired.localOnly).isFalse();
    check(_ids(expired)).contains('chat-older');

    // A failed answer is not kept.
    api.offline = true;
    await searchChats(openWebUi(), 'tides', recent: recent);
    api.offline = false;
    await searchChats(openWebUi(), 'tides', recent: recent);
    check(api.asked).length.equals(10);
  });

  test('an archived: word in the words asks only for that part', () async {
    server.seedChat(
      id: 'chat-shelved',
      blob: _blob('chat-shelved', 'the harbour in winter'),
      createdAt: 80,
      updatedAt: 80,
      archived: true,
    );

    final archived = await searchChats(openWebUi(), 'harbour archived:true');
    check(api.asked).deepEquals(['harbour archived:true']);
    check([
      for (final found in archived.chats)
        if (chatStorageKindOf(found.conversation) == ChatStorageKind.openWebUi)
          (found.conversation.id, found.conversation.archived),
    ]).deepEquals([('chat-shelved', true)]);
    // The on-device chat is not archived, so it is not among them.
    check(_ids(archived)).not((it) => it.contains('direct-local:trip'));

    api.asked.clear();
    final live = await searchChats(openWebUi(), 'harbour archived:false');
    check(api.asked).deepEquals(['harbour archived:false']);
    check(_ids(live)).not((it) => it.contains('chat-shelved'));
    // This device's chats are matched by the words, not by the filter.
    check(_ids(live)).contains('direct-local:trip');
  });

  test('archived:true finds an archived chat on this device that live ones '
      'outrank, online and offline, when only one may be listed', () async {
    await deviceDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows('direct-local:harbour-pier', 'harbour harbour harbour'),
    );
    await deviceDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows('direct-local:shelf', 'once by a harbour'),
    );
    await deviceDb.chatsDao.updateEnvelope(
      'direct-local:shelf',
      archived: const Value(true),
    );

    final online = await searchChats(
      openWebUi(),
      'harbour archived:true',
      limit: 1,
    );
    check(_ids(online)).contains('direct-local:shelf');

    api.offline = true;
    final offline = await searchChats(
      openWebUi(),
      'harbour archived:true',
      limit: 1,
    );
    check(_ids(offline)).contains('direct-local:shelf');
  });

  test('online, a chat deleted here and not yet on the server stays out, '
      'and one changed here and not yet sent is found', () async {
    // Deleted here; the server still has it until the delete is sent.
    await accountDb.chatsDao.tombstoneWithOutbox('chat-pulled');
    // Renamed here to match, the rename still queued: the server's copy
    // does not match yet.
    server.seedChat(
      id: 'chat-renamed',
      blob: _blob('chat-renamed', 'nothing to see'),
      createdAt: 90,
      updatedAt: 90,
    );
    await accountDb.chatsDao.upsertServerChat(
      rows: _rows('chat-renamed', 'nothing to see'),
    );
    await accountDb.chatsDao.updateEnvelopeWithOutbox(
      'chat-renamed',
      title: const Value('Harbour plans'),
      enqueue: true,
    );

    final answer = await searchChats(openWebUi(), 'harbour');

    check(_ids(answer))
        .deepEquals(['chat-renamed', 'chat-older', 'direct-local:trip']);
  });

  test('tag: with no Open WebUI account to ask fails rather than finding '
      'nothing', () async {
    final repository = ChatDatabaseRepository(
      openWebUiDatabase: null,
      directLocalDatabase: deviceDb,
    );

    await check(
      searchChats(ChatSearchSources(repository: repository), 'tag:work'),
    ).throws<Object>();

    // LibreChat in charge, an Open WebUI client beside it: not asked.
    await check(
      searchChats(
        ChatSearchSources(
          repository: repository,
          account: ChatStorageKind.libreChat,
          openWebUi: api,
        ),
        'tag:work',
      ),
    ).throws<TagSearchUnavailable>();
    check(api.taggedAsked).isEmpty();
  });

  test('a LibreChat account with Hermes set up is searched, not taken for '
      'Hermes-only', () {
    final container = ProviderContainer(
      overrides: [
        hermesOnlyModeProvider.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        chatDatabaseRepositoryProvider.overrideWithValue(
          ChatDatabaseRepository(
            openWebUiDatabase: null,
            directLocalDatabase: deviceDb,
          ),
        ),
        libreChatApiServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    check(container.read(chatSearchSourcesProvider).hermesOnly).isFalse();
  });

  test('offline, this device\'s copy answers with the on-device chat, and '
      'says it is local only', () async {
    api.offline = true;

    final answer = await searchChats(openWebUi(), 'harbour');

    check(_ids(answer)).unorderedEquals(['chat-pulled', 'direct-local:trip']);
    check(answer.localOnly).isTrue();
  });

  test(
    'with no account, only the on-device chats; Hermes-only, none',
    () async {
      final repository = ChatDatabaseRepository(
        openWebUiDatabase: null,
        directLocalDatabase: deviceDb,
      );

      final none = await searchChats(
        ChatSearchSources(repository: repository),
        'harbour',
      );
      check(_ids(none)).deepEquals(['direct-local:trip']);
      check(none.localOnly).isFalse();

      final hermes = await searchChats(
        ChatSearchSources(repository: repository, hermesOnly: true),
        'harbour',
      );
      check(hermes.chats).isEmpty();
    },
  );

  group('LibreChat in charge', () {
    late AppDatabase libreChatDb;
    late LibreChatApiService libreChat;

    setUp(() async {
      libreChatDb = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChatDb.close);
      await libreChatDb.buildFtsIfNeeded();
      await libreChatDb.chatsDao.upsertServerChat(
        rows: _rows('lc-pulled', 'the harbour at dawn'),
      );
      const address = LibreChatServer(baseUrl: 'https://chat.example.com');
      final fake = FakeLibreChatServer()
        ..addUser()
        ..addConversation(
          'lc-pulled',
          title: 'lc-pulled',
          messageList: [
            {'messageId': 'a', 'text': 'the harbour at dawn'},
          ],
        )
        ..addConversation(
          'lc-elsewhere',
          title: 'Ferries',
          messageList: [
            {'messageId': 'b', 'text': 'ferries leave the harbour'},
          ],
        )
        ..addConversation(
          'lc-shelved',
          title: 'Winter',
          archived: true,
          messageList: [
            {'messageId': 'c', 'text': 'the harbour in winter'},
          ],
        );
      final auth = LibreChatAuthService(address, adapter: fake);
      addTearDown(auth.close);
      final signedIn = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn;
      final client = LibreChatHttpClient(
        server: address,
        adapter: fake,
        session: LibreChatSessionHandle(
          session: signedIn.session,
          store: InMemoryLibreChatSessionStore(),
          renew: auth.renew,
        ),
      );
      addTearDown(client.close);
      libreChat = LibreChatApiService(client);
    });

    ChatSearchSources sources({required bool serverSearches}) =>
        ChatSearchSources(
          repository: ChatDatabaseRepository(
            openWebUiDatabase: null,
            directLocalDatabase: deviceDb,
            libreChatDatabase: libreChatDb,
          ),
          account: ChatStorageKind.libreChat,
          libreChat: serverSearches ? libreChat : null,
          // An Open WebUI client beside it is never asked.
          openWebUi: api,
        );

    test('an archived: word asks its server for that list only, by the '
        'other words', () async {
      final shelved = await searchChats(
        sources(serverSearches: true),
        'harbour archived:true',
      );
      check([
        for (final id in _ids(shelved))
          if (id.startsWith('lc-')) id,
      ]).deepEquals(['lc-shelved']);

      final live = await searchChats(
        sources(serverSearches: true),
        'harbour archived:false',
      );
      check([
        for (final id in _ids(live))
          if (id.startsWith('lc-')) id,
      ]).unorderedEquals(['lc-pulled', 'lc-elsewhere']);
    });

    test('its server answers when it can search, then the on-device '
        'chat', () async {
      final answer = await searchChats(
        sources(serverSearches: true),
        'harbour',
      );

      check(_ids(answer)).unorderedEquals([
        'lc-pulled',
        'lc-elsewhere',
        'lc-shelved',
        'direct-local:trip',
      ]);
      check(_ids(answer).last).equals('direct-local:trip');
      check(
        answer.chats
            .singleWhere((found) => found.conversation.id == 'lc-shelved')
            .conversation
            .archived,
      ).isTrue();
      check(chatStorageKindOf(answer.chats.first.conversation))
          .equals(ChatStorageKind.libreChat);
      check(answer.localOnly).isFalse();
    });

    test('without server search, its stored copy answers', () async {
      final answer = await searchChats(
        sources(serverSearches: false),
        'harbour',
      );

      check(_ids(answer)).unorderedEquals(['lc-pulled', 'direct-local:trip']);
      check(answer.localOnly).isTrue();
    });
  });
}
