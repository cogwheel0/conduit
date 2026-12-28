import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _chat = 'chat-robin';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

/// Open WebUI over HTTP, for the reads the open page makes itself.
class _Web implements HttpClientAdapter {
  _Web(this.server);

  final FakeOpenWebUiServer server;

  /// Once set, the page's next read of the chat waits for it, with the copy
  /// the server had when it was asked.
  Completer<void>? holdRead;
  final Completer<void> readHeld = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    ResponseBody json(Object? body) => ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
    switch (options.path) {
      case '/api/v1/chats/$_chat':
        final reply = json(server.getChatById(_chat));
        final hold = holdRead;
        if (hold != null && !readHeld.isCompleted) {
          readHeld.complete();
          await hold.future;
        }
        return reply;
      case '/api/v1/chats/$_chat/runs' || '/api/tasks/chat/$_chat':
        return json({
          'run_ids': server.getTaskIdsByChat(_chat),
          'task_ids': server.getTaskIdsByChat(_chat),
        });
      default:
        return json(const <String, Object?>{});
    }
  }

  @override
  void close({bool force = false}) {}
}

/// The sync engine's client, which can lose the server.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  bool offline = false;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (offline) throw StateError('no connection');
    return super.getChatRaw(id);
  }

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    if (offline) throw StateError('no connection');
    return super.updateChat(id, fullBlob);
  }
}

/// A database whose reads can be made to fail.
class _Reads extends QueryInterceptor {
  bool fail = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (fail) throw StateError('the store cannot be read');
    return super.runSelect(executor, statement, args);
  }
}

/// The turns of [messages], the first this account's and any after it another
/// person's, who may reply in the shared chat.
Map<String, Object?> _history(List<(String, bool)> messages) => {
  'title': 'Birds',
  'history': {
    'currentId': 'm${messages.length - 1}',
    'messages': {
      for (final (index, (content, done)) in messages.indexed)
        'm$index': {
          'id': 'm$index',
          'parentId': index == 0 ? null : 'm${index - 1}',
          'childrenIds': [if (index < messages.length - 1) 'm${index + 1}'],
          'role': index.isEven ? 'user' : 'assistant',
          'content': content,
          if (index.isOdd) 'done': done,
          'user_id': index < 2 ? FakeOpenWebUiServer.userId : 'wren',
          'timestamp': index + 1,
        },
    },
  },
};

/// A page following an answer another client started, on a device that syncs.
class _Page {
  _Page._(
    this.server,
    this.db,
    this.reads,
    this.web,
    this.client,
    this.container,
  );

  final FakeOpenWebUiServer server;
  final AppDatabase db;
  final _Reads reads;
  final _Web web;
  final _Client client;
  final ProviderContainer container;

  List<ChatMessage> get messages => container.read(chatMessagesProvider);

  Future<void> pull() =>
      container.read(syncEngineProvider.notifier).pullChatNow(_chat);

  /// Another client's save of the whole chat.
  void save(List<(String, bool)> messages) =>
      server.saveFromTask(_chat, _history(messages));

  /// Opens the chat as the store has it; the server has [later] by then.
  static Future<_Page> open({List<(String, bool)>? later}) async {
    final server =
        FakeOpenWebUiServer(nowEpochSeconds: _TestClock().nowEpochSeconds)
          ..seedChat(
            id: _chat,
            blob: _history([('Robin?', true), ('rob', false)]),
            createdAt: 1,
            updatedAt: 1,
          )
          ..runTask(_chat, 'task-1');
    final reads = _Reads();
    final db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    final web = _Web(server);
    final client = _Client(server);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://heron.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = web;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWith((ref) => client),
        syncClockProvider.overrideWithValue(_TestClock()),
        isOnlineProvider.overrideWith((ref) => true),
      ],
    );
    final page = _Page._(server, db, reads, web, client, container);
    container
      ..listen(syncEngineProvider, (_, _) {})
      ..listen(chatMessagesProvider, (_, _) {});
    await page.pull();
    if (later != null) page.save(later);
    container
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            assembleConversation(
              (await db.chatsDao.getChat(_chat))!,
              await db.messagesDao.getForChat(_chat),
            ),
            ChatStorageKind.openWebUi,
          ),
        );
    await Future<void>.delayed(const Duration(seconds: 10));
    check(page.messages.last.isStreaming).isTrue();
    return page;
  }

  /// The answer ends with the server's copy as [messages], and the page's
  /// last read of it is out until [release].
  Future<void> endWith(List<(String, bool)> messages) async {
    save(messages);
    server.endTask(_chat, 'task-1');
    web.holdRead = Completer<void>();
    await web.readHeld.future;
  }

  Future<void> release() async {
    web.holdRead!.complete();
    await Future<void>.delayed(const Duration(seconds: 30));
  }

  Future<void> close() async {
    container.dispose();
    await Future<void>.delayed(Duration.zero);
    await db.close();
  }
}

