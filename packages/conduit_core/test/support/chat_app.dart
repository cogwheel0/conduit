import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

const model1 = Model(id: 'model-1', name: 'Model 1');
const model2 = Model(id: 'model-2', name: 'Model 2');
const model3 = Model(id: 'model-3', name: 'Model 3');

/// The questions of a chat on the way to its [end], first to last: those of one
/// second are in no order of their own on the server.
List<String> questionsTo(
  Object? end,
  Map<Object?, ({Object? parent, String? role, String content})> messages,
) {
  final questions = <String>[];
  for (
    var message = messages[end];
    message != null;
    message = messages[message.parent]
  ) {
    if (message.role == 'user') questions.insert(0, message.content);
  }
  return questions;
}

/// The questions stored of chat [chatId], in the order the chat shows them.
Future<List<MessageRow>> questionRows(AppDatabase db, String chatId) async {
  final rows = await db.messagesDao.getForChat(chatId);
  final shown = questionsTo(
    (await db.chatsDao.getChat(chatId))?.currentMessageId,
    {
      for (final row in rows)
        row.id: (parent: row.parentId, role: row.role, content: row.content),
    },
  );
  return rows.where((row) => row.role == 'user').toList()..sort(
    (a, b) => shown.indexOf(a.content).compareTo(shown.indexOf(b.content)),
  );
}

class ChatModels extends Models {
  @override
  Future<List<Model>> build() async => const [model1, model2, model3];
}

/// Every request made outside the sync client. It reaches nothing, or only the
/// account's settings with [settings], or, with a [server], one that answers
/// every question at once.
class ChatWeb implements HttpClientAdapter {
  final asked = <String>[];

  /// With [holdsFiles], a file that goes out gets no answer. [filesSent] are
  /// their names.
  bool holdsFiles = false;
  final filesSent = <String?>[];

  /// Done once the next one has gone out.
  Completer<void> fileSent = Completer<void>();
  FakeOpenWebUiServer? server;
  bool settings = false;

  /// Holds back the account's settings, which a request is made with, while
  /// set; [settingsAsked] says they were asked for.
  Completer<void>? holdSettings;
  final settingsAsked = Completer<void>();

  /// The chat each answer was asked for in.
  final answersAskedIn = <Object?>[];

  /// The question each answer was asked for with.
  final questionsSent = <Object?>[];

  /// What each answer asked the server to do beside it.
  final tasksAsked = <Object?>[];

  /// The features each answer was asked for with.
  final featuresSent = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    if (options.data case final FormData form when holdsFiles) {
      filesSent.add(form.files.single.value.filename);
      if (!fileSent.isCompleted) fileSent.complete();
      await cancelFuture;
    }
    if (holdSettings case final hold?
        when options.path == '/api/v1/users/user/settings') {
      if (!settingsAsked.isCompleted) settingsAsked.complete();
      await hold.future;
    }
    if (server case final server?) return _answer(server, options);
    if (settings && options.path == '/api/v1/users/user/settings') {
      return _json(const <String, Object?>{'ui': <String, Object?>{}});
    }
    if (options.path == '/api/chat/completions') {
      answersAskedIn.add((options.data as Map)['chat_id']);
    }
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'offline',
    );
  }

  ResponseBody _answer(FakeOpenWebUiServer server, RequestOptions options) {
    Object? body = const <String, Object?>{'ui': <String, Object?>{}};
    if (options.path == '/api/chat/completions') {
      final {'chat_id': String chatId, 'id': String answerId} =
          options.data as Map;
      answersAskedIn.add(chatId);
      questionsSent.add(
        ((options.data as Map)['user_message'] as Map?)?['content'],
      );
      tasksAsked.add((options.data as Map)['background_tasks']);
      featuresSent.add((options.data as Map)['features']);
      final chat = server.getChatById(chatId)!['chat'] as Map;
      final history = Map<String, dynamic>.from(chat['history'] as Map);
      final messages = Map<String, dynamic>.from(history['messages'] as Map);
      messages[answerId] = {
        ...messages[answerId] as Map,
        'content': 'Two.',
        'done': true,
      };
      server.saveFromTask(chatId, {
        'history': {...history, 'messages': messages},
      });
      body = const {
        'choices': [
          {
            'message': {'content': 'Two.'},
          },
        ],
      };
    } else if (options.path.split('/')
        case [..., final chatId, 'messages', final messageId]
        when options.method == 'DELETE') {
      server.deleteChatMessage(chatId, messageId);
    } else if (options.method == 'DELETE') {
      body = server.deleteChat(options.path.split('/').last);
    } else if (options.path.startsWith('/api/v1/chats/')) {
      final [id, ...change] = options.path.split('/').sublist(4);
      final sent = options.method == 'POST' ? options.data : null;
      body = switch (change) {
        [] when sent is Map => server.updateChat(id, {
          ...sent['chat'] as Map,
        }),
        ['folder'] when sent is Map => server.moveChatToFolder(
          id,
          sent['folder_id'] as String?,
        ),
        ['pin'] => server.togglePin(id),
        ['archive'] => server.toggleArchive(id),
        _ => server.getChatById(id),
      } ?? body;
    }
    return _json(body);
  }

  ResponseBody _json(Object? body) => ResponseBody.fromString(
    jsonEncode(body),
    200,
    headers: {
      'content-type': ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Notes the answers the outbox asks for, and the chat it asks them in.
class NotedRunner implements RequestCompletionRunner {
  final asked = <({String chat, String answer})>[];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => asked.add((
    chat: chatId,
    answer: RequestCompletionPayload.fromJson(payload).assistantMessageId,
  ));
}

class ChatSyncClient extends FakeSyncApiClient implements ChatOwnershipProbe {
  ChatSyncClient(super.server);

  /// Whose the server says a chat is, asked for a delete it refused.
  @override
  Future<ChatOwnership> chatOwnership(String chatId) async =>
      ChatOwnership.owns;

  /// Told as a chat was read.
  void Function(String id)? onRead;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final chat = await super.getChatRaw(id);
    onRead?.call(id);
    return chat;
  }

  /// Holds back a chat's creation while set; [creating] says it was asked.
  Completer<void>? holdCreate;
  final creating = Completer<void>();

  /// Whether the server makes the chat and its reply does not arrive.
  bool loseReply = false;

  /// Holds back the reply to a creation the server has made; [made] says so.
  Completer<void>? holdReply;
  final made = Completer<void>();

  /// What each creation sent.
  final sent = <String>[];

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    sent.add(jsonEncode(chatBlob));
    if (!creating.isCompleted) creating.complete();
    await holdCreate?.future;
    final chat = await super.createChat(chatBlob, folderId: folderId);
    if (loseReply) throw StateError('the reply was lost');
    if (holdReply case final hold?) {
      made.complete();
      await hold.future;
    }
    return chat;
  }

  /// Why the server makes no folder, while it does not.
  Object? folderError;

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    String? parentId,
  }) async => folderError == null
      ? super.createFolder(
          name: name,
          data: data,
          meta: meta,
          parentId: parentId,
        )
      : throw folderError!;

  /// Why the server does not delete messages, while it does not.
  Object? deleteError;

  /// The updates sent, as they went.
  final updates = <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) {
    updates.add(fullBlob);
    return super.updateChat(id, fullBlob);
  }

  /// While set, a delete is made as for a server without one of its own: the
  /// chat is read, and written back whole once this completes. [rewriting] says
  /// it was read.
  Completer<void>? holdRewrite;
  final rewriting = Completer<void>();

  /// Told as messages are deleted on the server.
  void Function()? onDelete;

  @override
  Future<void> deleteChatMessages(
    String chatId,
    List<String> messageIds,
  ) async {
    if (deleteError case final error?) throw error;
    if (holdRewrite case final hold?) {
      final read = server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
      rewriting.complete();
      await hold.future;
      server.saveFromTask(chatId, read);
    }
    onDelete?.call();
    await super.deleteChatMessages(chatId, messageIds);
  }
}

