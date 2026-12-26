import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, annotateConversationStorage;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// A captured `addChatEventHandler` registration so tests can drive the
/// global `chat:active` handler directly and assert the wildcard contract.
class _CapturedRegistration {
  _CapturedRegistration({
    required this.conversationId,
    required this.sessionId,
    required this.messageId,
    required this.requireFocus,
    required this.handler,
  });

  final String? conversationId;
  final String? sessionId;
  final String? messageId;
  final bool requireFocus;
  final SocketChatEventHandler handler;
}

/// Minimal SocketService stand-in that records the handler `ActiveChatsSync`
/// registers and lets the test deliver events to it. `onReconnect` is a
/// broadcast controller the test can pump.
class _MockSocketService implements SocketService {
  _MockSocketService({String accountId = 'test'})
    : serverConfig = ServerConfig(
        id: accountId,
        name: 'Test',
        url: 'http://localhost:0',
      );

  @override
  final ServerConfig serverConfig;

  final List<_CapturedRegistration> registrations = <_CapturedRegistration>[];
  final _reconnectController = StreamController<void>.broadcast();

  void emitReconnect() => _reconnectController.add(null);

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
    final reg = _CapturedRegistration(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
      requireFocus: requireFocus,
      handler: handler,
    );
    registrations.add(reg);
    return SocketEventSubscription(
      () => registrations.remove(reg),
      handlerId: 'test-${registrations.length}',
    );
  }

  @override
  Stream<void> get onReconnect => _reconnectController.stream;

  void disposeController() => _reconnectController.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// ApiService whose `checkActiveChats` returns a scripted set so the
