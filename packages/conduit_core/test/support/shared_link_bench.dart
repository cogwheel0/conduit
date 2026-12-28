import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory;
import 'dart:typed_data';

import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const sharedLinkHome = 'https://home.example.invalid';
const sharedLinkWork = 'https://work.example.invalid/webui';
const sharedLinkModel = Model(id: 'finch', name: 'Finch');

const _riley = User(
  id: 'riley',
  username: 'riley',
  email: 'riley@example.invalid',
  name: 'Riley',
  role: 'user',
);

/// Answers shared chats from [shares], and keeps every address asked.
class SharedLinkServer implements HttpClientAdapter {
  final asked = <String>[];
  ({int status, Object? body})? share;

  /// What the account's pinned chats are answered with, which only a session
  /// that counts gets.
  ({int status, Object? body}) pinned = (status: 200, body: const <Object>[]);
  Completer<void>? held;

  /// The end of the only addresses that wait for [held]; all of them without.
  String heldAt = '';
  bool unreachable = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.method} ${options.uri}');
    if (options.uri.path.endsWith(heldAt)) await held?.future;
    if (unreachable) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }
    final answer = options.uri.path.endsWith('/chats/pinned')
        ? pinned
        : share ?? (status: 404, body: {'detail': 'Not Found'});
    return ResponseBody.fromString(
      jsonEncode(answer.body),
      answer.status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Keeps what is sent, and the chats followed.
class RecordingSocket extends SocketService {
  RecordingSocket(ServerConfig config) : super(serverConfig: config);

  final sent = <Object?>[];
  final followed = <String?>[];

  @override
  void emit(String event, dynamic data) => sent.add(data);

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
    followed.add(conversationId);
    return super.addChatEventHandler(
      conversationId: conversationId,
      handler: handler,
    );
  }
}

final _socketInUse = NotifierProvider<_SocketInUse, SocketService?>(
  _SocketInUse.new,
);

class _SocketInUse extends Notifier<SocketService?> {
  @override
  SocketService? build() => null;

  void use(SocketService socket) => state = socket;
}

class _MemoryDatabaseOpener implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}

class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

class _Selected extends SelectedModel {
  @override
  Model? build() => sharedLinkModel;
}

OpenWebUiAccountEntry _account(String id, String url, {bool active = false}) {
  final server = OpenWebUiServer(
    id: 'server-$id',
    name: id,
    endpoints: [OpenWebUiEndpoint(id: id, url: url)],
  );
  return OpenWebUiAccountEntry(
    account: OpenWebUiAccount(id: id, serverId: server.id),
    server: server,
    summary: const OpenWebUiAccountSummary(),
    isActive: active,
    hasSession: true,
  );
}

/// A share as Open WebUI 0.14.3 answers it, of a chat [owner] wrote.
Map<String, dynamic> sharedChat({
  String owner = 'avery',
  bool write = false,
  String id = 'share-1',
}) => {
  'id': id,
  'user_id': owner,
  'title': 'Kite repairs',
  'share_id': 'share-1',
  'created_at': 1000,
  'updated_at': 1000,
  'folder_id': 'garden',
  'pinned': true,
  'write_access': write,
  'chat': {
    'title': 'Kite repairs',
    'models': ['terminal:shed:agent'],
    'history': {
      'currentId': 'a1',
      'messages': {
        'q1': {
          'id': 'q1',
          'parentId': null,
          'childrenIds': ['a1'],
          'role': 'user',
          'content': 'How do I mend a spar?',
          'timestamp': 1001,
          'user_id': owner,
          'user': {'id': owner, 'name': owner == 'riley' ? 'Riley' : 'Avery'},
        },
        'a1': {
          'id': 'a1',
          'parentId': 'q1',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'Splint it.',
          'model': 'finch',
          'timestamp': 1002,
        },
      },
    },
  },
};

final sharedLink = parseSharedChatLink('$sharedLinkHome/s/share-1')!;

/// Riley, signed in to [sharedLinkHome] with a second account on
/// [sharedLinkWork], against [server].
final class SharedLinkBench {
  SharedLinkBench._(this.db, this.socket, this.container);

  /// With [serverRead], which server is in use is read only once it completes,
  /// and there is no client before that, as right after a sign-in.
  static Future<SharedLinkBench> start({
    PrimaryAccountKind inCharge = PrimaryAccountKind.openWebUi,
    Future<void>? serverRead,
  }) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const config = ServerConfig(id: 'home', name: 'Home', url: sharedLinkHome);
    final api = ApiService(serverConfig: config, workerManager: WorkerManager())
      ..updateAuthToken('synthetic');
    final server = SharedLinkServer()
      ..share = (status: 200, body: sharedChat());
    api.dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final socket = RecordingSocket(config);
    addTearDown(socket.dispose);
    final container = ProviderContainer(
      overrides: [
        isOnlineProvider.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('synthetic'),
        currentUserProvider2.overrideWithValue(_riley),
        openWebUiAuthSessionEpochProvider.overrideWith((_) => Object()),
        activeServerProvider.overrideWith((_) async {
          await serverRead;
          return config;
        }),
        apiServiceProvider.overrideWith(
          (ref) => ref.watch(activeServerProvider).value == null ? null : api,
        ),
        socketServiceProvider.overrideWith((ref) => ref.watch(_socketInUse)),
        primaryAccountKindProvider.overrideWithValue(inCharge),
        openWebUiChatActionAllowedProvider('export')
            .overrideWith((_) async => true),
        openWebUiChatImportAllowedProvider.overrideWith((_) async => true),
        appDatabaseProvider.overrideWithValue(db),
        databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        selectedModelProvider.overrideWith(_Selected.new),
        openWebUiAccountsProvider.overrideWith(
          (_) async => [
            _account('home', sharedLinkHome, active: true),
            _account('work', sharedLinkWork),
          ],
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(_socketInUse.notifier).use(socket);
    if (serverRead == null) await container.read(activeServerProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set('home');
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    container.listen(chatMessagesProvider, (_, _) {});
    return SharedLinkBench._(db, socket, container)..server = server;
  }

  late final SharedLinkServer server;
  final AppDatabase db;
  final RecordingSocket socket;
  final ProviderContainer container;

  Conversation? get shown => container.read(activeConversationProvider);

  /// Connects anew, as after a change of the connection's settings: the same
  /// account, over another socket.
  RecordingSocket reconnect() {
    final next = RecordingSocket(socket.serverConfig);
    addTearDown(next.dispose);
    container.read(_socketInUse.notifier).use(next);
    return next;
  }

  /// What was asked about a chat; opening one also reads the account's rights.
  Iterable<String> get askedOfChats =>
      server.asked.where((url) => !url.endsWith('/users/permissions'));

  /// All that is stored: rows of any chat, and what waits to be sent.
  Future<int> stored() async =>
      (await db.select(db.chats).get()).length +
      (await db.select(db.messages).get()).length +
      (await db.select(db.outboxOps).get()).length;
}