const _ended = [('Robin?', true), ('robin', true)];
const _wentOn = [..._ended, ('Wren?', true), ('wren', true)];

// The page follows an answer another client started, and reads the chat once
// more as it ends. What the store gets meanwhile the page does not take while
// it follows, and that read can be older than it.
void main() {
  void onPage(String name, Future<void> Function(_Page page) body) => test(
    name,
    () => onFakeTime(() async {
      final page = await _Page.open();
      try {
        await body(page);
      } finally {
        await page.close();
      }
    }),
  );
  List<String> texts(_Page page) => [
    for (final message in page.messages) message.content,
  ];
  final all = [for (final (text, _) in _wentOn) text];

  for (final (name, offline, sameSecond, renamed) in [
    ('', false, false, false),
    (', also when the read after it fails', true, false, false),
    // The server dates a chat in whole seconds.
    (', also within the same second', true, true, false),
    // Kept beside a change of its own, the store dates its copy by the last
    // one both had.
    (', also beside a new title not sent yet', true, false, true),
  ]) {
    onPage('messages stored while the last read of a followed answer is out '
        'are shown once it is in$name', (page) async {
      await page.endWith(_ended);
      if (renamed) {
        page.client.offline = true;
        await page.db.chatsDao.updateEnvelopeWithOutbox(
          _chat,
          title: const Value('Garden birds'),
          enqueue: true,
        );
        page.client.offline = false;
      }
      if (!sameSecond) await Future<void>.delayed(const Duration(seconds: 2));
      page.save(_wentOn);
      await page.pull();
      check((await page.db.messagesDao.getForChat(_chat)).length).equals(4);
      page.client.offline = offline;
      await page.release();
      check(texts(page)).deepEquals(all);
    });
  }

  onPage('messages the last read is the first to bring stay when the store '
      'never gets them', (page) async {
    page.client.offline = true;
    await page.endWith(_wentOn);
    await page.release();
    check(texts(page)).deepEquals(all);
    check(page.messages.last.isStreaming).isFalse();
  });

  onPage('a followed answer ends also when the store cannot be read', (
    page,
  ) async {
    await page.endWith(_ended);
    page.reads.fail = true;
    await page.release();
    page.reads.fail = false;
    check(texts(page)).deepEquals([for (final (text, _) in _ended) text]);
    check(page.messages.last.isStreaming).isFalse();
  });

  onPage('an answer that runs again by the time its end is read is not taken '
      'for cut off', (page) async {
    await page.endWith(_ended);
    await Future<void>.delayed(const Duration(seconds: 2));
    page
      ..save([('Robin?', true), ('robin and', false)])
      ..server.runTask(_chat, 'task-2');
    await page.pull();
    await page.release();
    check(page.messages.last.error).isNull();
    check(page.client.updateChatCalls).equals(0);
    check(await page.db.outboxDao.pendingForChat(_chat)).isEmpty();
  });

  test('an answer opened again is written on beside another person\'s that '
      'came after it', () {
    return onFakeTime(() async {
      List<(String, bool)> turns(String own, {bool done = false}) => [
        ('Robin?', true),
        (own, done),
        ('Wren?', true),
        ('wr', false),
      ];
      final page = await _Page.open(later: turns('robi'));
      try {
        check(texts(page)).deepEquals(['Robin?', 'robi']);
        page.save(turns('robin an'));
        // The page counts the time between two reads with the real clock.
        page.container
            .read(chatMessagesProvider.notifier)
            .debugPrimeReopenedSnapshotAttempt();
        await Future<void>.delayed(const Duration(seconds: 10));
        check(texts(page)).deepEquals(['Robin?', 'robin an']);
        page.save(turns('robin and wren', done: true));
        page.server.endTask(_chat, 'task-1');
        await Future<void>.delayed(const Duration(seconds: 30));
        check([
          for (final message in page.messages)
            (message.content, message.isStreaming),
        ]).deepEquals([
          ('Robin?', false),
          ('robin and wren', false),
          ('Wren?', false),
          ('wr', true),
        ]);
      } finally {
        await page.close();
      }
    });
  });
}