class ChatApp {
  ChatApp(
    this.db,
    AppDatabase device,

    /// Null for the app's own, whose requests go to [web], too.
    ChatSyncClient? client, {
    List<Override> also = const [],
    required this.online,
    FakeOpenWebUiServer? answering,
    bool selects = false,
    bool knowsUser = true,
  }) {
    web.server = answering;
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
    if (!knowsUser) user = null;
    container = ProviderContainer(
      overrides: [
        ...also,
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(device),
        isAuthenticatedProvider2.overrideWith((ref) => signedIn),
        currentUserProvider2.overrideWith((ref) => user),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        if (!selects) selectedModelProvider.overrideWithValue(model1),
        modelsProvider.overrideWith(ChatModels.new),
        syncApiClientProvider.overrideWithValue(
          client ?? ApiSyncApiClient(api, ownsDatabase: (_) => true),
        ),
        isOnlineProvider.overrideWith((ref) => online),
        // A failed try goes again only when a test asks for a drain.
        backoffProvider.overrideWithValue(
          Backoff(baseMs: 3600000, capMs: 3600000, jitter: () => 0.9),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        if (answering == null)
          requestCompletionRunnerProvider.overrideWithValue(runner)
        else
          requestCompletionRunnerProvider.overrideWith(
            ChatRequestCompletionRunner.new,
          ),
      ],
    );
    container
      ..listen(syncEngineProvider, (_, _) {})
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {});
    // As the app does: the open chat takes its server id in place.
    engine.remapEvents.listen(
      (event) => applyChatRemapToActiveConversation(container, event),
    );
  }

  bool online;
  bool signedIn = true;
  User? user = FakeOpenWebUiServer.user;

  /// Another account takes over, while a load from before still runs.
  void switchTo(User other) {
    user = other;
    container
      ..invalidate(currentUserProvider2)
      ..invalidate(openWebUiAuthSessionEpochProvider);
  }

  void goOnline() {
    online = true;
    container.invalidate(isOnlineProvider);
  }

  /// The session ends, and one like it begins.
  void signInAgain() {
    for (final now in [false, true]) {
      signedIn = now;
      container
        ..invalidate(isAuthenticatedProvider2)
        ..read(syncEngineProvider);
    }
  }

  final AppDatabase db;
  final web = ChatWeb();
  final runner = NotedRunner();
  late final ProviderContainer container;

  /// One pull, beside whatever the outbox does, without the engine's debounce.
  Future<PullResult> pull() => PullSync(
    client: container.read(syncApiClientProvider)!,
    db: db,
    locks: container.read(chatLocksProvider),
    remapper: IdRemapper(db),
  ).run();

  SyncEngine get engine => container.read(syncEngineProvider.notifier);
}
