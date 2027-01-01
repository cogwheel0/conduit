import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_update_edits.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _chat = 'chat';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 8000;
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// Saves, and sends what is queued, with the real save.
class _SavingEngine extends SyncEngine {
  _SavingEngine(this.client);

  final FakeSyncApiClient client;
  var drains = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;

  PushSync _push(AppDatabase db) => PushSync(
    client: client,
    db: db,
    chatLocks: ref.read(chatLocksProvider),
    folderLocks: FolderLocks(),
    clock: _Clock(),
    remapper: IdRemapper(db),
  );

  @override
  Future<void> drainNowForDatabase(AppDatabase db) async {
    drains++;
    for (final op in await db.outboxDao.pendingForChat(_chat)) {
      try {
        await _push(db).pushUpdateChat(_chat, opSeq: op.seq);
        await db.outboxDao.markDone(op.seq);
      } on StateError {
        await db.outboxDao.markParked(op.seq, error: 'refused');
      }
    }
  }

  @override
  Future<void> saveNowForDatabase(AppDatabase db, String chatId) => _push(db)
      .pushUpdateChat(
        chatId,
        edits: ChatUpdateEdits.ended,
        opSeq: PushSync.notQueued,
      );
}

/// Connected: an answer goes on only with live updates.
class _Socket extends SocketService {
  _Socket(ServerConfig server) : super(serverConfig: server);

  @override
  bool get isConnected => true;

  @override
  String get sessionId => 'session';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

/// Notes what follows what on the server as each of the three is asked for.
class _Wire implements HttpClientAdapter {
  _Wire(this.server);

  final FakeOpenWebUiServer server;
  final asked = <String, List<String>>{};

  /// What asks for a completion.
  var completion = 'Regenerate';

  /// The end as it was saved last, where the server goes by that.
  Object? savedEnd;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final action = {
      '/api/chat/completions': completion,
      '/api/v1/chats/$_chat/fork': 'Branch',
      '/api/v1/chats/$_chat/clone': 'Duplicate',
      '/api/v1/chats/$_chat/share': 'Share',
    }[options.path];
    if (action != null) asked[action] = _wayOnServer(server, savedEnd);
    final body = switch (action) {
      'Share' => {'id': _chat, 'share_id': 'link'},
      'Branch' ||
      'Duplicate' => {...server.getChatById(_chat)!, 'id': 'branch'},
      _ when options.path.endsWith('/user/settings') => {
        'ui': <String, Object>{},
      },
      _ => null,
    };
    return ResponseBody.fromString(
      jsonEncode(body ?? {'detail': 'not here'}),
      body == null ? 404 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

List<String> _wayOnServer(FakeOpenWebUiServer server, Object? end) {
  final history = (server.getChatById(_chat)!['chat'] as Map)['history'] as Map;
  final messages = history['messages'] as Map;
  final way = <String>[];
  var id = (end ?? history['currentId']) as String?;
  while (id != null && !way.contains(id)) {
    way.insert(0, id);
    id = (messages[id] as Map?)?['parentId'] as String?;
  }
  return way;
}

void main() {
  final saved = (jsonDecode(
    File('test/fixtures/looped_chats.json').readAsStringSync(),
  ) as List).cast<Map<String, dynamic>>();
  Map<String, dynamic> named(String name) =>
      saved.singleWhere((chat) => chat['name'] == name);
  final looped = named('again-q3, next-question, changes saved');
  final healthy = named('again-q3, pulled-first, changes saved');

  final actions = <String, Future<void> Function(ProviderContainer)>{
    'Regenerate': (c) => regenerateMessage(c, 'Text of q9', null),
    'Branch': (c) => forkChatAtMessage(
      c,
      conversation: c.read(activeConversationProvider)!,
      messageId: 'a9',
    ),
    'Duplicate': (c) => cloneChatOnServer(
      c,
      conversation: c.read(activeConversationProvider)!,
      answering: () => false,
    ),
    'Continue': (c) => continueOpenWebUiAnswer(c, 'a9'),
    'Share': (c) => shareConversation(c, _chat),
  };

  late bool warned;
  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  /// Opens [chat] and runs [action] as the first thing in it. Gives what
  /// followed what on the server as it was asked, and how often a save was
  /// asked for and made before it.
  Future<
    ({
      List<String>? way,
      List<String>? wayAgain,
      int saves,
      int drains,
      bool waits,
      bool copyOwed,
    })
  >
  first(
    String action,
    Map<String, dynamic> chat, {
    int? refusedSave,
    bool again = false,
    bool movesEnd = true,
  }) async {
    final server = FakeOpenWebUiServer(nowEpochSeconds: () => 8000)
      ..seedChat(
        id: _chat,
        blob: chat['chat'] as Map<String, dynamic>,
        createdAt: 1,
        updatedAt: 7500,
      );
    final client = FakeSyncApiClient(server);
    final db = AppDatabase(NativeDatabase.memory());
    final direct = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    addTearDown(direct.close);
    final wire = _Wire(server);
    if (!movesEnd) {
      wire.savedEnd = ((chat['chat'] as Map)['history'] as Map)['currentId'];
      client.onUpdateChat = (_, blob) {
        if (blob case {'history': {'currentId': final String end}}) {
          wire.savedEnd = end;
        }
      };
    }
    if (action == 'Continue') wire.completion = action;
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = wire;
    api.dio.interceptors.clear();
    addTearDown(api.dispose);
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(direct),
        activeConversationProvider.overrideWith(_Active.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(
          action == 'Continue' ? _Socket(api.serverConfig) : null,
        ),
        syncEngineProvider.overrideWith(() => _SavingEngine(client)),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'fake-user',
            username: 'user',
            email: 'user@example.test',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'm', name: 'M'),
        ),
        userPermissionsProvider.overrideWith(
          (ref) async => <String, dynamic>{
            'chat': <String, dynamic>{'import': true},
          },
        ),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      ],
    );
    addTearDown(c.dispose);
    final pull = PullSync(
      client: client,
      db: db,
      locks: c.read(chatLocksProvider),
      remapper: IdRemapper(db),
    );
    final opened = withChatStorageProvenance(
      (await pull.pullChat(_chat))!,
      ChatStorageKind.openWebUi,
    );
    c.read(chatMessagesProvider);
    c.read(activeConversationProvider.notifier).set(opened);