/// cold-open / reconnect reconciliation path can be tested deterministically.
class _FakeApiService extends ApiService {
  _FakeApiService({String accountId = 'test'})
    : super(
        serverConfig: ServerConfig(
          id: accountId,
          name: 'Test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );

  Map<String, dynamic> permissions = const {};

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async => permissions;

  Set<String> nextActive = const <String>{};
  Set<String> nextPendingApproval = const <String>{};

  /// Holds each refresh until completed, when set.
  Completer<void>? hold;
  Object? nextError;
  int checkActiveChatsCalls = 0;

  /// Each refresh asked for, as it is.
  final asked = StreamController<void>.broadcast(sync: true);
  final checkedIds = <List<String>>[];
  final checkedWaiting = <Set<String>>[];
  List<String>? get lastCheckedIds => checkedIds.lastOrNull;

  @override
  Future<ChatActivity> checkChatActivity(
    List<String> chatIds, {
    Set<String> waiting = const {},
  }) async {
    checkActiveChatsCalls += 1;
    asked.add(null);
    checkedWaiting.add(waiting);
    checkedIds.add(chatIds);
    final answer = (active: nextActive, pendingApproval: nextPendingApproval);
    await hold?.future;
    final error = nextError;
    if (error != null) throw error;
    return answer;
  }
}

/// An Open WebUI server whose lists name only `c1`: `older` is a chat it
/// answers for by itself.
class _OlderChatServer implements HttpClientAdapter {
  var waits = true;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final (status, body) = switch (options.path) {
      '/api/v1/chats/' => (
        200,
        [
          {'id': 'c1', 'active': false, 'pending_approval': false},
        ],
      ),
      '/api/v1/chats/archived' => (200, <Object>[]),
      '/api/v1/chats/older' => (
        200,
        {
          'id': 'older',
          'chat': {
            'history': {
              'messages': {
                'm1': {
                  'id': 'm1',
                  'role': 'assistant',
                  'done': !waits,
                  'output': [
                    {
                      'type': 'function_call',
                      'call_id': 'call-1',
                      'name': 'water_plants',
                      'arguments': '{}',
                      'status': waits ? 'requires_approval' : 'completed',
                    },
                  ],
                },
              },
            },
          },
        },
      ),
      _ => (404, <String, Object>{}),
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _TestAccount extends SettledActiveAccountId {
  @override
  String? build() => 'test';
}

final _api = NotifierProvider<_Held<_FakeApiService>, _FakeApiService?>(
  _Held.new,
);
final _socket = NotifierProvider<_Held<_MockSocketService>, _MockSocketService?>(
  _Held.new,
);

class _OpenAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

class _Held<T> extends Notifier<T?> {
  @override
  T? build() => null;

  void set(T? value) => state = value;
}

/// Holds a database's reads of the chat list, its ordered ones, from [stop]
/// until [release].
class _HeldReads extends QueryInterceptor {
  Completer<void>? _hold;
  late Completer<void> _asked;

  /// Completes with the first read held.
  Future<void> stop() {
    _hold = Completer<void>();
    return (_asked = Completer<void>()).future;
  }

  void release() => _hold?.complete();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final list = statement.contains('ORDER BY');
    if (_hold case final hold? when list && !hold.isCompleted) {
      if (!_asked.isCompleted) _asked.complete();
      await hold.future;
    }
    return super.runSelect(executor, statement, args);
  }
}

/// Accounts a and b with the real chat list, each over a database of its own
/// with one chat, `a1` and `b1`.
class _Accounts {
  _Accounts._(this._databases, this._onDevice) {
    addTearDown(container.dispose);
  }

  static Future<_Accounts> open() async {
    final databases = <String, (AppDatabase, _HeldReads)>{};
    for (final account in ['a', 'b']) {
      final reads = _HeldReads();
      final db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      addTearDown(db.close);
      databases[account] = (db, reads);
    }
    final onDevice = AppDatabase(NativeDatabase.memory());
    addTearDown(onDevice.close);
    final accounts = _Accounts._(databases, onDevice);
    for (final account in databases.keys) {
      await accounts.addChat(account, '${account}1');
    }
    return accounts;
  }

  Future<void> addChat(String account, String id) => _databases[account]!
      .$1
      .chatsDao
      .upsertEnvelopeStub(id: id, title: id, createdAt: 1, updatedAt: 1);

  final Map<String, (AppDatabase, _HeldReads)> _databases;
  final AppDatabase _onDevice;

  late final container = ProviderContainer(
    overrides: [
      socketServiceProvider.overrideWith((ref) => ref.watch(_socket)),
      apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
      activeServerProvider.overrideWith((ref) => ref.watch(_api)?.serverConfig),
      appDatabaseProvider.overrideWith(
        (ref) => _databases[ref.watch(activeServerProvider).value?.id]?.$1,
      ),
      directLocalDatabaseProvider.overrideWithValue(_onDevice),
      openWebUiDatabaseAccessProvider.overrideWith(_OpenAccess.new),
      reviewerModeProvider.overrideWithValue(false),
    ],
  );

  _HeldReads readsOf(String account) => _databases[account]!.$2;

  _FakeApiService client(String account) {
    final api = _FakeApiService(accountId: account);
    container.read(_api.notifier).set(api);
    return api;
  }

  _MockSocketService connect(String account) {
    final socket = _MockSocketService(accountId: account);
    addTearDown(socket.disposeController);
    container.read(_socket.notifier).set(socket);
    return socket;
  }

  Iterable<String>? get shown =>
      container.read(conversationsProvider).value?.map((chat) => chat.id);
}

/// Conversations override returning a fixed list (avoids the DB-backed build).
class _FakeConversations extends Conversations {
  _FakeConversations(this._items);
  final List<Conversation> _items;

  @override
  String? openWebUiAccountOf(List<Conversation> rows) => 'test';

  @override
  Future<List<Conversation>> build() async => _items;
}

/// The list of whichever client is in use.
class _ListOfTheClient extends _FakeConversations {
  _ListOfTheClient() : super([_conv('c1')]);

  @override
  String? openWebUiAccountOf(List<Conversation> rows) =>
      ref.read(apiServiceProvider)?.serverConfig.id;
}

/// A list built again whenever one of what it follows changes.
class _FollowingConversations extends _FakeConversations {
  _FollowingConversations(this._follows, this._rows) : super(const []);
  final List<ProviderListenable<Object?>> _follows;
  final List<Conversation> Function() _rows;

  @override
  Future<List<Conversation>> build() async {
    _follows.forEach(ref.watch);
    await Future<void>.delayed(Duration.zero);
    return _rows();
  }
}

Conversation _conv(String id) => Conversation(
  id: id,
  title: 'Conversation $id',
  messages: const [],
  createdAt: DateTime(2024),
  updatedAt: DateTime(2024),
);

/// Builds the standard `chat:active` envelope:
/// `{chat_id, message_id, data:{type:'chat:active', data:{active}}}`.
Map<String, dynamic> _activeEnvelope({
  required String chatId,
  required bool active,
  bool chatIdAtEnvelope = true,
  bool chatIdNested = false,
  bool? pendingApproval,
}) {
  final inner = <String, dynamic>{
    'active': active,
    if (chatIdNested) 'chat_id': chatId,
    'pending_approval': ?pendingApproval,
  };
  return <String, dynamic>{
    if (chatIdAtEnvelope) 'chat_id': chatId,
    'message_id': 'm1',
    'data': <String, dynamic>{
      'type': 'chat:active',
      'data': inner,
      if (!chatIdAtEnvelope && !chatIdNested) 'chat_id': chatId,
    },
  };
}

Map<String, dynamic> _titleEnvelope({
  required String chatId,
  required Object payload,
}) => <String, dynamic>{
  'chat_id': chatId,
  'data': <String, dynamic>{'type': 'chat:title', 'data': payload},
};

ProviderContainer _makeContainer({
  required _MockSocketService socket,
  _FakeApiService? api,
  AppDatabase? database,
  List<Conversation> conversations = const <Conversation>[],
}) {
  final resolvedApi = api ?? _FakeApiService();
  final container = ProviderContainer(
    overrides: [
      socketServiceProvider.overrideWithValue(socket),
      if (database != null) appDatabaseProvider.overrideWithValue(database),
      apiServiceProvider.overrideWithValue(resolvedApi),
      conversationsProvider.overrideWith(
        () => _FakeConversations(conversations),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  test(
    'global task events persist unseen chats without a body timestamp change',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.upsertEnvelopeStub(
        id: 'c1',
        title: 'One',
        createdAt: 1,
        updatedAt: 1,
      );
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket, database: db);
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      container.read(activeConversationProvider.notifier).set(_conv('c2'));
      final tasks = [
        {'id': '1', 'content': 'Review references', 'status': 'completed'},
      ];
      // Open WebUI 0.14.0 calls the checklist to-dos.
      void emit(List<Map<String, dynamic>> value, {String name = 'tasks'}) =>
          socket.registrations.single.handler({
            'chat_id': 'c1',
            'session_id': 'another-client',
            'data': {
              'type': 'chat:message:$name',
              'data': {name: value},
            },
          }, null);
      emit(tasks, name: 'todos');
      await container.read(chatLocksProvider).runExclusive('c1', () async {});
      final row = (await db.chatsDao.getChat('c1'))!;
      expect(row.updatedAt, 1);
      expect(row.dirty, isFalse);
      expect(container.read(activeConversationProvider)!.id, 'c2');
      final reloaded = assembleConversation(row, const []);
      expect(reloaded.metadata['openwebui_tasks'], tasks);
      container.read(activeConversationProvider.notifier).set(reloaded);
      emit([]);
      expect(
        container.read(activeConversationProvider)!.metadata['openwebui_tasks'],
        isEmpty,
      );
      await container.read(chatLocksProvider).runExclusive('c1', () async {});
      expect(
        assembleConversation(
          (await db.chatsDao.getChat('c1'))!,
          const [],
        ).metadata['openwebui_tasks'],
        isEmpty,
      );
    },
  );

  group('ActiveChatsSync — waiting for approval (Open WebUI 0.13)', () {
    test('chat:active names whether the chat waits for an approval', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(
        _activeEnvelope(chatId: 'c1', active: true, pendingApproval: true),
        null,
      );
      check(container.read(pendingApprovalChatIdsProvider)).deepEquals({'c1'});
      check(container.read(activeChatIdsProvider)).contains('c1');

      // Approved: the task runs on.
      reg.handler(
        _activeEnvelope(chatId: 'c1', active: true, pendingApproval: false),
        null,
      );
      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('an event that names no approval clears it', () {
      // Older servers, and temporary chats, never name one.
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(
        _activeEnvelope(chatId: 'c1', active: true, pendingApproval: true),
        null,
      );
      reg.handler(_activeEnvelope(chatId: 'c1', active: false), null);

      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('a refresh read before an event does not undo it', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()
        ..nextActive = {'c1'}
        ..hold = Completer<void>();
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);
      check(api.checkActiveChatsCalls).equals(1);

      // The chat pauses for an approval while the list is being read.
      socket.registrations.single.handler(
        _activeEnvelope(chatId: 'c1', active: true, pendingApproval: true),
        null,
      );
      api.hold!.complete();
      await Future<void>.delayed(Duration.zero);

      check(container.read(pendingApprovalChatIdsProvider)).deepEquals({'c1'});
    });

    test('a refresh read before an approval does not bring the marker back', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()
        ..nextActive = {'c1'}
        ..nextPendingApproval = {'c1'}
        ..hold = Completer<void>();
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);
      check(api.checkActiveChatsCalls).equals(1);

      // The list was read while the chat waited; it is approved before the
      // refresh lands.
      socket.registrations.single.handler(
        _activeEnvelope(chatId: 'c1', active: true, pendingApproval: false),
        null,
      );
      api.hold!.complete();
      await Future<void>.delayed(Duration.zero);

      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('a refresh read before chats started or ended does not undo it', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()
        ..nextActive = {'c1'}
        ..hold = Completer<void>();
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);
      check(api.checkActiveChatsCalls).equals(1);

      // While the list is read, c1's last task ends and c2 starts one.
      final reg = socket.registrations.single;
      reg.handler(_activeEnvelope(chatId: 'c1', active: true), null);
      reg.handler(_activeEnvelope(chatId: 'c1', active: false), null);
      reg.handler(_activeEnvelope(chatId: 'c2', active: true), null);
      api.hold!.complete();
      await Future<void>.delayed(Duration.zero);

      check(container.read(activeChatIdsProvider)).deepEquals({'c2'});
    });

    test('a refresh replaces the set from the chat list', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()
        ..nextActive = {'c1', 'c2'}
        ..nextPendingApproval = {'c2'};
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );

      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(container.read(pendingApprovalChatIdsProvider)).deepEquals({'c2'});
    });
  });

  group('ActiveChatsSync — chat:active envelope parsing', () {
    test('active:true adds and active:false removes the chat id', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);

      // Materialize the keepAlive sync provider so it binds the socket.
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(_activeEnvelope(chatId: 'c1', active: true), null);
      check(container.read(activeChatIdsProvider)).contains('c1');

      reg.handler(_activeEnvelope(chatId: 'c1', active: false), null);
      check(container.read(activeChatIdsProvider)).not((s) => s.contains('c1'));
    });

    test('chat_id nested under data resolves (envelope-level absent)', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(
        _activeEnvelope(chatId: 'c2', active: true, chatIdAtEnvelope: false),
        null,
      );
      check(container.read(activeChatIdsProvider)).contains('c2');
    });

