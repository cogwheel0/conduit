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
import 'package:conduit_core/features/chat/services/chat_transport_dispatch.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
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
import 'support/chat_transport_harness.dart';

const _chat = 'chat-robin';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

const _heron = ServerConfig(
  id: 'heron',
  name: 'Heron',
  url: 'https://heron.example.test',
);

class _Socket extends MockSocketService {
  _Socket(super.injector);

  @override
  ServerConfig get serverConfig => _heron;

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

/// Open WebUI over HTTP, for the reads the open page makes itself.
class _Web implements HttpClientAdapter {
  _Web(this.server);

  final FakeOpenWebUiServer server;

  /// Whether the chat's tasks can be read, and how often they were.
  bool tasksRead = true;
  Completer<void>? holdTasks;
  int taskReads = 0;
  int reads = 0;

  /// Whether the chat can be read, and how often that failed.
  bool chatReads = true;
  int failedReads = 0;

  /// The last piece of the answer m3 the server has sent.
  int? sequence;

  /// Once set, the page's next read of the chat waits for it, with the copy
  /// the server had when it was asked.
  Completer<void>? holdRead;

  /// Whether that holds for each of its reads from then on, not for one.
  bool holdsAll = false;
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
        if (!chatReads) {
          failedReads++;
          throw StateError('no connection');
        }
        reads++;
        final reply = json({
          ...?server.getChatById(_chat),
          if (sequence != null) 'stream_sequences': {'m3': sequence},
        });
        final hold = holdRead;
        if (hold != null && (holdsAll || !readHeld.isCompleted)) {
          if (!readHeld.isCompleted) readHeld.complete();
          await hold.future;
        }
        return reply;
      case '/api/v1/chats/$_chat/runs' || '/api/tasks/chat/$_chat':
        taskReads++;
        await holdTasks?.future;
        if (!tasksRead) throw StateError('no connection');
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
  int reads = 0;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    reads++;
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
Map<String, Object?> _history(
  List<(String, bool)> messages, {
  bool others = true,
}) => {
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
          'user_id': index < 2 || !others ? FakeOpenWebUiServer.userId : 'wren',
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
  bool others = true;

  List<ChatMessage> get messages => container.read(chatMessagesProvider);

  Future<void> pull() =>
      container.read(syncEngineProvider.notifier).pullChatNow(_chat);

  /// Another client's save of the whole chat.
  void save(List<(String, bool)> messages) =>
      server.saveFromTask(_chat, _history(messages, others: others));

  /// Opens the chat as the store has it; the server has [later] by then. With
  /// [others], every message after the first two is another person's.
  static Future<_Page> open({
    List<(String, bool)> stored = const [('Robin?', true), ('rob', false)],
    List<(String, bool)>? later,
    bool others = true,
    FakeSocketInjector? socket,
    bool tasksRead = true,
  }) async {
    final server =
        FakeOpenWebUiServer(nowEpochSeconds: _TestClock().nowEpochSeconds)
          ..seedChat(
            id: _chat,
            blob: _history(stored, others: others),
            createdAt: 1,
            updatedAt: 1,
          )
          ..runTask(_chat, 'task-1');
    if (later == null && stored.last.$2) server.endTask(_chat, 'task-1');
    final reads = _Reads();
    final db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    final web = _Web(server)..tasksRead = tasksRead;
    final client = _Client(server);
    final api = ApiService(
      serverConfig: _heron,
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
        socketServiceProvider.overrideWithValue(
          socket == null ? null : _Socket(socket) as SocketService,
        ),
        syncApiClientProvider.overrideWith((ref) => client),
        syncClockProvider.overrideWithValue(_TestClock()),
        isOnlineProvider.overrideWith((ref) => true),
      ],
    );
    final page = _Page._(server, db, reads, web, client, container)
      ..others = others;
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
    if (!stored.last.$2) check(page.messages.last.isStreaming).isTrue();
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

  List<(String, bool)> asked(String answer, {bool done = false}) => [
    ..._ended,
    ('Wren?', true),
    (answer, done),
  ];

  // Asked in the browser, and opened here before the answer ends: what this
  // device has stored ends with an earlier answer.
  test('an answer asked on another device is followed to its end where the '
      'chat was stored before it', () {
    return onFakeTime(() async {
      final page = await _Page.open(
        stored: _ended,
        later: asked('wr'),
        others: false,
      );
      try {
        await page.pull();
        await Future<void>.delayed(const Duration(seconds: 5));
        check(texts(page)).deepEquals(['Robin?', 'robin', 'Wren?', 'wr']);
        check(page.messages.last.isStreaming).isTrue();
        page
          ..save(asked('wren', done: true))
          ..server.endTask(_chat, 'task-1');
        await Future<void>.delayed(const Duration(seconds: 30));
        check(texts(page).last).equals('wren');
        check(page.messages.last.isStreaming).isFalse();
      } finally {
        await page.close();
      }
    });
  });

  test('an answer another device asks for while the chat is open is written '
      'here as it comes', () {
    return onFakeTime(() async {
      final socket = FakeSocketInjector();
      final page = await _Page.open(
        stored: _ended,
        others: false,
        socket: socket,
      );
      void keep(String answer, {bool done = false}) {
        final blob = _history(asked(answer, done: done), others: false);
        ((blob['history']! as Map)['messages'] as Map)['m3']['output'] = [
          {
            'type': 'message',
            'id': 'item-1',
            'role': 'assistant',
            'status': done ? 'completed' : 'in_progress',
            'content': [
              {'type': 'output_text', 'text': answer},
            ],
          },
        ];
        page.server.saveFromTask(_chat, blob);
        page.web.sequence = done ? null : answer.length;
      }

      // Kept before it is sent, as Open WebUI does.
      void write(String answer) {
        keep(answer);
        socket.emitChatEvent(
          'response:completion',
          {
            'type': 'response.output_text.delta',
            'item_id': 'item-1',
            'output_index': 0,
            'content_index': 0,
            'delta': answer.substring(answer.length - 1),
            'sequence': answer.length,
          },
          conversationId: _chat,
          messageId: 'm3',
        );
      }

      String shown() =>
          page.container.read(streamingContentProvider) ?? texts(page).last;
      try {
        check(page.messages.last.isStreaming).isFalse();
        page.server.runTask(_chat, 'task-1');
        write('w');
        await Future<void>.delayed(const Duration(seconds: 1));
        check(texts(page)).deepEquals(['Robin?', 'robin', 'Wren?', 'w']);
        check(page.messages.last.isStreaming).isTrue();
        check(
          page.container
              .read(chatMessagesProvider.notifier)
              .wasAskedHere('m3'),
        ).isFalse();
        await Future<void>.delayed(const Duration(seconds: 5));
        final reads = page.web.reads;
        write('wr');
        write('wre');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        check(shown()).equals('wre');
        // Once, as the first piece says nothing of what came before it.
        check(page.web.reads).equals(reads + 1);
        keep('wren', done: true);
        page.server.endTask(_chat, 'task-1');
        socket.emitChatEvent(
          'chat:active',
          {'active': false},
          conversationId: _chat,
          messageId: 'm3',
        );
        await Future<void>.delayed(const Duration(seconds: 30));
        check(texts(page).last).equals('wren');
        check(page.messages.last.isStreaming).isFalse();
      } finally {
        await page.close();
      }
    });
  });

  for (final (what, fails) in [('fails', true), ('comes without it', false)]) {
    test('an answer of another device is asked for again where the first read '
        '$what, but not at every word', () {
      return onFakeTime(() async {
        final socket = FakeSocketInjector();
        final page = await _Page.open(
          stored: _ended,
          others: false,
          socket: socket,
        );
        void connected(bool isIt) {
          page.client.offline = !isIt;
          page.web.chatReads = isIt;
        }

        Future<void> words(int count) async {
          for (var i = 0; i < count; i++) {
            socket.emitChatEvent(
              'response:completion',
              {'type': 'response.output_text.delta', 'delta': 'w'},
              conversationId: _chat,
              messageId: 'm3',
            );
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
        }

        try {
          final before = page.client.reads;
          connected(!fails);
          await words(10);
          check(page.client.reads - before).equals(1);
          check(page.web.failedReads).equals(fails ? 1 : 0);
          check(texts(page)).deepEquals(['Robin?', 'robin']);
          page
            ..save(asked('wr'))
            ..server.runTask(_chat, 'task-1');
          connected(true);
          await words(15);
          check(texts(page).take(3)).deepEquals(['Robin?', 'robin', 'Wren?']);
          check(page.messages.last.isStreaming).isTrue();
        } finally {
          await page.close();
        }
      });
    });
  }

  // The server keeps the end before it tells of it, and its task goes on with a title.
  for (final hasEnd in [false, true]) {
    test('a read of the chat that began before the end of its answer does not have it '
        'written again: ${hasEnd ? 'with' : 'without'} that end', () {
      return onFakeTime(() async {
        final socket = FakeSocketInjector();
        final page = await _Page.open(others: false, socket: socket);
        try {
          if (hasEnd) page.save(_ended);
          page.web
            ..holdsAll = true
            ..holdRead = Completer<void>();
          // Whoever reads the chat while it is written has asked by then.
          await Future<void>.delayed(const Duration(seconds: 10));
          check(page.web.readHeld.isCompleted).isTrue();
          check(page.messages.last.isStreaming).isTrue();
          page.save(_ended);
          socket.emitChatEvent(
            'chat:completion',
            {'content': 'robin', 'done': true},
            conversationId: _chat,
            messageId: 'm1',
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
          check(page.messages.last.isStreaming).isFalse();

          final written = <bool>[];
          page.container.listen(
            chatMessagesProvider,
            (_, messages) => written.add(messages.last.isStreaming),
          );
          await page.release();
          check(written).not((it) => it.contains(true));
          check(texts(page)).deepEquals(['Robin?', 'robin']);
          check(page.messages.last.isStreaming).isFalse();
        } finally {
          await page.close();
        }
      });
    });
  }

  // The live connection can lose the end: only the chat's copy and its tasks tell of it.
  for (final tasksRead in [true, false]) {
    test('a chat counts as answering no longer than a followed answer whose end is '
        'not heard, its tasks ${tasksRead ? '' : 'not '}to be read', () {
      return onFakeTime(() async {
        final page = await _Page.open(
          others: false,
          socket: FakeSocketInjector(),
        );
        page.container.listen(activeChatsSyncProvider, (_, _) {});
        try {
          check(page.container.read(activeChatIdsProvider)).contains(_chat);
          page
            ..web.tasksRead = tasksRead
            ..save(_ended)
            ..server.endTask(_chat, 'task-1');
          await Future<void>.delayed(const Duration(minutes: 2));
          check(page.messages.last.isStreaming).isFalse();
          check(page.container.read(activeChatIdsProvider)).isEmpty();
        } finally {
          await page.close();
        }
      });
    });
  }

  test('an answer whose stream breaks off is still written at its server: the chat '
      'read again has it running', () {
    return onFakeTime(() async {
      final page = await _Page.open(
        others: false,
        socket: FakeSocketInjector(),
      );
      final container = page.container;
      try {
        check(container.read(activeChatIdsProvider)).contains(_chat);
        await dispatchChatTransport(
          ref: container,
          session: ChatCompletionSession.httpStream(
            messageId: 'm1',
            conversationId: _chat,
            byteStream: Stream<List<int>>.error(StateError('the line is gone')),
            abort: () async {},
          ),
          assistantMessageId: 'm1',
          modelId: 'model',
          modelItem: const {'id': 'model'},
          activeConversationId: _chat,
          api: container.read(apiServiceProvider)!,
          socketService: container.read(socketServiceProvider),
          workerManager: container.read(workerManagerProvider),
          webSearchEnabled: false,
          imageGenerationEnabled: false,
          isBackgroundFlow: false,
          modelUsesReasoning: false,
          toolsEnabled: false,
          isTemporary: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        check(page.messages.last.isStreaming).isFalse();

        await Future<void>.delayed(const Duration(seconds: 2));
        page.save([('Robin?', true), ('robin and', false)]);
        await page.pull();
        final stored = assembleConversation(
          (await page.db.chatsDao.getChat(_chat))!,
          await page.db.messagesDao.getForChat(_chat),
        );
        check(stored.messages.last.content).equals('robin and');
        const me = FakeOpenWebUiServer.userId;
        final shown = withAnswerServerWrites(
          container,
          _chat,
          stored.messages,
          ownerId: me,
        );
        check(shown.last.isStreaming).isTrue();
        check(
          storedReplyFacts(shown, userId: me, ownerId: me, states: const {}),
        ).equals((answering: true, stop: true));
      } finally {
        await page.close();
      }
    });
  });

  test('an answer that ends just as it is taken up is over at once', () {
    return onFakeTime(() async {
      final socket = FakeSocketInjector();
      final page = await _Page.open(
        stored: _ended,
        others: false,
        socket: socket,
      );
      try {
        void active(bool active) => socket.emitChatEvent(
          'chat:active',
          {'active': active},
          conversationId: _chat,
          messageId: 'm3',
        );
        page
          ..save(asked('wr'))
          ..server.runTask(_chat, 'task-1');
        await page.pull();
        page.container.listen(activeChatsSyncProvider, (_, _) {});
        final written = Completer<void>();
        page.container.listen(chatMessagesProvider, (_, messages) {
          if (!messages.last.isStreaming || written.isCompleted) return;
          written.complete();
          // The server is slow to say what runs from here on.
          page
            ..save(asked('wren', done: true))
            ..server.endTask(_chat, 'task-1')
            ..web.holdTasks = Completer<void>();
          active(false);
        });
        active(true);
        await written.future;
        await Future<void>.delayed(const Duration(seconds: 1));
        check(page.messages.last.isStreaming).isFalse();
        check(texts(page).last).equals('wren');
        check(page.container.read(activeChatIdsProvider)).isEmpty();
      } finally {
        page.web.holdTasks?.complete();
        await page.close();
      }
    });
  });

  for (final others in [false, true]) {
    test('opening a chat that only counts as answering ends that, unless its last '
        'answer is another person\'s: $others', () {
      return onFakeTime(() async {
        final page = await _Page.open(
          stored: others ? _wentOn : _ended,
          others: others,
          socket: FakeSocketInjector(),
        );
        try {
          final open = page.container.read(activeConversationProvider.notifier);
          final chat = page.container.read(activeConversationProvider);
          open.set(null);
          page.container.read(activeChatIdsProvider.notifier).setActive(_chat);
          open.set(chat);
          await Future<void>.delayed(const Duration(seconds: 10));
          check(page.container.read(activeChatIdsProvider).contains(_chat))
              .equals(others);
          check(page.messages.last.isStreaming).isFalse();
        } finally {
          await page.close();
        }
      });
    });
  }

  test('the end of an answer that could not be followed brings the rest', () {
    return onFakeTime(() async {
      final socket = FakeSocketInjector();
      final page = await _Page.open(
        stored: _ended,
        later: asked('wr'),
        others: false,
        socket: socket,
        tasksRead: false,
      );
      try {
        await page.pull();
        await Future<void>.delayed(const Duration(seconds: 5));
        check(texts(page).last).equals('wr');
        page
          ..save(asked('wren', done: true))
          ..server.endTask(_chat, 'task-1');
        socket.emitChatEvent(
          'chat:active',
          {'active': false},
          conversationId: _chat,
          messageId: 'm3',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        check(texts(page).last).equals('wren');
        check(page.messages.last.isStreaming).isFalse();
      } finally {
        await page.close();
      }
    });
  });

  test('an event that names no answer brings none', () {
    return onFakeTime(() async {
      final socket = FakeSocketInjector();
      final page = await _Page.open(
        stored: _ended,
        others: false,
        socket: socket,
      );
      try {
        final reads = page.web.reads + page.client.reads;
        for (final id in [null, '']) {
          for (final (type, payload) in [
            ('chat:active', {'active': false}),
            ('response:completion', {'delta': 'w'}),
          ]) {
            socket.emitChatEvent(
              type,
              payload,
              conversationId: _chat,
              messageId: id,
            );
            await Future<void>.delayed(const Duration(seconds: 5));
          }
        }
        check(page.web.reads + page.client.reads).equals(reads);
      } finally {
        await page.close();
      }
    });
  });

  // The server keeps the answer before it starts writing it.
  for (final (what, heard) in [
    ('its start is heard', true),
    ('only its end is heard', false),
  ]) {
    test('an answer read before the server began it is not left as cut off: '
        '$what', () {
      return onFakeTime(() async {
        final socket = FakeSocketInjector();
        final page = await _Page.open(
          stored: _ended,
          others: false,
          socket: socket,
        );
        void active(bool active) => socket.emitChatEvent(
          'chat:active',
          {'active': active},
          conversationId: _chat,
          messageId: 'm3',
        );
        try {
          page.save(asked(''));
          await page.pull();
          await Future<void>.delayed(const Duration(seconds: 1));
          page.server.runTask(_chat, 'task-1');
          if (heard) {
            active(true);
            await Future<void>.delayed(const Duration(seconds: 1));
            check(page.messages.last.isStreaming).isTrue();
            check(page.messages.last.error).isNull();
          }
          page
            ..save(asked('wren', done: true))
            ..server.endTask(_chat, 'task-1');
          active(false);
          await Future<void>.delayed(const Duration(seconds: 30));
          check(texts(page).last).equals('wren');
          check(page.messages.last.isStreaming).isFalse();
          check(page.messages.last.error).isNull();
        } finally {
          await page.close();
        }
      });
    });
  }

  test('an answer that nothing writes any more does not run here', () {
    return onFakeTime(() async {
      final page = await _Page.open(
        stored: _ended,
        later: asked('wr'),
        others: false,
      );
      try {
        page.server.endTask(_chat, 'task-1');
        await page.pull();
        await Future<void>.delayed(const Duration(seconds: 30));
        check(texts(page).last).equals('wr');
        check(page.messages.last.isStreaming).isFalse();
        final reads = page.web.taskReads;
        await page.pull();
        await Future<void>.delayed(const Duration(minutes: 5));
        check(page.web.taskReads).equals(reads);
      } finally {
        await page.close();
      }
    });
  });

  for (final (what, copy, done, tasksRead) in [
    ('shorter than what is shown', 'robin', true, true),
    ('empty', '', true, true),
    ('whole, its tasks not to be read', 'robin and wren', true, false),
    ('not finished, its tasks not to be read', 'robin and wren', false, false),
  ]) {
    onPage('a followed answer ends once its finished copy no longer changes: '
        '$what', (page) async {
      const shown = 'robin and wren';
      page.save([('Robin?', true), (shown, false)]);
      await Future<void>.delayed(const Duration(seconds: 10));
      check(texts(page)).deepEquals(['Robin?', shown]);
      check(page.messages.last.isStreaming).isTrue();

      page
        ..web.tasksRead = tasksRead
        ..save([('Robin?', true), (copy, done)])
        ..server.endTask(_chat, 'task-1');
      await Future<void>.delayed(const Duration(seconds: 55));
      check(page.messages.last.isStreaming).equals(!done);
      // Written elsewhere: once it has ended, the server's copy is the answer.
      check(texts(page)).deepEquals(['Robin?', copy]);
    });
  }

  for (final again in [true, false]) {
    onPage('another person\'s reply after a followed answer whose tasks can\'t '
        'be read is followed to its end${again ? ', once they can again' : ''}', (
      page,
    ) async {
      page
        ..web.tasksRead = false
        ..save([..._ended, ('Wren?', true), ('wr', false)])
        ..server.endTask(_chat, 'task-1');
      await Future<void>.delayed(const Duration(seconds: 50));
      check([
        for (final message in page.messages)
          (message.content, message.isStreaming),
      ]).deepEquals([
        ('Robin?', false),
        ('robin', false),
        ('Wren?', false),
        ('wr', true),
      ]);

      page
        ..web.tasksRead = again
        ..save(_wentOn);
      await Future<void>.delayed(const Duration(minutes: 2));
      check(texts(page)).deepEquals(all);
      check(page.messages.last.isStreaming).isFalse();
    });
  }
}