    final engine = c.read(syncEngineProvider.notifier) as _SavingEngine;
    check(engine.drains).equals(0);
    final queued = <Future<bool>>[];
    final told = client.onUpdateChat;
    client.onUpdateChat = (id, blob) {
      told?.call(id, blob);
      queued.add(db.outboxDao.hasUnconfirmedUpdate(_chat));
      if (client.updateChatCalls == refusedSave) throw StateError('refused');
    };
    try {
      await actions[action]!(c);
    } on Object {
      // The stand-in gives no answer to a completion: it was asked.
    }
    final way = wire.asked[action];
    if (again) {
      await actions[action]!(c);
    }
    return (
      way: way,
      wayAgain: wire.asked[action],
      saves: client.updateChatCalls,
      drains: engine.drains,
      waits:
          (await Future.wait(queued)).contains(true) ||
          await db.outboxDao.hasUnconfirmedUpdate(_chat),
      copyOwed: await db.messagesDao.serverHasLoop('branch'),
    );
  }

  // Open WebUI 0.14 copies a chat as it reads it, which moves the end to the last
  // reply. Before that it copies the end as it was saved last.
  for (final movesEnd in [true, false]) {
    for (final action in ['Share', 'Duplicate']) {
      test('$action has the last answer where the chat ends in the loop, on a '
          'server that ${movesEnd ? 'moves' : 'keeps'} the end', () async {
        final done = await first(
          action,
          named('late-echo-q3, answer-edited, changes saved'),
          movesEnd: movesEnd,
        );
        check(done.way).isNotNull().deepEquals([
          'q1', 'a1', 'q2', 'a2', 'q3', 'a3', 'q4', 'a4', //
        ]);
      });
    }
  }

  test('an order that was not taken with the end is saved with the next '
      'action', () async {
    final done = await first('Share', looped, refusedSave: 2, again: true);
    check(done.way).isNotNull().not((way) => way.contains('q1'));
    check(done.wayAgain)
        .isNotNull()
        .deepEquals([...(looped['shows'] as List).cast<String>()]);
  });

  for (final action in actions.keys) {
    group('$action as the first thing', () {
      test('in a chat put back here goes by the right order', () async {
        final done = await first(action, looped);
        check(done.way)
            .isNotNull()
            .deepEquals([...(looped['shows'] as List).cast<String>()]);
        // Where the chat ends, then what follows what.
        check(done.saves).equals(2);
      });

      test('goes on where the order is not taken', () async {
        final done = await first(action, looped, refusedSave: 1);
        check(done.way).isNotNull().not((way) => way.contains('q1'));
        check(done.saves).equals(1);
        check(done.waits).isFalse();
        // The copy made then is put back here, and owed to the server.
        check(done.copyOwed)
            .equals(const {'Branch', 'Duplicate'}.contains(action));
      });

      test('in any other chat asks for nothing before', () async {
        final done = await first(action, healthy);
        check(done.way).isNotNull().contains('q1');
        check(done.saves).equals(0);
        // Duplicate sends what waits in any chat.
        check(done.drains).equals(action == 'Duplicate' ? 1 : 0);
      });
    });
  }
}