    test('chat_id nested under data.data resolves', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(
        _activeEnvelope(
          chatId: 'c3',
          active: true,
          chatIdAtEnvelope: false,
          chatIdNested: true,
        ),
        null,
      );
      check(container.read(activeChatIdsProvider)).contains('c3');
    });

    test('non chat:active envelopes leave the set unchanged', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      // Seed an active chat, then deliver unrelated types.
      reg.handler(_activeEnvelope(chatId: 'c1', active: true), null);

      reg.handler(<String, dynamic>{
        'chat_id': 'c1',
        'data': {
          'type': 'chat:completion',
          'data': {'content': 'hi'},
        },
      }, null);
      reg.handler(<String, dynamic>{
        'chat_id': 'cX',
        'data': {'type': 'chat:list', 'data': <String, dynamic>{}},
      }, null);

      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});
    });

    test('missing/non-bool active is ignored', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;

      reg.handler(<String, dynamic>{
        'chat_id': 'c1',
        'data': {
          'type': 'chat:active',
          'data': {'active': 'yes'},
        },
      }, null);
      check(container.read(activeChatIdsProvider)).isEmpty();
    });
  });

  group('ActiveChatsSync — wildcard delivery contract', () {
    test('registers an unscoped requireFocus:false handler', () {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(socket: socket);
      container.read(activeChatsSyncProvider);

      final reg = socket.registrations.single;
      // All-null selectors + requireFocus:false => SocketService._shouldDeliver
      // short-circuits to deliver-always (cross-chat / other-device events).
      check(reg.requireFocus).isFalse();
      check(reg.conversationId).isNull();
      check(reg.sessionId).isNull();
      check(reg.messageId).isNull();
    });

    test(
      'delivers a chat:active for a background chat while another is focused',
      () {
        final socket = _MockSocketService();
        addTearDown(socket.disposeController);
        final container = _makeContainer(socket: socket);
        container.read(activeChatsSyncProvider);
        final reg = socket.registrations.single;

        // A different chat ("focused-chat") would be the foreground; the
        // wildcard handler must still light up "background-chat".
        reg.handler(
          _activeEnvelope(chatId: 'background-chat', active: true),
          null,
        );
        check(container.read(activeChatIdsProvider))
            .contains('background-chat');
      },
    );

    test('persists generated titles delivered by the global handler', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(
        socket: socket,
        conversations: [_conv('c1')],
      );
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      container.read(activeConversationProvider.notifier).set(_conv('c1'));

      socket.registrations.single.handler(
        _titleEnvelope(chatId: 'c1', payload: 'Generated title'),
        null,
      );

      check(container.read(conversationsProvider).requireValue.single.title)
          .equals('Generated title');
      check(container.read(activeConversationProvider)?.title)
          .equals('Generated title');
      check(container.read(activeChatIdsProvider)).isEmpty();
    });

    test('persists a Map-shaped generated title payload', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = _makeContainer(
        socket: socket,
        conversations: [_conv('c1')],
      );
      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);

      socket.registrations.single.handler(
        _titleEnvelope(
          chatId: 'c1',
          payload: <String, dynamic>{'title': 'Mapped title'},
        ),
        null,
      );

      check(container.read(conversationsProvider).requireValue.single.title)
          .equals('Mapped title');
    });
  });

  group('ActiveChatsSync — reconciliation fallback', () {
    test('cold-open refresh replaces the set from checkActiveChats', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()..nextActive = {'c2'};
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );

      container.read(activeChatsSyncProvider);
      // Resolve the conversations list so the cold-open listener fires.
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(api.checkActiveChatsCalls).equals(1);
      check(container.read(activeChatIdsProvider)).deepEquals({'c2'});
    });

    test(
      'reconnect triggers a fresh checkActiveChats reconciliation',
      () async {
        final socket = _MockSocketService();
        addTearDown(socket.disposeController);
        final api = _FakeApiService();
        final container = _makeContainer(
          socket: socket,
          api: api,
          conversations: [_conv('c1')],
        );

        container.read(activeChatsSyncProvider);
        await container.read(conversationsProvider.future);
        await Future<void>.delayed(Duration.zero);
        final coldOpenCalls = api.checkActiveChatsCalls;

        api.nextActive = {'c1'};
        socket.emitReconnect();
        await Future<void>.delayed(Duration.zero);

        check(api.checkActiveChatsCalls).equals(coldOpenCalls + 1);
        check(container.read(activeChatIdsProvider)).deepEquals({'c1'});
      },
    );

    test('access changed by an administrator is read again, as is what a lost '
        'connection can have missed', () => onFakeTime(() async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService();
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: const [],
      );
      container.read(activeChatsSyncProvider);
      await container.read(userPermissionsProvider.future);

      api.permissions = const {
        'chat': {'call': false},
      };
      socket.registrations.single.handler(const {
        'data': {'type': 'access:updated'},
      }, null);
      await pumpEventQueue();
      check(container.read(userPermissionsProvider).value)
          .isNotNull()
          .deepEquals(api.permissions);

      api.permissions = const {};
      socket.emitReconnect();
      await pumpEventQueue();
      check(container.read(userPermissionsProvider).value).isNotNull().isEmpty();
    }));

    test('another way to the same account asks for its chats again, and '
        'another account is not asked about them', () async {
      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWith((ref) => ref.watch(_socket)),
          apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
          conversationsProvider.overrideWith(
            () => _FakeConversations([_conv('c1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      _MockSocketService connect(_FakeApiService api) {
        final socket = _MockSocketService();
        addTearDown(socket.disposeController);
        container.read(_api.notifier).set(api);
        container.read(_socket.notifier).set(socket);
        return socket;
      }

      connect(_FakeApiService()..nextActive = {'c1'});
      // Held, as the app and conduitd do.
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();
      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});

      // The client changes first, and its socket a moment later.
      // What was asked before the socket came is not taken.
      final other = _FakeApiService()
        ..nextActive = {'c1'}
        ..hold = Completer<void>();
      container.read(_api.notifier).set(null);
      await pumpEventQueue();
      check(container.read(activeChatIdsProvider)).isEmpty();
      container.read(_api.notifier).set(other);
      await pumpEventQueue();
      connect(other);
      await pumpEventQueue();
      other.hold!.complete();
      await pumpEventQueue();
      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});

      final someoneElse = _FakeApiService(accountId: 'other');
      final theirSocket = _MockSocketService(accountId: 'other');
      addTearDown(theirSocket.disposeController);
      container.read(_api.notifier).set(someoneElse);
      container.read(_socket.notifier).set(theirSocket);
      await pumpEventQueue();
      check(theirSocket.registrations).isNotEmpty();
      check(someoneElse.checkActiveChatsCalls).equals(0);
      check(container.read(activeChatIdsProvider)).isEmpty();
    });

    test('the prompt of a chat outside the list stays over a reconnect, and '
        'ends with the first one after it was answered elsewhere', () async {
      final server = _OlderChatServer();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );
      api.dio.interceptors.clear();
      api.dio.httpClientAdapter = server;
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(socket),
          apiServiceProvider.overrideWithValue(api),
          settledActiveAccountIdProvider.overrideWith(_TestAccount.new),
          conversationsProvider.overrideWith(
            () => _FakeConversations([_conv('c1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final approvals = container.read(pendingApprovalChatIdsProvider.notifier);
      final changes = <WaitingPromptChange>[];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      container.listen(openWebUiWaitingPromptsProvider, (_, _) {});
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue(times: 200);
      check(approvals.loaded).isTrue();

      socket.registrations.single.handler(
        _activeEnvelope(chatId: 'older', active: true, pendingApproval: true),
        null,
      );
      final opened = changes.single as WaitingPromptOpened;
      check(opened.chatId).equals('older');

      socket.emitReconnect();
      await pumpEventQueue(times: 200);
      check(changes).length.equals(1);
      check(container.read(pendingApprovalChatIdsProvider))
          .deepEquals({'older'});

      server.waits = false;
      socket.emitReconnect();
      await pumpEventQueue(times: 200);
      check(changes.last)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(opened.key);
      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('a chat that waits is asked about with no chat listed', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService();
      final container = _makeContainer(socket: socket, api: api);
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();
      check(api.checkActiveChatsCalls).equals(0);

      socket.registrations.single.handler(
        _activeEnvelope(chatId: 'older', active: true, pendingApproval: true),
        null,
      );
      socket.emitReconnect();
      await pumpEventQueue();
      check(api.checkedIds).deepEquals([[]]);
      check(api.checkedWaiting.single).deepEquals({'older'});
      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('a chat that waits outside the list is asked about, also after a new '
        'client of its account, until the server says it no longer waits, and '
        'never of another account', () async {
      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWith((ref) => ref.watch(_socket)),
          apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
          conversationsProvider.overrideWith(
            () => _FakeConversations([_conv('c1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      _MockSocketService connect(_FakeApiService api) {
        final socket = _MockSocketService(accountId: api.serverConfig.id);
        addTearDown(socket.disposeController);
        container.read(_api.notifier).set(api);
        container.read(_socket.notifier).set(socket);
        return socket;
      }

      final first = _FakeApiService()..nextPendingApproval = {'older'};
      final socket = connect(first);
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();
      check(first.checkedWaiting.last).isEmpty();
      check(container.read(pendingApprovalChatIdsProvider))
          .deepEquals({'older'});

      socket.emitReconnect();
      await pumpEventQueue();
      check(first.checkedWaiting.last).deepEquals({'older'});

      // Signed in again, with no client in between; the first question fails.
      container.read(_api.notifier).set(null);
      await pumpEventQueue();
      final second = _FakeApiService()..nextError = StateError('offline');
      final again = connect(second);
      await pumpEventQueue();
      check(second.checkedWaiting.last).deepEquals({'older'});
      second.nextError = null;
      again.emitReconnect();
      await pumpEventQueue();
      check(second.checkedWaiting.last).deepEquals({'older'});
      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
      again.emitReconnect();
      await pumpEventQueue();
      check(second.checkedWaiting.last).isEmpty();

      // One an event says is answered after a clear is not asked about.
      again.registrations.single.handler(
        _activeEnvelope(chatId: 'x', active: true, pendingApproval: true),
        null,
      );
      again.registrations.single.handler(
        _activeEnvelope(chatId: 'y', active: true, pendingApproval: true),
        null,
      );
      final third = _FakeApiService()..hold = Completer<void>();
      final last = connect(third);
      await pumpEventQueue();
      check(third.checkedWaiting.last).deepEquals({'x', 'y'});
      last.registrations.single.handler(
        _activeEnvelope(chatId: 'x', active: false, pendingApproval: false),
        null,
      );
      last.emitReconnect();
      await pumpEventQueue();
      check(third.checkedWaiting.last).deepEquals({'y'});

      connect(_FakeApiService(accountId: 'other'));
      await pumpEventQueue();
      check(container.read(pendingApprovalChatIdsProvider.notifier).unanswered)
          .isEmpty();
    });

    for (final another in [false, true]) {
      test('what the socket says right after a new '
          '${another ? 'account' : 'session'} stays when the last one\'s marks '
          'go', () async {
        final session = NotifierProvider<_Held<int>, int?>(_Held.new);
        final accounts = ['test', another ? 'other' : 'test'];
        final sockets = [
          for (final id in accounts) _MockSocketService(accountId: id),
        ];
        for (final socket in sockets) {
          addTearDown(socket.disposeController);
        }
        // The server's answer, which would bring the marks back, never comes.
        final apis = [
          for (final id in accounts)
            _FakeApiService(accountId: id)..hold = Completer<void>(),
        ];
        // The client stays with the session of the same account.
        int place(int? session) => another ? session ?? 0 : 0;
        final container = ProviderContainer(
          overrides: [
            openWebUiAuthSessionEpochProvider.overrideWith((ref) {
              ref.watch(session);
              return Object();
            }),
            apiServiceProvider.overrideWith(
              (ref) => apis[place(ref.watch(session))],
            ),
            socketServiceProvider.overrideWith(
              (ref) => sockets[place(ref.watch(session))],
            ),
            conversationsProvider.overrideWith(
              () => _FakeConversations([_conv('c1')]),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(activeChatsSyncProvider, (_, _) {});
        await container.read(conversationsProvider.future);
        void says(int session, String chatId) =>
            sockets[place(session)].registrations.single.handler(
              _activeEnvelope(
                chatId: chatId,
                active: true,
                pendingApproval: true,
              ),
              null,
            );
        says(0, 'before');
        final answered = <String>[];
        final waiting = container.read(pendingApprovalChatIdsProvider.notifier);
        final heard = waiting.answered.listen(answered.add);
        addTearDown(heard.cancel);

        // Read at once, the new session is there before the refresh that the
        // marks of the last one wait for.
        container.read(session.notifier).set(1);
        container
          ..read(openWebUiAuthSessionEpochProvider)
          ..read(apiServiceProvider)
          ..read(socketServiceProvider);
        says(1, 'since');
        check(container.read(activeChatIdsProvider))
            .deepEquals({'before', 'since'});
        await container.pump();
        check(container.read(activeChatIdsProvider)).deepEquals({'since'});
        check(container.read(pendingApprovalChatIdsProvider))
            .deepEquals({'since'});
        // Another account's are forgotten, with their alerts; the same one's
        // may still wait.
        check(waiting.unanswered)
            .deepEquals(another ? {'since'} : {'since', 'before'});
        check(answered).deepEquals(another ? ['before'] : const <String>[]);
      });
    }

    test('a reconnect right after a new account asks about none of the last '
        'one\'s chats, and its answer stays', () async {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
          socketServiceProvider.overrideWith((ref) => ref.watch(_socket)),
          conversationsProvider.overrideWith(_ListOfTheClient.new),
        ],
      );
      addTearDown(container.dispose);
      _MockSocketService connect(_FakeApiService client) {
        final over = _MockSocketService(accountId: client.serverConfig.id);
        addTearDown(over.disposeController);
        container.read(_api.notifier).set(client);
        container.read(_socket.notifier).set(over);
        return over;
      }

      final first = connect(_FakeApiService()..hold = Completer<void>());
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      first.registrations.single.handler(
        _activeEnvelope(chatId: 'before', active: true, pendingApproval: true),
        null,
      );

      final next = _FakeApiService(accountId: 'other')
        ..nextActive = {'c1'}
        ..nextPendingApproval = {'c1'};
      final asked = next.asked.stream.first;
      final over = connect(next);
      // Read before the refresh that the last one's marks wait for.
      container
        ..read(apiServiceProvider)
        ..read(socketServiceProvider);
      check(container.read(activeChatIdsProvider)).deepEquals({'before'});
      over.emitReconnect();
      await asked;
      await container.pump();
      check(next.checkedWaiting).deepEquals([<String>{}]);
      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});
      check(container.read(pendingApprovalChatIdsProvider)).deepEquals({'c1'});
    });

    for (final due in ['nothing', 'the socket', 'the list']) {
      test('a new session reaches the socket and the list in one refresh, '
          '$due being due for a new value already', () async {
        final session = NotifierProvider<_Held<int>, int?>(_Held.new);
        final other = NotifierProvider<_Held<int>, int?>(_Held.new);
        final sockets = [for (var i = 0; i < 4; i++) _MockSocketService()];
        final apis = [for (var i = 0; i < 4; i++) _FakeApiService()];
        for (final socket in sockets) {
          addTearDown(socket.disposeController);
        }
        // As the app's: the socket and the list follow the session's epoch
        // through what stands between them.
        final manager = Provider<_MockSocketService>((ref) {
          ref.watch(openWebUiAuthSessionEpochProvider);
          return sockets[ref.read(session) ?? 0];
        });
        final repository = Provider<Object>((ref) {
          ref.watch(openWebUiAuthSessionEpochProvider);
          return Object();
        });
        late final ProviderContainer container;
        container = ProviderContainer(
          overrides: [
            openWebUiAuthSessionEpochProvider.overrideWith((ref) {
              ref.watch(session);
              return Object();
            }),
            apiServiceProvider.overrideWith(
              (ref) => apis[ref.watch(session) ?? 0],
            ),
            socketServiceProvider.overrideWith((ref) {
              if (due == 'the socket') ref.watch(other);
              return ref.watch(manager);
            }),
            conversationsProvider.overrideWith(
              () => _FollowingConversations([
                repository,
                if (due == 'the list') other,
              ], () => [_conv('c${container.read(session) ?? 0}')]),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(activeChatsSyncProvider, (_, _) {});
        await pumpEventQueue();
        check(sockets[0].registrations).length.equals(1);

        // Built again, what follows the epoch hears of it after the sync.
        for (var next = 1; next < 4; next++) {
          container.read(other.notifier).set(next);
          container.read(session.notifier).set(next);
          await pumpEventQueue();
          check(sockets[next - 1].registrations).isEmpty();
          check(sockets[next].registrations).length.equals(1);
          // The new list's chats alone: the old one's say nothing of them.
          check(apis[next].checkedIds).isNotEmpty();
          check(apis[next].checkedIds.expand((ids) => ids).toSet())
              .deepEquals({'c$next'});
        }
      });
    }

    test('the server is not asked about Direct and LibreChat chats', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService();
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [
          annotateConversationStorage(
            _conv('direct'),
            ChatStorageKind.directLocal,
          ),
          annotateConversationStorage(_conv('libre'), ChatStorageKind.libreChat),
          annotateConversationStorage(_conv('c1'), ChatStorageKind.openWebUi),
        ],
      );

      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();

      check(api.lastCheckedIds).isNotNull().deepEquals(['c1']);
    });

    for (final written in [false, true]) {
      test('after an account switch the list still showing the last account '
          '${written ? 'and changed meanwhile ' : ''}is not asked about, and '
          'the new one is', () async {
        final accounts = await _Accounts.open();
        final container = accounts.container;
        final a = accounts.client('a');
        accounts.connect('a');
        container.listen(activeChatsSyncProvider, (_, _) {});
        await pumpEventQueue(times: 100);
        check(a.lastCheckedIds).isNotNull().deepEquals(['a1']);

        final reading = accounts.readsOf('b').stop();
        final b = accounts.client('b');
        // As the reset for the new account does.
        container.invalidate(conversationsProvider);
        container.read(conversationsProvider);
        await reading;
        // The new account's list is on its way, and the rows are the last
        // one's.
        if (written) {
          container.read(conversationsProvider.notifier).showTitle('a1', 'New');
        }
        check(accounts.shown).isNotNull().deepEquals(['a1']);
        accounts.connect('b');
        await pumpEventQueue(times: 100);
        check(b.checkedIds).isEmpty();

        accounts.readsOf('b').release();
        await pumpEventQueue(times: 100);
        check(accounts.shown).isNotNull().deepEquals(['b1']);
        check(b.checkedIds).deepEquals([
          ['b1'],
        ]);
      });
    }

    for (final reset in [true, false]) {
      test('a reconnect while the list loads again '
          '${reset ? 'after a reset' : 'for more rows'} asks again', () async {
        final accounts = await _Accounts.open();
        final container = accounts.container;
        final api = accounts.client('a');
        final socket = accounts.connect('a');
        container.listen(activeChatsSyncProvider, (_, _) {});
        await pumpEventQueue(times: 100);
        check(api.checkActiveChatsCalls).equals(1);

        api.nextActive = {'a1', 'a2'};
        final reading = accounts.readsOf('a').stop();
        if (reset) {
          container.invalidate(conversationsProvider);
        } else {
          unawaited(
            container
                .read(conversationsProvider.notifier)
                .setArchivedChatsVisible(true),
          );
        }
        container.read(conversationsProvider);
        await reading;
        check(container.read(conversationsProvider).isLoading).isTrue();
        await accounts.addChat('a', 'a2');
        socket.emitReconnect();
        await pumpEventQueue(times: 100);

        accounts.readsOf('a').release();
        await pumpEventQueue(times: 100);
        check(container.read(conversationsProvider).isLoading).isFalse();
        check(accounts.shown).isNotNull().unorderedEquals(['a1', 'a2']);
        check(api.checkActiveChatsCalls).equals(2);
        // The new list's chats, not those it replaced.
        check(api.lastCheckedIds).isNotNull().unorderedEquals(['a1', 'a2']);
      });
    }

    test('a refresh that failed is asked again with the next list, once', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()
        ..nextActive = {'c1'}
        ..nextError = StateError('offline');
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1')],
      );
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();
      check(api.checkActiveChatsCalls).equals(1);

      api.nextError = null;
      final list = container.read(conversationsProvider.notifier);
      // A list that comes while the question is out asks nothing more.
      api.hold = Completer<void>();
      list.showTitle('c1', 'One');
      await pumpEventQueue();
      list.showTitle('c1', 'Two');
      await pumpEventQueue();
      check(api.checkActiveChatsCalls).equals(2);
      api.hold!.complete();
      await pumpEventQueue();
      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});

      list.showTitle('c1', 'Three');
      await pumpEventQueue();
      check(api.checkActiveChatsCalls).equals(2);
    });

    test('an older answer that comes last does not undo the newer one', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final older = Completer<void>();
      final api = _FakeApiService()
        ..nextActive = {'c1'}
        ..nextPendingApproval = {'c1'}
        ..hold = older;
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1'), _conv('c2')],
      );
      container.listen(activeChatsSyncProvider, (_, _) {});
      await container.read(conversationsProvider.future);
      await pumpEventQueue();

      api
        ..nextActive = {'c2'}
        ..nextPendingApproval = const {}
        ..hold = null;
      socket.emitReconnect();
      await pumpEventQueue();
      check(api.checkActiveChatsCalls).equals(2);
      check(container.read(activeChatIdsProvider)).deepEquals({'c2'});

      older.complete();
      await pumpEventQueue();
      check(container.read(activeChatIdsProvider)).deepEquals({'c2'});
      check(container.read(pendingApprovalChatIdsProvider)).isEmpty();
    });

    test('transient reconciliation failure preserves active state', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _FakeApiService()..nextError = StateError('offline');
      final container = _makeContainer(
        socket: socket,
        api: api,
        conversations: [_conv('c1')],
      );
      container.read(activeChatIdsProvider.notifier).setActive('c1');

      container.read(activeChatsSyncProvider);
      await container.read(conversationsProvider.future);
      await Future<void>.delayed(Duration.zero);

      check(api.checkActiveChatsCalls).equals(1);
      check(container.read(activeChatIdsProvider)).deepEquals({'c1'});
    });
  });

  group('ActiveChatsSync — logout / socket teardown', () {
    test('clears the set when the bound socket becomes null', () async {
      final socket = _MockSocketService();
      final api = _FakeApiService();
      addTearDown(socket.disposeController);

      final container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(socket),
          apiServiceProvider.overrideWithValue(api),
          conversationsProvider.overrideWith(
            () => _FakeConversations(const []),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(activeChatsSyncProvider);
      final reg = socket.registrations.single;
      reg.handler(_activeEnvelope(chatId: 'c1', active: true), null);
      check(container.read(activeChatIdsProvider)).contains('c1');

      // Simulate logout: socketServiceProvider transitions to null. The
      // `ref.listen<SocketService?>` inside ActiveChatsSync re-binds, and
      // _bindSocket(null) clears the set so no stale spinner survives.
      container.updateOverrides([
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        conversationsProvider.overrideWith(() => _FakeConversations(const [])),
      ]);
      // Once the refresh it is told in is over.
      await container.pump();

      check(container.read(activeChatIdsProvider)).isEmpty();
      // A queued callback from the disposed authenticated socket must not be
      // able to repopulate state after logout.
      reg.handler(_activeEnvelope(chatId: 'late-a', active: true), null);
      check(container.read(activeChatIdsProvider)).isEmpty();
    });
  });
}
