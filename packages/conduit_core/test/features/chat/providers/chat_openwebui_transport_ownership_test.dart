import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/database/local_conversation_loader.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart' show ApiAuthSnapshot;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseFullConversationModel;
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/moa_completion.dart';
import 'package:conduit_core/services/openwebui_stream_parser.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/ports/worker_port.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show libreChatCatalog;
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/testing.dart'
    show FakeOpenWebUiServer, FakeSyncApiClient, openWebUiStorageOpenOverrides;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show queuedCompletionDisplayOf;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show LocalReasoningEfforts, localReasoningEffortsProvider;
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/services/chat_transport_dispatch.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/features/integrations/personal_tool_execution.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../services/fake_engine_io_server.dart';
import '../../../support/seed_turns.dart';
import '../../../support/answers_read_hook.dart';
import '../../../support/on_fake_time.dart';
import '../../../support/connection_note.dart';
import '../../../support/read_tap.dart';
import '../../../support/reads_no_chat.dart';

class _SeededActive extends ActiveConversationNotifier {
  _SeededActive(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _TestMessagesNotifier extends ChatMessagesNotifier {
  int socketRegistrationCalls = 0;

  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }

  @override
  void addMessage(ChatMessage message) {
    state = <ChatMessage>[...state, message];
  }

  @override
  void addMessages(List<ChatMessage> messages) {
    state = <ChatMessage>[...state, ...messages];
  }

  @override
  void updateLastMessageWithFunction(
    ChatMessage Function(ChatMessage message) updater,
  ) {
    if (state.isEmpty) return;
    state = <ChatMessage>[
      ...state.sublist(0, state.length - 1),
      updater(state.last),
    ];
  }

  @override
  void updateMessageById(
    String messageId,
    ChatMessage Function(ChatMessage current) updater,
  ) {
    final index = state.indexWhere((message) => message.id == messageId);
    if (index < 0) return;
    final next = List<ChatMessage>.from(state);
    next[index] = updater(next[index]);
    state = next;
  }

  @override
  void appendToLastMessage(String content) {
    if (state.isEmpty) return;
    updateLastMessageWithFunction(
      (message) => message.copyWith(content: '${message.content}$content'),
    );
  }

  @override
  void bufferLastMessageContent(String content, {bool immediate = true}) {
    replaceLastMessageContent(content);
  }

  @override
  void replaceLastMessageContent(String content) {
    if (state.isEmpty) return;
    updateLastMessageWithFunction(
      (message) => message.copyWith(content: content),
    );
  }

  @override
  void finishStreaming() {
    if (state.isEmpty) return;
    updateLastMessageWithFunction(
      (message) => message.copyWith(isStreaming: false),
    );
  }

  @override
  void setSocketSubscriptions(
    String messageId,
    List<void Function()> subscriptions, {
    void Function()? onDispose,
  }) {
    socketRegistrationCalls++;
    super.setSocketSubscriptions(
      messageId,
      subscriptions,
      onDispose: onDispose,
    );
  }
}

class _FalseTemporaryChat extends TemporaryChatEnabled {
  @override
  bool build() => false;
}

class _FalseWebSearch extends WebSearchEnabledNotifier {
  @override
  bool build() => false;

  /// The composer's toggle, without the settings write the real one makes.
  void use(bool value) => state = value;
}

class _FalseImageGeneration extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

class _SignInEpoch extends Notifier<Object> {
  @override
  Object build() => Object();

  /// A new sign-in session: another account, or the same one signing back in.
  void rotate() => state = Object();
}

final _signInEpochProvider = NotifierProvider<_SignInEpoch, Object>(
  _SignInEpoch.new,
);

const _accountA = User(
  id: 'account-a',
  username: 'A',
  email: 'a@example.test',
  role: 'user',
);
const _accountB = User(
  id: 'account-b',
  username: 'B',
  email: 'b@example.test',
  role: 'user',
);

const _admin = User(
  id: FakeOpenWebUiServer.userId,
  username: 'admin',
  email: 'admin@example.test',
  role: 'admin',
);

/// Who is signed in, switchable mid-test; starts as account A unless told.
class _SwitchableAccount extends Notifier<User?> {
  _SwitchableAccount([this._initial = _accountA]);

  final User _initial;

  @override
  User? build() => _initial;

  void switchToB() => state = _accountB;
  void signIn(User account) => state = account;
}

final _switchableAccountProvider = NotifierProvider<_SwitchableAccount, User?>(
  _SwitchableAccount.new,
);

/// Signs [account] in, switchable through [_switchableAccountProvider].
List<Override> _signedInAs(User account) => [
  _switchableAccountProvider.overrideWith(() => _SwitchableAccount(account)),
  currentUserProvider2.overrideWith(
    (ref) => ref.watch(_switchableAccountProvider),
  ),
];

/// What [_PersistingSyncEngine] needs from an API double to land the answer.
abstract interface class _AssistantIdSource {
  String? get assistantMessageId;
}

/// `/api/config` as Open WebUI 0.11.4 publishes it to a signed-in account.
Map<String, dynamic> _interpreterConfig({
  bool enabled = true,
  String engine = 'jupyter',
}) => <String, dynamic>{
  'status': true,
  'version': '0.11.4',
  'features': <String, dynamic>{
    'auth': true,
    'enable_websocket': true,
    'enable_code_interpreter': enabled,
  },
  'code': <String, dynamic>{'engine': 'pyodide', 'interpreter_engine': engine},
};

Map<String, dynamic> _interpreterPermissions({bool allowed = true}) =>
    <String, dynamic>{
      'features': <String, dynamic>{
        'web_search': true,
        'code_interpreter': allowed,
      },
    };

/// The cached configuration as the app's own refresh produces it: fetched from
/// the server and tagged with the server it came from.
class _FetchedConfig extends BackendConfigNotifier {
  _FetchedConfig(this.api);

  final ApiService api;

  @override
  Future<BackendConfig?> build() async =>
      (await api.getBackendConfig())?.copyWith(serverId: api.serverConfig.id);
}

/// The config [_GatedCompletionApi]'s server gave, once loaded.
class _LoadedConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async =>
      const BackendConfig(serverId: 'transport-ownership');
}

/// A server config that is still being fetched.
class _LoadingConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() => Completer<BackendConfig?>().future;
}

/// A real [ApiService] whose HTTP layer is an in-memory server: it serves the
/// user's settings document, answers `/api/chat/completions` with a finished
/// completion and keeps the request bodies it was sent. Nothing between the
/// chat providers and the wire is replaced, so what it records is what Open
/// WebUI would have received.
class _WireCompletionApi extends ApiService implements _AssistantIdSource {
  _WireCompletionApi({
    Map<String, dynamic> settings = const {},
    bool keepAuthInterceptor = false,
  }) : settings = Map<String, dynamic>.of(settings),
       super(
         serverConfig: const ServerConfig(
           id: 'wire-server',
           name: 'Wire server',
           url: 'https://example.com',
         ),
         workerManager: WorkerManager(),
       ) {
    dio.httpClientAdapter = _WireAdapter(this);
    // The auth interceptor refuses to send without a signed-in session. A test
    // that is about which account's token a request carries keeps it.
    if (!keepAuthInterceptor) dio.interceptors.clear();
  }

  /// The user's settings document the server currently returns.
  Map<String, dynamic> settings;
  int settingsReads = 0;
  final List<Map<String, dynamic>> completionBodies = [];

  /// Every path the server was asked for, in order.
  final List<String> paths = [];

  /// What the server says about its code interpreter, as `/api/config` does for
  /// a signed-in account, and about the account's permission for it.
  Map<String, dynamic> configBody = _interpreterConfig();
  Map<String, dynamic> permissionsBody = _interpreterPermissions();
  bool configFails = false;

  /// The server's model list, as `/api/models` returns it. Not served (404)
  /// until a test sets it.
  Map<String, dynamic>? modelsBody;

  /// Runs while the server is answering `/api/config`, before the response
  /// reaches the client: the moment another account can sign in.
  void Function()? duringConfig;

  /// The `Authorization` header every request arrived with, by path.
  final List<({String path, String? authorization})> credentials = [];

  /// How the server answers a temporary chat resume: 200 when it holds the
  /// chat, 404 when it does not, 405 for a server before Open WebUI 0.13.
  int resumeStatus = 405;

  /// The detail of a 404 resume; Open WebUI 0.13's own unless set.
  String resumeNotFoundDetail = TemporaryChatUnavailable.serverDetail;

  /// The chat id and session of every temporary chat resume.
  final List<({String chatId, Object? sessionId})> resumes = [];

  /// When set, `/api/chat/completions` refuses with this status and detail.
  ({int status, String detail})? completionRefusal;

  /// When set, how the server answers a message's delete: 405 for a server
  /// before that route.
  int? messageDeleteStatus;

  /// When set, the chat `/api/v1/chats/{id}` reads and saves.
  Map<String, dynamic>? chatBody;

  /// Runs while the server is answering a read of [chatBody].
  void Function()? duringChatRead;

  @override
  String? get assistantMessageId =>
      completionBodies.isEmpty ? null : completionBodies.last['id'] as String?;

  Map<String, dynamic> get sentBody => completionBodies.last;

  Map<String, dynamic> get sentParams =>
      sentBody['params'] as Map<String, dynamic>;

  /// The request carries no `messages` at all when there is nothing but
  /// history for the server to rebuild.
  String? get sentSystem => ((sentBody['messages'] as List?) ?? const [])
      .cast<Map<String, dynamic>>()
      .where((message) => message['role'] == 'system')
      .map((message) => message['content'] as String)
      .firstOrNull;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async => const [];
}

class _WireAdapter implements HttpClientAdapter {
  _WireAdapter(this.api);

  final _WireCompletionApi api;

  ResponseBody _json(Object body, {int status = 200}) => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    api.paths.add(options.path);
    api.credentials.add((
      path: options.path,
      authorization: options.headers['Authorization'] as String?,
    ));
    const resumePrefix = '/api/tasks/chat/';
    const resumeSuffix = '/resume';
    if (options.path.startsWith(resumePrefix) &&
        options.path.endsWith(resumeSuffix)) {
      api.resumes.add((
        chatId: Uri.decodeComponent(
          options.path.substring(
            resumePrefix.length,
            options.path.length - resumeSuffix.length,
          ),
        ),
        sessionId: (options.data as Map)['session_id'],
      ));
      return switch (api.resumeStatus) {
        200 => _json(<String, dynamic>{
          'task_ids': <String>[],
          'streams': <Object>[],
        }),
        404 => _json(<String, dynamic>{
          'detail': api.resumeNotFoundDetail,
        }, status: 404),
        final status => _json(<String, dynamic>{
          'detail': 'Method Not Allowed',
        }, status: status),
      };
    }
    final deleteStatus = api.messageDeleteStatus;
    if (deleteStatus != null &&
        options.method == 'DELETE' &&
        options.path.contains('/messages/')) {
      return _json(true, status: deleteStatus);
    }
    final chat = api.chatBody;
    if (chat != null && options.path == '/api/v1/chats/${chat['id']}') {
      if (options.method == 'GET') api.duringChatRead?.call();
      return _json(chat);
    }
    final refusal = api.completionRefusal;
    if (refusal != null && options.path == '/api/chat/completions') {
      api.completionBodies.add(
        jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
      );
      return _json(<String, dynamic>{
        'detail': refusal.detail,
      }, status: refusal.status);
    }
    switch (options.path) {
      case '/api/config':
        api.duringConfig?.call();
        return api.configFails
            ? _json(const <String, dynamic>{}, status: 503)
            : _json(api.configBody);
      case '/api/models':
        final models = api.modelsBody;
        return models == null
            ? _json(const <String, dynamic>{}, status: 404)
            : _json(models);
      case '/api/v1/users/permissions':
        return _json(api.permissionsBody);
      case '/api/v1/users/user/settings':
        api.settingsReads += 1;
        return _json({'ui': const {}, ...api.settings});
      case '/api/chat/completions':
        api.completionBodies.add(
          jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
        );
        return _json(<String, dynamic>{
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'message': <String, dynamic>{'content': 'A safely completed'},
            },
          ],
        });
    }
    return _json(const <String, dynamic>{}, status: 404);
  }

  @override
  void close({bool force = false}) {}
}

/// Lets everything through to [inner] except the settings read, which fails
/// like an unreachable server.
class _FailingSettingsAdapter implements HttpClientAdapter {
  _FailingSettingsAdapter(this.inner);

  final HttpClientAdapter inner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) {
    if (options.path == '/api/v1/users/user/settings') {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'unreachable',
      );
    }
    return inner.fetch(options, requestStream, cancelOnError);
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

class _GatedCompletionApi extends ApiService
    with ReadsNoChat
    implements _AssistantIdSource {
  _GatedCompletionApi(this.releasePost)
    : super(
        serverConfig: const ServerConfig(
          id: 'transport-ownership',
          name: 'Transport ownership',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final Completer<void> releasePost;
  final Completer<void> postEntered = Completer<void>();
  int completionCalls = 0;
  @override
  String? assistantMessageId;
  String? submittedModel;
  Map<String, dynamic>? submittedModelItem;
  Map<String, dynamic>? submittedUserMessage;
  String? submittedSessionId;
  bool? submittedVoiceMode;
  List<Map<String, dynamic>>? submittedToolServers;
  List<Map<String, dynamic>>? submittedMessages;
  Map<String, dynamic>? submittedChatParams;
  Map<String, dynamic>? submittedUserSettings;
  Map<String, dynamic>? submittedGlobalParams;
  String? submittedReasoningEffort;

  /// The user's settings document, as the server would return it.
  Map<String, dynamic> settings = const {};

  Map<String, dynamic>? createdChatParams;

  @override
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) async {
    createdChatParams = chatParams == null ? null : {...chatParams};
    return Conversation(
      id: 'server-new-chat',
      title: title,
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
      folderId: folderId,
    );
  }

  /// Runs as the completion request leaves, before the server could answer.
  void Function()? onSend;

  /// How often the session endpoint was asked.
  int sessionChecks = 0;

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    sessionChecks++;
    const email = 'user@example.test';
    return const User(id: 'user-1', username: 'user', email: email, role: 'user');
  }

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      settings;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async => const [];

  /// Messages deleted from the server's copy, as `chatId/messageId`.
  final List<String> deletedMessages = <String>[];

  /// Every delete asked for, as `chatId/messageId`, landed or not.
  final List<String> deleteAttempts = <String>[];

  /// What the next deletes fail with, one each.
  final List<Object> deleteFailures = <Object>[];

  /// What the next delete of a message fails with, by message id.
  final Map<String, Object> deleteFailuresFor = <String, Object>{};

  /// Runs while a delete is out, before it lands.
  Future<void> Function()? whileDeleting;

  /// Whether the server holds the request once [releasePost] lets it go.
  bool holdOnRelease = false;

  @override
  Future<void> deleteConversationMessage(
    String conversationId,
    String messageId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    deleteAttempts.add('$conversationId/$messageId');
    final failure = deleteFailuresFor.remove(messageId);
    if (failure != null) throw failure;
    if (deleteFailures.isNotEmpty) throw deleteFailures.removeAt(0);
    await whileDeleting?.call();
    deletedMessages.add('$conversationId/$messageId');
  }

  @override
  Future<ChatCompletionSession> sendMessageSession({
    required List<Map<String, dynamic>> messages,
    required String model,
    String? conversationId,
    String? folderId,
    String? terminalId,
    List<String>? toolIds,
    List<String>? filterIds,
    List<String>? skillIds,
    bool enableWebSearch = false,
    bool enableImageGeneration = false,
    bool enableCodeInterpreter = false,
    bool isVoiceMode = false,
    Map<String, dynamic>? modelItem,
    String? sessionIdOverride,
    List<Map<String, dynamic>>? toolServers,
    Map<String, dynamic> Function()? backgroundTasks,
    String? responseMessageId,
    Map<String, dynamic>? userSettings,
    Map<String, dynamic>? globalParams,
    Map<String, dynamic>? chatParams,
    String? parentId,
    String? reasoningEffort,
    Map<String, dynamic>? userMessage,
    Map<String, dynamic>? variables,
    List<Map<String, dynamic>>? files,
    List<ChatCompletionTarget>? messageIds,
    bool viaTether = false,
    String? regenerationMessageId,
    bool continueAnswer = false,
    bool queueIfRunning = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    completionCalls += 1;
    assistantMessageId = responseMessageId;
    submittedMessages = [
      for (final message in messages) Map<String, dynamic>.of(message),
    ];
    submittedChatParams = chatParams == null
        ? null
        : Map<String, dynamic>.of(chatParams);
    submittedUserSettings = userSettings;
    submittedGlobalParams = globalParams;
    submittedReasoningEffort = reasoningEffort;
    submittedModel = model;
    submittedModelItem = modelItem == null
        ? null
        : Map<String, dynamic>.from(modelItem);
    submittedUserMessage = userMessage == null
        ? null
        : Map<String, dynamic>.from(userMessage);
    submittedSessionId = sessionIdOverride;
    submittedVoiceMode = isVoiceMode;
    submittedToolServers = toolServers;
    onSend?.call();
    if (!postEntered.isCompleted) postEntered.complete();
    await releasePost.future;
    if (holdOnRelease) throw const ChatCompletionHeld();
    return ChatCompletionSession.jsonCompletion(
      messageId: responseMessageId!,
      conversationId: conversationId,
      jsonPayload: const <String, dynamic>{
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'message': <String, dynamic>{'content': 'A safely completed'},
          },
        ],
      },
    );
  }
}

class _GatedSocketService extends SocketService {
  _GatedSocketService(this.releaseConnection)
    : super(
        serverConfig: const ServerConfig(
          id: 'gated-socket',
          name: 'Gated socket',
          url: 'https://example.com',
        ),
      );

  final Completer<void> releaseConnection;
  final Completer<void> connectionEntered = Completer<void>();

  @override
  bool get isConnected => false;

  @override
  String? get sessionId => 'socket-a';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (!connectionEntered.isCompleted) connectionEntered.complete();
    await releaseConnection.future;
    return true;
  }
}

class _SynchronousCompletionSocketService extends SocketService {
  _SynchronousCompletionSocketService()
    : super(
        serverConfig: const ServerConfig(
          id: 'synchronous-completion-socket',
          name: 'Synchronous completion socket',
          url: 'https://example.com',
        ),
      );

  int chatSubscriptionDisposals = 0;
  int channelRegistrationCalls = 0;

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket-a';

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
    handler(<String, dynamic>{
      'chat_id': conversationId,
      'message_id': messageId,
      'session_id': sessionId,
      'data': <String, dynamic>{
        'type': 'chat:completion',
        'data': <String, dynamic>{'content': 'Already completed', 'done': true},
      },
    }, null);
    return SocketEventSubscription(() => chatSubscriptionDisposals++);
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    channelRegistrationCalls++;
    return SocketEventSubscription(() {});
  }
}

class _CountingPassiveSocketService extends SocketService {
  _CountingPassiveSocketService()
    : super(
        serverConfig: const ServerConfig(
          id: 'transport-ownership',
          name: 'Transport ownership',
          url: 'https://example.com',
        ),
      );

  int chatRegistrationCalls = 0;
  int chatSubscriptionDisposals = 0;
  SocketChatEventHandler? chatHandler;

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'passive-socket';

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
    chatRegistrationCalls += 1;
    chatHandler = handler;
    return SocketEventSubscription(() => chatSubscriptionDisposals += 1);
  }

  void emitChatEvent({
    required String type,
    required Map<String, dynamic> payload,
    String? chatId,
    String? messageId,
    String? sessionId,
  }) {
    chatHandler?.call(<String, dynamic>{
      'chat_id': ?chatId,
      'message_id': ?messageId,
      'session_id': ?sessionId,
      'data': <String, dynamic>{'type': type, 'data': payload},
    }, null);
  }
}

/// A connected socket that records the personal connections each chat request
/// admitted for Open WebUI's `execute:tool` callbacks.
class _AdmissionRecordingSocketService extends _CountingPassiveSocketService {
  final List<_RecordedAdmission> admissions = <_RecordedAdmission>[];

  @override
  void admitPersonalToolServers({
    required String? chatId,
    required String messageId,
    required String? sessionId,
    required Iterable<PersonalToolAdmission> connections,
  }) {
    admissions.add((
      chatId: chatId,
      messageId: messageId,
      sessionId: sessionId,
      connections: List<PersonalToolAdmission>.of(connections),
    ));
  }
}

typedef _RecordedAdmission = ({
  String? chatId,
  String messageId,
  String? sessionId,
  List<PersonalToolAdmission> connections,
});

class _CountingDirectAdapter implements DirectProviderAdapter {
  int completionCalls = 0;

  @override
  String get key => kOpenAiCompatibleAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const <DirectRemoteModel>[];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    completionCalls += 1;
    throw StateError('Open WebUI direct routing used the native adapter.');
  }
}

class _PersistingSyncEngine extends SyncEngine {
  _PersistingSyncEngine(
    this.db,
    this.api, {
    this.landResponse = true,
    this.throwOnPull = false,
    this.landedError,
  });

  final AppDatabase db;
  final _AssistantIdSource api;
  final bool landResponse;
  final bool throwOnPull;

  /// The error the server saved on the answer it lands, if any.
  final ChatMessageError? landedError;
  int pulls = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String requestedChatId) async {
    pulls += 1;
    if (throwOnPull) throw StateError('pull failed');
    if (!landResponse) return null;
    final assistantId = api.assistantMessageId!;
    final completed = ChatMessage(
      id: assistantId,
      role: 'assistant',
      content: landedError == null ? 'A safely completed' : '',
      timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
      model: 'model-1',
      isStreaming: false,
      metadata: const <String, dynamic>{'responseDone': true},
      error: landedError,
    );
    await db.messagesDao.upsertLocalEcho(
      MessageRowData(
        id: assistantId,
        chatId: requestedChatId,
        role: 'assistant',
        content: completed.content,
        model: completed.model,
        createdAt: completed.timestamp.millisecondsSinceEpoch ~/ 1000,
        orderIndex: 1,
        payload: <String, dynamic>{
          ...completed.toJson(),
          'timestamp': completed.timestamp.millisecondsSinceEpoch ~/ 1000,
          'done': true,
        },
      ),
    );
    return withChatStorageProvenance(
      Conversation(
        id: requestedChatId,
        title: 'A',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        messages: <ChatMessage>[completed],
      ),
      ChatStorageKind.openWebUi,
    );
  }
}

/// Lands a new chat's creation as the outbox drain does: its rows take the
/// server id and the remap is announced, during the drain or when the test
/// says so.
class _RemappingSyncEngine extends _PersistingSyncEngine {
  _RemappingSyncEngine(super.db, super.api, {required this.remapOnDrain});

  bool remapOnDrain;
  FutureOr<void> Function()? whileDraining, whileCreating;
  final _remaps = StreamController<RemapEvent>.broadcast(sync: true);

  @override
  Stream<RemapEvent> get remapEvents => _remaps.stream;

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    await whileDraining?.call();
    if (remapOnDrain) await landCreation();
  }

  @override
  Future<void> untilCreateTried(String chatId) async => whileCreating?.call();

  Future<String> localChatId() async => (await db.select(db.chats).get())
      .singleWhere((chat) => chat.id.startsWith('local:'))
      .id;

  Future<void> landCreation() async {
    final localId = await localChatId();
    await IdRemapper(db).remapChat(
      localId: localId,
      serverId: 'server-chat',
      serverCreatedAt: 1,
      serverUpdatedAt: 1,
    );
    _remaps.add(
      RemapEvent(fromId: localId, toId: 'server-chat', entityKind: 'chat'),
    );
  }
}

/// Answers the title and tag tasks, and notes what is written back.
class _VoiceMetadataApi extends _GatedCompletionApi {
  _VoiceMetadataApi() : super(Completer<void>()..complete());

  final taskChatIds = <String?>[];
  List<Map<String, dynamic>>? taskMessages;
  final renamed = <(String, String?)>[];

  /// The chat's title on the server: the one its creation sent, until it is
  /// renamed.
  String serverTitle = 'Plan a weekend in Oslo';

  /// Holds the answer to the title's save, once the server has taken it
  /// ([renameApplied]).
  Completer<void>? renameResponse;
  final renameApplied = Completer<void>();
  final tagAsked = Completer<void>();

  /// Runs as the server answers the request of that name.
  final answering = <String, void Function()>{};

  /// Each request's name, and whether it carried a session snapshot.
  final requests = <String, bool>{};
  final tagged = <(String, String)>[];
  var settingsReads = 0;

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) {
    settingsReads += 1;
    requests['settings'] = authSnapshot != null;
    answering['settings']?.call();
    return super.getUserSettings(authSnapshot: authSnapshot);
  }

  @override
  Future<String?> generateChatTitle({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests['title'] = authSnapshot != null;
    taskChatIds.add(chatId);
    taskMessages = messages;
    answering['title']?.call();
    return 'Weekend in Oslo';
  }

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests['chat'] = authSnapshot != null;
    answering['chat']?.call();
    return Conversation(
      id: id,
      title: serverTitle,
      createdAt: DateTime.utc(2026, 10, 15),
      updatedAt: DateTime.utc(2026, 10, 15),
    );
  }

  @override
  Future<List<String>> generateChatTags({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests['tags'] = authSnapshot != null;
    taskChatIds.add(chatId);
    return const ['Travel'];
  }

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests['rename'] = authSnapshot != null;
    renamed.add((id, title));
    if (title != null) serverTitle = title;
    if (!renameApplied.isCompleted) renameApplied.complete();
    await renameResponse?.future;
  }

  @override
  Future<List<Map<String, dynamic>>> addChatTag(
    String chatId,
    String name, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests['tag'] = authSnapshot != null;
    tagged.add((chatId, name));
    if (!tagAsked.isCompleted) tagAsked.complete();
    return [
      {'id': name.toLowerCase(), 'name': name},
    ];
  }
}

/// An engine whose outbox drain is a no-op, so a durable admission can be
/// inspected exactly as it was written, before any runner picks it up.
class _NoDrainSyncEngine extends _PersistingSyncEngine {
  _NoDrainSyncEngine(super.db, super.api);

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

/// A no-op drain that notes when it ran, to see what happened before it.
class _OrderedDrainSyncEngine extends _PersistingSyncEngine {
  _OrderedDrainSyncEngine(super.db, super.api, this.events);

  final List<String> events;

  /// Completes once a drain was asked for.
  final Completer<void> drained = Completer<void>();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    events.add('drain');
    if (!drained.isCompleted) drained.complete();
  }
}

class _GatedNullPullSyncEngine extends SyncEngine {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return null;
  }
}

class _CountingConversationApi extends ApiService {
  _CountingConversationApi(String serverId)
    : super(
        serverConfig: ServerConfig(
          id: serverId,
          name: serverId,
          url: 'https://$serverId.example.test',
        ),
        workerManager: WorkerManager(),
      );

  int getConversationCalls = 0;

  @override
  Future<Conversation> getConversation(String id, {ApiAuthSnapshot? authSnapshot}) async {
    getConversationCalls++;
    return Conversation(
      id: id,
      title: serverConfig.id,
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
    );
  }
}

/// A connected socket of the server [_GatedCompletionApi] stands for.
final class _ConnectedSocket extends SocketService {
  _ConnectedSocket()
    : super(
        serverConfig: const ServerConfig(
          id: 'transport-ownership',
          name: 'Transport ownership',
          url: 'https://example.com',
        ),
      );

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket-a';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

/// Reads the chat as the server holds it: [serverMessages].
final class _ServerCopyApi extends _GatedCompletionApi {
  _ServerCopyApi(this.serverMessages) : super(Completer<void>());

  final List<ChatMessage> serverMessages;
  int getConversationCalls = 0;

  /// Runs while the read is out, before its reply arrives.
  Future<void> Function()? whileReading;

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    getConversationCalls++;
    await whileReading?.call();
    return Conversation(
      id: id,
      title: 'A',
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
      messages: serverMessages,
    );
  }
}

/// Reads the chat as the server holds it: [history], whose current message is
/// [currentId], parsed or raw.
final class _ServerChatApi extends _GatedCompletionApi {
  _ServerChatApi(this.currentId, this.history) : super(Completer<void>());

  String currentId;
  final Map<String, Map<String, dynamic>> history;

  /// Run while a parsed or a raw read is out, once it has read the chat and
  /// before its reply (or a raw read's [rawError]) arrives.
  Future<void> Function()? whileReading;
  Future<void> Function()? whileReadingRaw;

  /// Thrown by a raw read, if set.
  Object? rawError;

  Map<String, dynamic> _response(String id) => jsonDecode(
    jsonEncode({
      'id': id,
      'title': 'A',
      'created_at': 1,
      'updated_at': 2,
      'chat': {
        'title': 'A',
        'history': {'currentId': currentId, 'messages': history},
      },
    }),
  ) as Map<String, dynamic>;

  /// Deletes message [id] as the server does: its parent stops naming it,
  /// and its parent is current if it was.
  void deleteMessage(String id) {
    final parentId = history.remove(id)!['parentId'] as String;
    final parent = history[parentId]!;
    parent['childrenIds'] = [
      for (final child in parent['childrenIds'] as List)
        if (child != id) child,
    ];
    if (currentId == id) currentId = parentId;
  }

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = _response(id);
    await whileReading?.call();
    return parseFullConversationModel(response);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = _response(id);
    await whileReadingRaw?.call();
    final error = rawError;
    if (error != null) throw error;
    return response;
  }
}

/// Message [id] of a chat's history, under [parentId].
Map<String, dynamic> _historyEntry(
  String id,
  String role,
  String content, {
  String? parentId,
  List<String> childrenIds = const [],
  String? model,
  bool done = true,
}) => {
  'id': id,
  'parentId': parentId,
  'childrenIds': childrenIds,
  'role': role,
  'content': content,
  'timestamp': 1,
  if (role == 'assistant') ...{'model': ?model, 'done': done},
};

Conversation _conversation(
  String id,
  List<ChatMessage> messages,
  ChatStorageKind storage, {
  String? backend,
}) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: storage == ChatStorageKind.openWebUi ? 'A' : 'B',
    createdAt: DateTime.utc(2026, 7, 13),
    updatedAt: DateTime.utc(2026, 7, 13),
    messages: messages,
    metadata: backend == null
        ? const <String, dynamic>{}
        : <String, dynamic>{'backend': backend},
  ),
  storage,
);

ChatMessage _user(String id, String content) => ChatMessage(
  id: id,
  role: 'user',
  content: content,
  timestamp: DateTime.utc(2026, 7, 13),
);

ChatMessage _streamingAssistant(String id, String content) => ChatMessage(
  id: id,
  role: 'assistant',
  content: content,
  timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
  model: 'model-1',
  isStreaming: true,
  metadata: const <String, dynamic>{'owner': 'B'},
);

String _snapshot(List<ChatMessage> messages) => jsonEncode(
  messages.map((message) => message.toJson()).toList(growable: false),
);

/// A model one of the user's devices offers, as Open WebUI 0.13.4 lists it.
final _deviceModel = Model.fromJson(<String, dynamic>{
  'id': 'garage-llama',
  'name': 'garage-llama',
  'object': 'model',
  'owned_by': 'openai',
  'connection_type': 'local',
  'tags': <Map<String, dynamic>>[
    <String, dynamic>{'name': 'Studio Mac · Garage lab'},
  ],
  'owner_id': 'user-1',
  'base_url': 'tether://3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d',
  'service': 'garage_lab',
});

Future<void> _seedChat(
  AppDatabase db,
  String chatId, {
  String? assistantId,
  String assistantContent = '',
  Map<String, dynamic>? storedParams,
  bool viaTether = false,
  bool withHistory = false,
}) async {
  await db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: chatId,
          title: 'A',
          createdAt: 1,
          updatedAt: 1,
          bodySynced: const Value(true),
          blobMeta: Value.absentIfNull(withHistory ? kStoredHistory : null),
          rawExtra: storedParams == null
              ? const Value.absent()
              : Value(jsonEncode(<String, dynamic>{'params': storedParams})),
        ),
      );
  if (assistantId == null) return;
  await db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: assistantId,
          chatId: chatId,
          role: 'assistant',
          content: assistantContent,
          model: const Value('model-1'),
          createdAt: 1,
          orderIndex: 1,
          payload: jsonEncode(<String, dynamic>{
            'id': assistantId,
            'role': 'assistant',
            'content': assistantContent,
            'model': 'model-1',
            'timestamp': 1,
            'isStreaming': true,
            if (viaTether)
              'metadata': <String, dynamic>{kCompletionViaTetherKey: true},
          }),
        ),
      );
}

/// Where a late write to the earlier account's database lands, relative to
/// the next account's first read of its own copy of the chat.
enum _LateWrite {
  beforeRead('before the next account reads its copy'),
  duringRead('while the next account reads its copy'),
  afterRead('after the next account shows its copy');

  const _LateWrite(this.label);
  final String label;
}

/// While [holding], runs each job once [release] completes; [asked]
/// completes as the first held job is asked for.
final class _HeldWorker implements WorkerPort {
  _HeldWorker({this.holding = true});

  bool holding;
  final Completer<void> asked = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) async {
    if (holding) {
      if (!asked.isCompleted) asked.complete();
      await release.future;
    }
    return callback(message);
  }
}

/// Holds `/api/chat/completions` until [release] completes, then refuses it;
/// [entered] completes as the request arrives. Nothing else is found.
final class _HeldCompletionAdapter implements HttpClientAdapter {
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();

  ResponseBody _json(Object body, int status) => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path != '/api/chat/completions') {
      return _json(const <String, dynamic>{}, 404);
    }
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return _json(const <String, dynamic>{'detail': 'Answered too late.'}, 400);
  }

  @override
  void close({bool force = false}) {}
}

/// A selected model a test can change, as a picker does.
final class _SelectableModel extends SelectedModel {
  _SelectableModel(this._initial);

  final Model? _initial;

  @override
  Model? build() => _initial;
}

/// A socket to the wire server. It is connected as [session], or, when that
/// is null, connects as [connectAs] on the [connectOnAttempt]th attempt and
/// never without [connectAs].
class _WireSocket extends SocketService {
  _WireSocket({String? session = 'socket-a', this.connectAs, this.connectOnAttempt = 1})
    : _session = session,
      super(
        serverConfig: const ServerConfig(
          id: 'wire-server',
          name: 'Wire server',
          url: 'https://example.com',
        ),
      );

  String? _session;
  final String? connectAs;
  final int connectOnAttempt;
  int _attempts = 0;

  /// How often a connection was asked for.
  int get attempts => _attempts;

  /// Holds each connection attempt until completed, when set.
  Completer<void>? hold;

  @override
  bool get isConnected => _session != null;

  @override
  String? get sessionId => _session;

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (_session == null) _attempts++;
    await hold?.future;
    if (_session == null && connectAs != null && _attempts >= connectOnAttempt) {
      _session = connectAs;
    }
    return _session != null;
  }

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) => SocketEventSubscription(() {});

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) => SocketEventSubscription(() {});
}

ProviderContainer _container({
  required AppDatabase db,
  required Conversation? active,
  required List<ChatMessage> messages,
  required ApiService api,
  ApiService? Function()? rebuiltApi,
  required _PersistingSyncEngine syncEngine,
  List<Override> extraOverrides = const [],
  SocketService? socket,
  Model model = const Model(id: 'model-1', name: 'Model 1'),
  bool modelSelectable = false,
  String? terminalId,
  bool webSearchAvailable = false,
  bool imageGenerationAvailable = false,
  PersonalConnectionsAccess personalConnections =
      const PersonalConnectionsAccess.allowed(),
}) {
  final container = ProviderContainer(
    overrides: [
      ...extraOverrides,
      appDatabaseProvider.overrideWithValue(db),
      activeConversationProvider.overrideWith(() => _SeededActive(active)),
      chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
      apiServiceProvider.overrideWith((ref) => rebuiltApi?.call() ?? api),
      // Signed in to [api]'s server.
      isAuthenticatedProvider2.overrideWithValue(true),
      if (modelSelectable)
        selectedModelProvider.overrideWith(() => _SelectableModel(model))
      else
        selectedModelProvider.overrideWithValue(model),
      reviewerModeProvider.overrideWithValue(false),
      socketServiceProvider.overrideWithValue(socket),
      temporaryChatEnabledProvider.overrideWith(_FalseTemporaryChat.new),
      webSearchEnabledProvider.overrideWith(_FalseWebSearch.new),
      imageGenerationEnabledProvider.overrideWith(_FalseImageGeneration.new),
      webSearchAvailableProvider.overrideWithValue(webSearchAvailable),
      imageGenerationAvailableProvider.overrideWithValue(
        imageGenerationAvailable,
      ),
      selectedFilterIdsProvider.overrideWithValue(const <String>[]),
      selectedTerminalIdProvider.overrideWithValue(terminalId),
      syncEngineProvider.overrideWith(() => syncEngine),
      personalConnectionsAccessProvider.overrideWithValue(personalConnections),
    ],
  );
  container.read(chatMessagesProvider.notifier).setMessages(messages);
  return container;
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  group('temporary chats', () {
    // Open WebUI 0.13 reads the socket session that started a temporary chat
    // from its id and refuses the chat from any other session, or without one.
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );

    Future<({_WireCompletionApi api, ProviderContainer container})> send({
      required SocketService socket,
      required bool serverNeedsSocket,
      Conversation? active,
      List<ChatMessage> messages = const [],
      int resumeStatus = 405,
      String? resumeNotFoundDetail,
      ({int status, String detail})? completionRefusal,
    }) async {
      final api = _WireCompletionApi()
        ..resumeStatus = resumeStatus
        ..completionRefusal = completionRefusal;
      if (resumeNotFoundDetail != null) {
        api.resumeNotFoundDetail = resumeNotFoundDetail;
      }
      final container = _container(
        db: db,
        active: active,
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        socket: socket,
        extraOverrides: [
          temporaryChatNeedsSocketProvider.overrideWithValue(serverNeedsSocket),
        ],
      );
      addTearDown(container.dispose);
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(true);

      await sendMessageWithContainer(container, 'hello', null);
      return (api: api, container: container);
    }

    test('names the socket session it is sent from', () async {
      final sent = await send(socket: _WireSocket(), serverNeedsSocket: true);

      final body = sent.api.sentBody;
      final chatId = body['chat_id'] as String;
      check(body['session_id']).equals('socket-a');
      check(chatId).startsWith('local:socket-a:');
      check(uuid.hasMatch(chatId.substring('local:socket-a:'.length))).isTrue();
      check(sent.container.read(activeConversationProvider)!.id).equals(chatId);
      check(isTemporaryChat(chatId)).isTrue();
    });

    test('is not sent without a socket to a server that needs one', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: true,
      );

      check(sent.api.completionBodies).isEmpty();
      final reply = sent.container.read(chatMessagesProvider).last;
      check(reply.role).equals('assistant');
      check(reply.error?.content).isNotNull().contains('live connection');
    });

    test('is named for the session it is sent from when the socket connects '
        'late', () async {
      // The first look at the socket finds it still connecting.
      final sent = await send(
        socket: _WireSocket(
          session: null,
          connectAs: 'socket-b',
          connectOnAttempt: 2,
        ),
        serverNeedsSocket: true,
      );

      final body = sent.api.sentBody;
      final chatId = body['chat_id'] as String;
      check(body['session_id']).equals('socket-b');
      check(chatId).startsWith('local:socket-b:');
      check(sent.container.read(activeConversationProvider)!.id).equals(chatId);
      // A new chat is never asked about: the server cannot hold it yet.
      check(sent.api.resumes).isEmpty();
      final messages = sent.container.read(chatMessagesProvider);
      check(messages.map((m) => m.role).toList()).deepEquals([
        'user',
        'assistant',
      ]);
      check(messages.first.content).equals('hello');
    });

    group('a chat named for an earlier session', () {
      const earlierId = 'local:socket-a:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
      final earlier = <ChatMessage>[
        _user('earlier-user', 'first question'),
        ChatMessage(
          id: 'earlier-assistant',
          role: 'assistant',
          content: 'first answer',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
        ),
      ];
      final conversation = Conversation(
        id: earlierId,
        title: 'New Chat',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        messages: earlier,
      );

      test('keeps its id while the server holds it', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 200,
        );

        check(sent.api.resumes.single.chatId).equals(earlierId);
        check(sent.api.resumes.single.sessionId).equals('socket-b');
        check(sent.api.sentBody['chat_id']).equals(earlierId);
        check(sent.api.sentBody['session_id']).equals('socket-b');
      });

      test('is renamed for the new session when the server does not hold '
          'it', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 404,
        );

        final chatId = sent.api.sentBody['chat_id'] as String;
        check(chatId).startsWith('local:socket-b:');
        check(chatId).not((it) => it.equals(earlierId));
        check(sent.api.sentBody['session_id']).equals('socket-b');
        check(
          sent.container.read(activeConversationProvider)!.id,
        ).equals(chatId);
        // The conversation so far is kept and sent.
        final roles = (sent.api.sentBody['messages'] as List)
            .cast<Map<String, dynamic>>()
            .map((m) => m['role'])
            .where((role) => role != 'system')
            .toList();
        check(roles).deepEquals(['user', 'assistant', 'user']);
        check(
          sent.container.read(chatMessagesProvider).first.id,
        ).equals('earlier-user');
      });

      test('keeps its id when the resume route is unknown', () async {
        // A proxy before an older server can answer an unknown route so.
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 404,
          resumeNotFoundDetail: 'Not Found',
        );

        check(sent.api.sentBody['chat_id']).equals(earlierId);
      });

      test('keeps its id on a server before 0.13', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: false,
          active: conversation,
          messages: earlier,
        );

        check(sent.api.sentBody['chat_id']).equals(earlierId);
      });
    });

    test('switching chats while the socket connects leaves the other chat '
        'alone', () async {
      final socket = _WireSocket(session: null, connectAs: 'socket-b')
        ..hold = Completer<void>();
      final api = _WireCompletionApi();
      final container = _container(
        db: db,
        active: null,
        messages: const [],
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        socket: socket,
        extraOverrides: [temporaryChatNeedsSocketProvider.overrideWithValue(true)],
      );
      addTearDown(container.dispose);
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(true);

      final sending = sendMessageWithContainer(container, 'hello', null);
      // Wait until the send is held on the socket.
      for (var i = 0; i < 200 && socket.attempts == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      check(socket.attempts).equals(1);
      final other = Conversation(
        id: 'other-chat',
        title: 'Other',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
      );
      container.read(activeConversationProvider.notifier).set(other);
      socket.hold!.complete();
      await sending.then((_) {}, onError: (Object _) {});

      check(container.read(activeConversationProvider)!.id).equals('other-chat');
      check(api.completionBodies).isEmpty();
    });

    test('an older server is not waited for before the chat is named', () async {
      // No socket: an older server answers over HTTP, after one attempt to
      // connect as the request goes out, not two.
      final socket = _WireSocket(session: null);
      final sent = await send(socket: socket, serverNeedsSocket: false);

      check(socket.attempts).equals(1);
      check(sent.api.sentBody.containsKey('session_id')).isFalse();
    });

    test('a saved chat open in temporary mode keeps its id', () async {
      final saved = Conversation(
        id: 'server-chat-1',
        title: 'Saved',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        messages: [_user('saved-user', 'earlier')],
      );
      final sent = await send(
        socket: _WireSocket(session: 'socket-b'),
        serverNeedsSocket: true,
        active: saved,
        messages: [_user('saved-user', 'earlier')],
        resumeStatus: 404,
      );

      check(sent.api.resumes).isEmpty();
      check(
        sent.container.read(activeConversationProvider)!.id,
      ).equals('server-chat-1');
    });

    test('a refusal without a socket on a server of unknown version says it '
        'needs one', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: false,
        completionRefusal: (
          status: 404,
          detail: TemporaryChatUnavailable.serverDetail,
        ),
      );

      check(sent.api.sentBody.containsKey('session_id')).isFalse();
      final reply = sent.container.read(chatMessagesProvider).last;
      check(reply.error?.content).isNotNull().contains('live connection');
    });

    test('an older server still answers without a socket', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: false,
      );

      final body = sent.api.sentBody;
      check(body.containsKey('session_id')).isFalse();
      final chatId = body['chat_id'] as String;
      check(chatId).startsWith('local:');
      check(uuid.hasMatch(chatId.substring('local:'.length))).isTrue();
    });

    test('a refusal for a chat the server forgot says so', () {
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(
            404,
            TemporaryChatUnavailable.serverDetail,
          ),
        ),
      ).equals(TemporaryChatUnavailable.userMessage);
      // Any other refusal is shown in the server's words, as Open WebUI's
      // own client shows them.
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(404, 'Model not found'),
        ),
      ).contains('says: "Model not found"');
      // A body that is not words (a proxy's error page, a validation error's
      // field list) or no body at all falls back to what the status means.
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(
            502,
            '<html><body>Bad Gateway</body></html>',
          ),
        ),
      ).not((it) => it.contains('<'));
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(400, '[{"loc": ["body"]}]'),
        ),
      ).contains("didn't take this");
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(404, '  '),
        ),
      ).contains('model');
    });
  });

  group('a saved chat names only a socket session that is live', () {
    // Issue #848: Open WebUI streams a saved chat's reply to the socket
    // session its request names, and to nobody when it names none.

    // The account's own server, at the fake socket server's address.
    ServerConfig serverAt(FakeEngineIoServer server) => ServerConfig(
      id: 'transport-ownership',
      name: 'Transport ownership',
      url: server.url,
    );

    Future<_GatedCompletionApi> runCompletion(SocketService socket) async {
      const chatId = 'socket-session-chat';
      const assistantId = 'socket-session-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>()..complete());
      final messages = <ChatMessage>[
        _user('socket-session-user', 'hello'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        socket: socket,
      );
      addTearDown(container.dispose);
      final runnerProvider = Provider<RequestCompletionRunner>(
        (ref) => ChatRequestCompletionRunner(ref),
      );
      await container
          .read(runnerProvider)
          .run(
            chatId: chatId,
            payload: const RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
            ).toJson(),
          );
      return api;
    }

    test('on a server that allows only polling, the polling session', () async {
      final server = await FakeEngineIoServer.start();
      addTearDown(server.close);
      final socket = SocketService(
        serverConfig: serverAt(server),
        allowWebsocketUpgrade: false,
      );
      addTearDown(socket.dispose);
      check(
        await socket.ensureConnected(timeout: const Duration(seconds: 5)),
      ).isTrue();

      final api = await runCompletion(socket);

      check(api.submittedSessionId).equals(server.socketIoSid);
      check(server.upgradeRequests).isEmpty();
    });

    test('none for a socket the server accepted without a handshake', () async {
      final server = await FakeEngineIoServer.start(
        webSocketUpgrade: FakeWebSocketUpgrade.acceptThenDrop,
        allowPolling: false,
      );
      addTearDown(server.close);
      final socket = SocketService(
        serverConfig: serverAt(server),
        websocketOnly: true,
      );
      addTearDown(socket.dispose);

      final api = await runCompletion(socket);

      check(server.upgradeRequests).isNotEmpty();
      check(api.completionCalls).equals(1);
      check(api.submittedSessionId).isNull();
    });
  });

  group('personal tool servers and terminals reach the completion request', () {
    late _OpenApiHost alpha;
    late _OpenApiHost beta;

    setUp(() async {
      alpha = await _OpenApiHost.start('Alpha');
      beta = await _OpenApiHost.start('Beta');
    });

    tearDown(() async {
      await alpha.close();
      await beta.close();
    });

    Map<String, dynamic> toolServer(
      String id,
      _OpenApiHost host, {
      required String key,
    }) => <String, dynamic>{
      'type': 'openapi',
      'url': host.url,
      'spec_type': 'url',
      'path': '/openapi.json',
      'auth_type': 'bearer',
      'key': key,
      'config': <String, dynamic>{'enable': true},
      'info': <String, dynamic>{'id': id, 'name': id},
    };

    Future<_GatedCompletionApi> runCompletion({
      required Map<String, dynamic> settings,
      List<String> toolIds = const <String>[],
      SocketService? socket,
      void Function()? onSend,
      PersonalConnectionsAccess personalConnections =
          const PersonalConnectionsAccess.allowed(),
      BackendConfigNotifier Function()? config,
    }) async {
      const chatId = 'personal-connections-chat';
      const assistantId = 'personal-connections-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>()..complete())
        ..settings = settings
        ..onSend = onSend;
      final messages = <ChatMessage>[
        _user('personal-connections-user', 'use my tools'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        socket: socket,
        personalConnections: personalConnections,
        extraOverrides: [
          if (config != null) backendConfigProvider.overrideWith(config),
        ],
      );
      addTearDown(container.dispose);
      if (config != null) {
        // The app reads the config at sign-in, long before a turn runs.
        container.read(backendConfigProvider);
        await Future<void>.delayed(Duration.zero);
      }
      final runnerProvider = Provider<RequestCompletionRunner>(
        (ref) => ChatRequestCompletionRunner(ref),
      );
      await container
          .read(runnerProvider)
          .run(
            chatId: chatId,
            payload: RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
              toolIds: toolIds,
            ).toJson(),
          );
      return api;
    }

    test(
      'a selection keeps its server after the list is edited and reordered',
      () async {
        final before = <dynamic>[
          toolServer('alpha', alpha, key: 'alpha-key'),
          toolServer('beta', beta, key: 'beta-old-key'),
        ];
        // The user selected beta while it was second.
        final selected = personalToolServerSelectionId(before, 1);
        // Beta was then given a new key and moved to the front.
        final api = await runCompletion(
          settings: <String, dynamic>{
            'ui': <String, dynamic>{
              'toolServers': <dynamic>[
                toolServer('beta', beta, key: 'beta-new-key'),
                before[0],
              ],
            },
          },
          toolIds: <String>[selected],
        );

        final sent = api.submittedToolServers!;
        check(sent).length.equals(1);
        check(sent.single['url']).equals(beta.url);
        check(sent.single['info']['title']).equals('Beta');
        check(beta.authorizations).deepEquals(<String?>['Bearer beta-new-key']);
        check(alpha.authorizations).isEmpty();
      },
    );

    test('nothing is sent or read while the server keeps them off', () async {
      // Open WebUI 0.12.4 ignores personal servers while Direct Integrations
      // is off, and Conduit would not run their tools.
      final servers = <dynamic>[toolServer('alpha', alpha, key: 'alpha-key')];
      final api = await runCompletion(
        settings: <String, dynamic>{
          'ui': <String, dynamic>{
            'toolServers': servers,
            'terminalServers': <dynamic>[
              <String, dynamic>{
                'url': beta.url,
                'key': 'terminal-key',
                'path': '/openapi.json',
                'auth_type': 'bearer',
                'enabled': true,
                'config': <String, dynamic>{},
              },
            ],
          },
        },
        toolIds: <String>[personalToolServerSelectionId(servers, 0)],
        personalConnections: const PersonalConnectionsAccess.blocked(
          PersonalConnectionsBlock.serverDisabled,
        ),
        config: _LoadedConfig.new,
      );

      check(api.submittedToolServers).isNull();
      check(alpha.authorizations).isEmpty();
      check(beta.authorizations).isEmpty();
    });

    test('a turn run before the config loads still sends them', () async {
      // A queued turn replayed at launch can run before the config is in, so
      // the refusal it reads then has not been decided.
      final servers = <dynamic>[toolServer('alpha', alpha, key: 'alpha-key')];
      final api = await runCompletion(
        settings: <String, dynamic>{
          'ui': <String, dynamic>{'toolServers': servers},
        },
        toolIds: <String>[personalToolServerSelectionId(servers, 0)],
        personalConnections: const PersonalConnectionsAccess.blocked(
          PersonalConnectionsBlock.serverDisabled,
        ),
        config: _LoadingConfig.new,
      );

      check(api.submittedToolServers!.single['url']).equals(alpha.url);
      check(alpha.authorizations).deepEquals(<String?>['Bearer alpha-key']);
    });

    test('a typed message leaves them out and keeps the selection', () async {
      const chatId = 'personal-connections-off-chat';
      const assistantId = 'personal-connections-off-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final servers = <dynamic>[toolServer('alpha', alpha, key: 'alpha-key')];
      final api = _GatedCompletionApi(Completer<void>()..complete())
        ..settings = <String, dynamic>{
          'ui': <String, dynamic>{'toolServers': servers},
        };
      final messages = <ChatMessage>[
        _user('personal-connections-off-user', 'use my tools'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        personalConnections: const PersonalConnectionsAccess.blocked(
          PersonalConnectionsBlock.serverDisabled,
        ),
        extraOverrides: [backendConfigProvider.overrideWith(_LoadedConfig.new)],
      );
      addTearDown(container.dispose);
      await container.read(backendConfigProvider.future);
      final selection = <String>[personalToolServerSelectionId(servers, 0)];
      container.read(selectedToolIdsProvider.notifier).set(selection);

      await sendMessageWithContainer(container, 'hello', null, selection);

      check(api.submittedToolServers).isNull();
      check(alpha.authorizations).isEmpty();
      // It applies again once the server offers personal connections.
      check(container.read(selectedToolIdsProvider)).deepEquals(selection);
    });

    test('a selection of a server that is gone sends no server', () async {
      final before = <dynamic>[
        <String, dynamic>{
          ...toolServer('x', alpha, key: 'k'),
          'info': <String, dynamic>{'name': 'x'},
        },
        <String, dynamic>{
          ...toolServer('y', beta, key: 'k'),
          'info': <String, dynamic>{'name': 'y'},
        },
      ];
      final selectedX = personalToolServerSelectionId(before, 0);
      // x was deleted, so y now sits at the position the selection recorded.
      final api = await runCompletion(
        settings: <String, dynamic>{
          'ui': <String, dynamic>{
            'toolServers': <dynamic>[before[1]],
          },
        },
        toolIds: <String>[selectedX],
      );

      check(api.submittedToolServers).isNull();
      check(alpha.authorizations).isEmpty();
      check(beta.authorizations).isEmpty();
    });

    test('a bare position from an older build never selects the keyless server now at that slot', () async {
      // `direct_server:0` was taken from a list whose first server has since
      // been deleted. Nothing shows which server it named, so the keyless
      // server that now sits at 0 must not be sent or contacted.
      const chatId = 'personal-connections-bare-chat';
      const assistantId = 'personal-connections-bare-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final replacement = <String, dynamic>{
        ...toolServer('y', beta, key: 'beta-key'),
        'info': <String, dynamic>{'name': 'y'},
      };
      final api = _GatedCompletionApi(Completer<void>()..complete())
        ..settings = <String, dynamic>{
          'ui': <String, dynamic>{
            'toolServers': <dynamic>[replacement],
          },
        };
      final messages = <ChatMessage>[
        _user('personal-connections-bare-user', 'use my tools'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      const selection = <String>['direct_server:0', 'calculator'];
      container.read(selectedToolIdsProvider.notifier).set(selection);

      await sendMessageWithContainer(container, 'hello', null, selection);

      check(api.submittedToolServers).isNull();
      check(beta.authorizations).isEmpty();
      check(container.read(selectedToolIdsProvider))
          .deepEquals(<String>['calculator']);
      check(container.read(personalSelectionNoticeProvider)).isNotEmpty();
    });

    test(
      'an unresolved selection is dropped and explained at the call',
      () async {
        const chatId = 'personal-connections-notice-chat';
        const assistantId = 'personal-connections-notice-assistant';
        await _seedChat(db, chatId, assistantId: assistantId);
        final api = _GatedCompletionApi(Completer<void>()..complete())
          ..settings = <String, dynamic>{
            'ui': <String, dynamic>{'toolServers': <dynamic>[]},
          };
        final messages = <ChatMessage>[
          _user('personal-connections-notice-user', 'use my tools'),
          _streamingAssistant(assistantId, ''),
        ];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api),
        );
        addTearDown(container.dispose);
        const selection = <String>['direct_server:gone-server', 'calculator'];
        container.read(selectedToolIdsProvider.notifier).set(selection);

        await sendMessageWithContainer(container, 'hello', null, selection);

        check(api.submittedToolServers).isNull();
        check(container.read(selectedToolIdsProvider))
            .deepEquals(<String>['calculator']);
        check(container.read(personalSelectionNoticeProvider))
            .deepEquals(<String>['gone-server']);
      },
    );

    test(
      'an enabled personal terminal carries its edited key and url',
      () async {
        final api = await runCompletion(
          settings: <String, dynamic>{
            'ui': <String, dynamic>{
              'terminalServers': <dynamic>[
                <String, dynamic>{
                  'url': alpha.url,
                  'key': 'terminal-new-key',
                  'path': '/openapi.json',
                  'auth_type': 'bearer',
                  'enabled': true,
                  'config': <String, dynamic>{},
                },
              ],
            },
            // A stale list from an older client must not be sent.
            'terminalServers': <dynamic>[
              <String, dynamic>{
                'url': beta.url,
                'key': 'terminal-old-key',
                'path': '/openapi.json',
                'enabled': true,
              },
            ],
          },
        );

        final sent = api.submittedToolServers!.single;
        check(sent['url']).equals(alpha.url);
        check(sent['key']).equals('terminal-new-key');
        check(sent['is_terminal']).equals(true);
        check(alpha.authorizations)
            .deepEquals(<String?>['Bearer terminal-new-key']);
        check(beta.authorizations).isEmpty();
      },
    );

    group(
      'the request admits what it sent for Open WebUI\'s tool callbacks',
      () {
        late _AdmissionRecordingSocketService socket;

        setUp(() => socket = _AdmissionRecordingSocketService());

        List<dynamic> twoServers() => <dynamic>[
          toolServer('alpha', alpha, key: 'alpha-key'),
          toolServer('beta', beta, key: 'beta-key'),
        ];

        test('a queued completion admits only the selected server, for its chat, message and session', () async {
          final before = twoServers();
          var admittedWhenSent = -1;
          final api = await runCompletion(
            settings: <String, dynamic>{
              'ui': <String, dynamic>{'toolServers': before},
            },
            toolIds: <String>[personalToolServerSelectionId(before, 1)],
            socket: socket,
            onSend: () => admittedWhenSent = socket.admissions.length,
          );

          // Recorded before the request left, so a callback cannot outrun it.
          check(admittedWhenSent).equals(1);
          check(api.submittedSessionId).equals('passive-socket');
          final admission = socket.admissions.single;
          check(admission.chatId).equals('personal-connections-chat');
          check(admission.messageId).equals('personal-connections-assistant');
          check(admission.sessionId).equals('passive-socket');
          final connection = admission.connections.single;
          check(connection.kind).equals(PersonalConnectionKind.toolServer);
          check(connection.identity).equals('beta');
          check(connection.url).equals(beta.url);
          check(connection.operations).deepEquals(<String>{'ping'});
          // The server that was configured but not selected is not admitted.
          check(api.submittedToolServers!.map((s) => s['url']))
              .deepEquals(<Object?>[beta.url]);
        });

        test('a terminal is admitted as a terminal, by its URL', () async {
          await runCompletion(
            settings: <String, dynamic>{
              'ui': <String, dynamic>{
                'terminalServers': <dynamic>[
                  <String, dynamic>{
                    'url': alpha.url,
                    'key': 'terminal-key',
                    'path': '/openapi.json',
                    'auth_type': 'bearer',
                    'enabled': true,
                    'config': <String, dynamic>{},
                  },
                ],
              },
            },
            socket: socket,
          );

          final connection = socket.admissions.single.connections.single;
          check(connection.kind).equals(PersonalConnectionKind.terminal);
          check(connection.identity).equals('url:${alpha.url}');
          check(connection.operations).deepEquals(<String>{'ping'});
        });

        test(
          'a request that sends no personal server admits nothing',
          () async {
            await runCompletion(
              settings: <String, dynamic>{
                'ui': <String, dynamic>{'toolServers': twoServers()},
              },
              socket: socket,
            );

            check(socket.admissions).isEmpty();
          },
        );

        test(
          'an inline send admits for the chat and message it posted',
          () async {
            const chatId = 'personal-connections-inline-chat';
            const assistantId = 'personal-connections-inline-assistant';
            await _seedChat(db, chatId, assistantId: assistantId);
            final before = twoServers();
            final api = _GatedCompletionApi(Completer<void>()..complete())
              ..settings = <String, dynamic>{
                'ui': <String, dynamic>{'toolServers': before},
              };
            final messages = <ChatMessage>[
              _user('personal-connections-inline-user', 'use my tools'),
              _streamingAssistant(assistantId, ''),
            ];
            final container = _container(
              db: db,
              active: _conversation(
                chatId,
                messages,
                ChatStorageKind.openWebUi,
              ),
              messages: messages,
              api: api,
              syncEngine: _PersistingSyncEngine(db, api),
              socket: socket,
            );
            addTearDown(container.dispose);
            final selection = <String>[
              personalToolServerSelectionId(before, 0),
            ];
            container.read(selectedToolIdsProvider.notifier).set(selection);

            await sendMessageWithContainer(container, 'hello', null, selection);

            final admission = socket.admissions.single;
            check(admission.chatId).equals(chatId);
            check(admission.messageId).equals(api.assistantMessageId!);
            check(admission.sessionId).equals(api.submittedSessionId);
            check(admission.connections.single.identity).equals('alpha');
            check(admission.connections.single.url).equals(alpha.url);
          },
        );

        test('a headless completion admits for the chat it runs in', () async {
          const chatId = 'personal-connections-headless-chat';
          const assistantId = 'personal-connections-headless-assistant';
          await _seedChat(db, chatId, assistantId: assistantId);
          final before = twoServers();
          final api = _GatedCompletionApi(Completer<void>()..complete())
            ..settings = <String, dynamic>{
              'ui': <String, dynamic>{'toolServers': before},
            };
          final foregroundMessages = <ChatMessage>[
            _user('foreground-user', 'different chat'),
          ];
          final container = _container(
            db: db,
            active: _conversation(
              'foreground-chat',
              foregroundMessages,
              ChatStorageKind.openWebUi,
            ),
            messages: foregroundMessages,
            api: api,
            syncEngine: _PersistingSyncEngine(db, api),
            socket: socket,
          );
          addTearDown(container.dispose);
          final runnerProvider = Provider<RequestCompletionRunner>(
            (ref) => ChatRequestCompletionRunner(ref),
          );

          await container
              .read(runnerProvider)
              .run(
                chatId: chatId,
                payload: RequestCompletionPayload(
                  assistantMessageId: assistantId,
                  model: 'model-1',
                  toolIds: <String>[personalToolServerSelectionId(before, 1)],
                ).toJson(),
              );

          final admission = socket.admissions.single;
          check(admission.chatId).equals(chatId);
          check(admission.messageId).equals(assistantId);
          check(admission.sessionId).equals('passive-socket');
          check(admission.connections.single.identity).equals('beta');
        });
      },
    );
  });

  test('a resumed completion stopped while its chat is assembled sends no '
      'request, and its answer ends stopped', () async {
    const chatId = 'resumed-stopped-chat';
    const assistantId = 'resumed-stopped-assistant';
    await _seedChat(db, chatId, assistantId: assistantId);
    // Long enough that the chat is assembled on a worker, held here.
    final question = 'Which beans grow best by the fence? ' * 1500;
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'resumed-stopped-user',
            chatId: chatId,
            role: 'user',
            content: question,
            createdAt: 1,
            orderIndex: 0,
            payload: jsonEncode(<String, dynamic>{
              'id': 'resumed-stopped-user',
              'role': 'user',
              'content': question,
              'timestamp': 1,
            }),
          ),
        );
    final payload = const RequestCompletionPayload(
      assistantMessageId: assistantId,
      model: 'model-1',
    ).toJson();
    // Claimed after a restart: no send of it is registered in this run.
    await db
        .into(db.outboxOps)
        .insert(
          OutboxOpsCompanion.insert(
            kind: OutboxKind.requestCompletion.name,
            chatId: const Value(chatId),
            payload: Value(jsonEncode(payload)),
            status: const Value(OutboxStatus.inFlight),
          ),
        );
    final worker = _HeldWorker();
    final api = _GatedCompletionApi(Completer<void>()..complete());
    final onScreen = <ChatMessage>[_user('other-user', 'Another chat')];
    final container = _container(
      db: db,
      active: _conversation(
        'another-chat',
        onScreen,
        ChatStorageKind.openWebUi,
      ),
      messages: onScreen,
      api: api,
      syncEngine: _PersistingSyncEngine(db, api),
      extraOverrides: [
        workerManagerProvider.overrideWithValue(WorkerManager(worker: worker)),
      ],
    );
    addTearDown(container.dispose);
    final runnerProvider = Provider<RequestCompletionRunner>(
      (ref) => ChatRequestCompletionRunner(ref),
    );

    final running = container
        .read(runnerProvider)
        .run(chatId: chatId, payload: payload);
    await worker.asked.future;
    // Stop: with no send registered its abort finds nothing, and its write
    // marks the op.
    api.cancelStreamingMessage(assistantId);
    await container
        .read(chatLocksProvider)
        .runExclusive(
          chatId,
          () => db.chatsDao.cancelPendingCompletion(chatId),
        );
    worker.release.complete();
    await running;

    check(api.completionCalls).equals(0);
    final answer = await db.messagesDao.getMessage(chatId, assistantId);
    check((jsonDecode(answer!.payload) as Map<String, dynamic>)['isStreaming'])
        .equals(false);
  });

  test('a queued turn kept beside the branch the chat shows sends its own '
      'question and history, and the chat keeps showing that branch', () async {
    const chatId = 'branch-chat';
    // q1 → a1 → q2 → a2 is shown; the queued turn qq → qa follows a1.
    final rows = <(String, String, String?, String)>[
      ('q1', 'user', null, 'Sow the basil?'),
      ('a1', 'assistant', 'q1', 'Thinly.'),
      ('q2', 'user', 'a1', 'And the mint, on the shown branch?'),
      ('a2', 'assistant', 'q2', 'In a pot.'),
      ('qq', 'user', 'a1', 'And the sage, queued here?'),
      ('qa', 'assistant', 'qq', ''),
    ];
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: chatId,
            title: 'Herbs',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
            currentMessageId: const Value('a2'),
            blobMeta: Value(
              jsonEncode(<String, dynamic>{
                'blobHadHistory': true,
                'historyHadMessages': true,
                'historyHadCurrentId': true,
              }),
            ),
          ),
        );
    for (final (index, (id, role, parent, content)) in rows.indexed) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: chatId,
              parentId: Value(parent),
              role: role,
              content: content,
              model: Value(role == 'assistant' ? 'model-1' : null),
              createdAt: index + 1,
              orderIndex: index,
              payload: jsonEncode(<String, dynamic>{
                'id': id,
                'role': role,
                'parentId': parent,
                'childrenIds': [
                  for (final (child, _, childParent, _) in rows)
                    if (childParent == id) child,
                ],
                'content': content,
                if (role == 'assistant') 'model': 'model-1',
                'timestamp': index + 1,
                if (id == 'qa') 'isStreaming': true,
              }),
            ),
          );
    }
    final api = _GatedCompletionApi(Completer<void>()..complete());
    final onScreen = <ChatMessage>[_user('other-user', 'Another chat')];
    final container = _container(
      db: db,
      active: _conversation(
        'another-chat',
        onScreen,
        ChatStorageKind.openWebUi,
      ),
      messages: onScreen,
      api: api,
      syncEngine: _PersistingSyncEngine(db, api),
    );
    addTearDown(container.dispose);
    final runnerProvider = Provider<RequestCompletionRunner>(
      (ref) => ChatRequestCompletionRunner(ref),
    );

    await container
        .read(runnerProvider)
        .run(
          chatId: chatId,
          payload: const RequestCompletionPayload(
            assistantMessageId: 'qa',
            model: 'model-1',
          ).toJson(),
        );

    check(api.completionCalls).equals(1);
    check(api.submittedUserMessage?['id']).equals('qq');
    check(api.submittedUserMessage?['parentId']).equals('a1');
    check(api.submittedUserMessage?['content'])
        .equals('And the sage, queued here?');
    check((await db.chatsDao.getChat(chatId))!.currentMessageId).equals('a2');
  });

  test('an earlier queued turn in the open chat sends its own question, not '
      'one sent after it', () async {
    const chatId = 'chained-chat';
    const assistantId = 'first-answer';
    await _seedChat(db, chatId, withHistory: true);
    await seedFollowedAnswer(db, chatId, assistantId);
    final api = _GatedCompletionApi(Completer<void>()..complete());
    final messages = <ChatMessage>[
      _user('first-question', 'Sow the basil?'),
      _streamingAssistant(assistantId, ''),
      _user('second-question', 'And the mint?'),
      _streamingAssistant('second-answer', '').copyWith(isStreaming: false),
    ];
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: _PersistingSyncEngine(db, api),
    );
    addTearDown(container.dispose);
    final runnerProvider = Provider<RequestCompletionRunner>(
      (ref) => ChatRequestCompletionRunner(ref),
    );

    await container
        .read(runnerProvider)
        .run(
          chatId: chatId,
          payload: const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
          ).toJson(),
        );

    check(api.completionCalls).equals(1);
    check(api.submittedUserMessage?['id']).equals('first-question');
  });

  test('completion runner preserves voice mode for a live request', () async {
    const chatId = 'voice-live-chat';
    const assistantId = 'voice-live-assistant';
    await _seedChat(db, chatId, assistantId: assistantId);
    final api = _GatedCompletionApi(Completer<void>()..complete());
    final messages = <ChatMessage>[
      _user('voice-live-user', 'hello by voice'),
      _streamingAssistant(assistantId, ''),
    ];
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: _PersistingSyncEngine(db, api),
    );
    addTearDown(container.dispose);
    final runnerProvider = Provider<RequestCompletionRunner>(
      (ref) => ChatRequestCompletionRunner(ref),
    );

    await container
        .read(runnerProvider)
        .run(
          chatId: chatId,
          payload: const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            isVoiceMode: true,
          ).toJson(),
        );

    check(api.submittedVoiceMode).equals(true);
  });

  test(
    'completion runner preserves voice mode for a headless request',
    () async {
      const chatId = 'voice-headless-chat';
      const assistantId = 'voice-headless-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>()..complete());
      final foregroundMessages = <ChatMessage>[
        _user('foreground-user', 'different chat'),
      ];
      final container = _container(
        db: db,
        active: _conversation(
          'foreground-chat',
          foregroundMessages,
          ChatStorageKind.openWebUi,
        ),
        messages: foregroundMessages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      final runnerProvider = Provider<RequestCompletionRunner>(
        (ref) => ChatRequestCompletionRunner(ref),
      );

      await container
          .read(runnerProvider)
          .run(
            chatId: chatId,
            payload: const RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
              isVoiceMode: true,
            ).toJson(),
          );

      check(api.submittedVoiceMode).equals(true);
    },
  );

  test(
    'Open WebUI direct send uses the server pipeline and upstream wire model',
    () async {
      const chatId = 'openwebui-direct-chat';
      await _seedChat(db, chatId);
      final releasePost = Completer<void>()..complete();
      final api = _GatedCompletionApi(releasePost);
      final socket = _CountingPassiveSocketService();
      final syncEngine = _PersistingSyncEngine(db, api);
      final profile = DirectConnectionProfile(
        id: 'openwebui-profile',
        name: 'Server direct connection',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example.test/v1',
        modelIdPrefix: 'server-prefix',
      );
      final registry = DirectModelRegistry();
      final selectedModel = registry
          .replaceProfileModels(
            profile,
            <DirectRemoteModel>[
              DirectRemoteModel(id: 'provider/model', name: 'Provider model'),
            ],
            source: DirectModelSource.openWebUi,
            openWebUiUrlIndex: 3,
          )
          .single;
      final nativeAdapter = _CountingDirectAdapter();
      final messages = <ChatMessage>[_user('existing-user', 'Existing turn')];
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          activeConversationProvider.overrideWith(
            () => _SeededActive(
              _conversation(chatId, messages, ChatStorageKind.openWebUi),
            ),
          ),
          chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
          apiServiceProvider.overrideWithValue(api),
          selectedModelProvider.overrideWithValue(selectedModel),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(socket),
          temporaryChatEnabledProvider.overrideWith(_FalseTemporaryChat.new),
          webSearchEnabledProvider.overrideWith(_FalseWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(
            _FalseImageGeneration.new,
          ),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
          selectedFilterIdsProvider.overrideWithValue(const <String>[]),
          selectedTerminalIdProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(() => syncEngine),
          directModelRegistryProvider.overrideWithValue(registry),
          effectiveDirectConnectionProfilesFutureProvider.overrideWith(
            (ref) async => <DirectConnectionProfile>[profile],
          ),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([nativeAdapter]),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(chatMessagesProvider.notifier).setMessages(messages);

      await sendMessageWithContainer(container, 'Use the server relay', null);

      check(api.completionCalls).equals(1);
      check(api.submittedModel).equals('server-prefix.provider/model');
      check(api.submittedSessionId).equals('passive-socket');
      final modelItem = api.submittedModelItem!;
      check(modelItem['id'] as String).equals('server-prefix.provider/model');
      check(modelItem['direct'] as bool).isTrue();
      check(modelItem['urlIdx'] as int).equals(3);
      check(modelItem['openai'] as Map<String, dynamic>)
          .deepEquals(<String, dynamic>{'id': 'provider/model'});
      check(modelItem['connection_type'] as String).equals('external');
      check((api.submittedUserMessage!['models'] as List).cast<String>())
          .contains('server-prefix.provider/model');
      check(nativeAdapter.completionCalls).equals(0);
      await checkConnectionNote(db, chatId, 'server-prefix.provider/model', profile);
    },
  );

  test('a completion refused with 401 checks the session instead of '
      'reloading it', () async {
    // Open WebUI 0.12 hands back a provider's own 401 or 403, such as a bad
    // upstream API key, as well as its own for an ended session.
    const chatId = 'provider-rejected-chat';
    await _seedChat(db, chatId);
    final api = _GatedCompletionApi(Completer<void>())
      ..onSend = () => throw const ChatCompletionHttpException(
        401,
        'Incorrect API key provided',
      );
    final syncEngine = _PersistingSyncEngine(db, api);
    final messages = <ChatMessage>[_user('user-existing', 'History')];
    var authBuilds = 0;
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: syncEngine,
      extraOverrides: [
        authStateManagerProvider.overrideWith(
          () => _CountingAuthStateManager(() => authBuilds++),
        ),
      ],
    );
    addTearDown(container.dispose);
    final authSub = container.listen(authStateManagerProvider, (_, _) {});
    addTearDown(authSub.close);
    await container.read(authStateManagerProvider.future);

    await sendMessageWithContainer(container, 'A new turn', null);
    await Future<void>.delayed(Duration.zero);

    check(api.completionCalls).equals(1);
    check(container.read(chatMessagesProvider).last.error).isNotNull();
    check(authBuilds).equals(1);
    // The session endpoint is asked once; its refusal, not this one, would
    // end the session through the auth interceptor.
    check(api.sessionChecks).equals(1);
  });

  group('a queued completion the server refuses', () {
    // Open WebUI refuses a completion request outright for a model it does
    // not have (400 "Model not found"), and passes a provider's own error
    // status through when it answers inline. Nothing reached a model, so
    // there is nothing to pull: the answer ends with the server's words, and
    // the op parks instead of sending the same refused request again.
    const chatId = 'refused-queued-chat';
    const assistantId = 'refused-queued-assistant';

    Future<Map<String, dynamic>> storedAnswer() async {
      final row = await db.messagesDao.getMessage(chatId, assistantId);
      return jsonDecode(row!.payload) as Map<String, dynamic>;
    }

    // A failed relay to one of the user's devices, in Open WebUI's own
    // words, may have run there or never reached it. Either way the outbox
    // must not send it again by itself.
    for (final (status, detail, words, relay)
        in const <(int, String, String?, TetherRelayFailure?)>[
          (400, 'Model not found', 'Model not found', null),
          (
            503,
            'Tether service is unavailable.',
            'Tether service is unavailable.',
            TetherRelayFailure.unavailable,
          ),
          (
            429,
            'Tether has too many active operations.',
            'Tether has too many active operations.',
            TetherRelayFailure.busy,
          ),
          // A body is not words to show.
          (
            502,
            '{"error": "Tether connection interrupted: Connection lost. The '
                'operation may have completed. Check its result before '
                'trying again; do not automatically repeat it.", "code": '
                '"tether_interrupted", "outcome": "unknown", "retryable": '
                'false}',
            null,
            TetherRelayFailure.interrupted,
          ),
        ]) {
      test('ends the open answer with the server\'s words ($status)', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final api = _GatedCompletionApi(Completer<void>())
          ..onSend = () => throw ChatCompletionHttpException(status, detail);
        final syncEngine = _PersistingSyncEngine(db, api);
        final messages = <ChatMessage>[
          _user('refused-user', 'Ask a model the server lacks'),
          _streamingAssistant(assistantId, ''),
        ];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: syncEngine,
        );
        addTearDown(container.dispose);

        await check(
          runQueuedCompletion(
            container,
            chatId: chatId,
            assistantMessageId: assistantId,
            model: 'model-1',
          ),
        ).throws<SyncTerminalException>();

        check(api.completionCalls).equals(1);
        final answer = container.read(chatMessagesProvider).last;
        check(answer.id).equals(assistantId);
        check(answer.isStreaming).isFalse();
        final shown = answer.error?.content;
        check(shown).isNotNull();
        if (words != null) check(shown!).contains(words);
        check(
          assistantMessageBlocks(
            answer,
          ).whereType<AssistantErrorBlock>().single.relayFailure,
        ).equals(relay);
        final stored = await storedAnswer();
        check(stored['isStreaming']).equals(false);
        final storedError = stored['error'] as Map<String, dynamic>;
        check(storedError['content']).equals(shown);
        check(storedError['tetherRelay']).equals(relay?.name);
        check(syncEngine.pulls).equals(0);
        check(api.sessionChecks).equals(0);
      });
    }

    test('a turn whose parent the server no longer has (409) reads its '
        'chat again, and its failure shows no exception text', () async {
      // Open WebUI answers 409 when the message a turn follows was deleted
      // meanwhile, from another window or device.
      await _seedChat(db, chatId, assistantId: assistantId, withHistory: true);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHttpException(
          409,
          'Parent message no longer exists.',
        );
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[
        _user('stale-user', 'Follow up on a deleted answer'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);

      Object? refused;
      try {
        await runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        );
      } on SyncTerminalException catch (error) {
        refused = error;
      }

      check(refused).isNotNull();
      check(syncEngine.pulls).equals(1);
      // No words of the server's on the answer, shown or stored: its notice
      // and Remove say what there is to say.
      final answer = container.read(chatMessagesProvider).last;
      check(answer.isStreaming).isFalse();
      check(answer.error).isNull();
      check((await storedAnswer())['error']).isNull();
      // What the outbox keeps of the failure, and the queued answer shows.
      final parked = OutboxOp(
        seq: 1,
        kind: OutboxKind.requestCompletion.name,
        chatId: chatId,
        payload: jsonEncode({'assistantMessageId': assistantId}),
        status: OutboxStatus.failed,
        attempts: 1,
        lastError: refused.toString(),
      );
      final shown = queuedCompletionDisplayOf(parked, isOnline: true);
      check(shown).isNotNull()
        ..has((d) => d.lastError, 'lastError').isNull()
        // Sent again it would be refused again: only Remove is offered.
        ..has((d) => d.parentGone, 'parentGone').isTrue();
    });

    test('a 409 in a chat whose copy has no history leaves the turn shown '
        'as it is, and reads nothing', () async {
      // Such a copy (only a top-level messages list) shows none of this
      // device's rows; Open WebUI refuses every turn there.
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHttpException(
          409,
          'Parent message no longer exists.',
        );
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[
        _user('legacy-user', 'Ask in a chat from another client'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);

      await check(
        runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      ).throws<SyncTerminalException>();

      check(syncEngine.pulls).equals(0);
      check([for (final m in container.read(chatMessagesProvider)) m.id])
          .deepEquals(['legacy-user', assistantId]);
      check(container.read(chatMessagesProvider).last)
        ..has((m) => m.isStreaming, 'isStreaming').isFalse()
        ..has((m) => m.error, 'error').isNull();
      check(await db.messagesDao.getMessage(chatId, assistantId)).isNotNull();
    });

    test('a 409 whose account was switched while its refusal was stored asks '
        'the new server nothing', () async {
      await _seedChat(db, chatId, assistantId: assistantId, withHistory: true);
      final sent = Completer<void>();
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () {
          sent.complete();
          throw const ChatCompletionHttpException(
            409,
            'Parent message no longer exists.',
          );
        };
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[
        _user('stale-user', 'Follow up on a deleted answer'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
        extraOverrides: [
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_signInEpochProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      // The chat's lock is held while the refusal waits to be stored; the
      // account changes before it is let go.
      final release = Completer<void>();
      final held = container.read(chatLocksProvider).runExclusive(
        chatId,
        () async {
          await release.future;
          container.read(_signInEpochProvider.notifier).rotate();
        },
      );

      final run = runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        model: 'model-1',
      );
      await sent.future;
      release.complete();
      await held;
      await check(run).throws<SyncTerminalException>();

      check(syncEngine.pulls).equals(0);
    });

    test('a 409 whose account was switched while its chat was looked at asks '
        'the new server nothing', () async {
      final reads = ReadTap('chats');
      await db.close();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      await _seedChat(db, chatId, assistantId: assistantId, withHistory: true);
      final api = _GatedCompletionApi(Completer<void>());
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[
        _user('stale-user', 'Follow up on a deleted answer'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
        extraOverrides: [
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_signInEpochProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      // Refused once the refusal is stored; the account changes as the
      // chat's stored copy is read.
      api.onSend = () {
        reads.onRead = () =>
            container.read(_signInEpochProvider.notifier).rotate();
        throw const ChatCompletionHttpException(
          409,
          'Parent message no longer exists.',
        );
      };

      await check(
        runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      ).throws<SyncTerminalException>();

      check(reads.onRead).isNull();
      check(syncEngine.pulls).equals(0);
    });

    test('ends a chat that is not open in its stored copy', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHttpException(
          500,
          'The model failed on purpose.',
        );
      final syncEngine = _PersistingSyncEngine(db, api);
      final onScreen = <ChatMessage>[_user('other-user', 'Another chat')];
      final container = _container(
        db: db,
        active: _conversation(
          'another-chat',
          onScreen,
          ChatStorageKind.openWebUi,
        ),
        messages: onScreen,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      final history = <ChatMessage>[
        _user('refused-user', 'Ask a failing model'),
        _streamingAssistant(assistantId, ''),
      ];

      await check(
        runHeadlessCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          messages: history,
          conversation: _conversation(
            chatId,
            history,
            ChatStorageKind.openWebUi,
          ),
          model: 'model-1',
        ),
      ).throws<SyncTerminalException>();

      final stored = await storedAnswer();
      check(stored['isStreaming']).equals(false);
      check((stored['error'] as Map<String, dynamic>)['content'] as String)
          .contains('The model failed on purpose.');
      // The chat on screen is someone else's business.
      check(_snapshot(container.read(chatMessagesProvider)))
          .equals(_snapshot(onScreen));
    });

    for (final (viaTether, relay, later) in <(bool, String?, bool)>[
      (true, 'interrupted', false),
      (false, null, false),
      // The run that sent it ended once the server had it (the app was
      // closed), before its answer landed; the op's next run collects it.
      (true, 'interrupted', true),
      (false, null, true),
    ]) {
      test('a turn finished without a stream reads the error the server '
          'saved with what its answer recorded (${viaTether ? 'asked of a '
                    'device' : 'another model'}'
          '${later ? ', a later run' : ''})', () async {
        // As the turn was admitted: the answer's row records whether one of
        // the user's devices was asked. No model list is read.
        await _seedChat(
          db,
          chatId,
          assistantId: assistantId,
          viaTether: viaTether,
        );
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final syncEngine = _PersistingSyncEngine(
          db,
          api,
          landedError: const ChatMessageError(
            content: 'Open WebUI: Server Connection Error',
          ),
        );
        final onScreen = <ChatMessage>[_user('other-user', 'Another chat')];
        final container = _container(
          db: db,
          active: _conversation(
            'another-chat',
            onScreen,
            ChatStorageKind.openWebUi,
          ),
          messages: onScreen,
          api: api,
          syncEngine: syncEngine,
        );
        addTearDown(container.dispose);
        final history = <ChatMessage>[
          _user('relay-user', 'Ask the device'),
          _streamingAssistant(assistantId, '').copyWith(
            metadata: <String, dynamic>{
              if (viaTether) kCompletionViaTetherKey: true,
            },
          ),
        ];

        if (later) {
          api.assistantMessageId = assistantId;
          await beginOpenWebUiCompletionSubmission(
            container,
            owner: captureOpenWebUiCompletionOwner(
              container,
              chatId: chatId,
              database: db,
              api: api,
            ),
            assistantMessageId: assistantId,
          );
          await container
              .read(
                Provider<RequestCompletionRunner>(
                  (ref) => ChatRequestCompletionRunner(
                    ref,
                    recoveryAttempts: 1,
                    recoveryDelay: Duration.zero,
                  ),
                ),
              )
              .run(
                chatId: chatId,
                payload: const RequestCompletionPayload(
                  assistantMessageId: assistantId,
                  model: 'model-1',
                ).toJson(),
              );
          check(api.completionCalls).equals(0);
        } else {
          await runHeadlessCompletion(
            container,
            chatId: chatId,
            assistantMessageId: assistantId,
            messages: history,
            conversation: _conversation(
              chatId,
              history,
              ChatStorageKind.openWebUi,
            ),
            model: 'model-1',
          );
        }

        final stored = await storedAnswer();
        check((stored['error'] as Map<String, dynamic>)['tetherRelay'])
            .equals(relay);
      });
    }

    test('leaves a gateway\'s failure to the next attempt', () async {
      // A proxy in front of the server answers 502-504 while the server is
      // out of reach, and the same request may pass a moment later: the
      // outbox sends it again, as before, and the answer stays open.
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () =>
            throw const ChatCompletionHttpException(503, 'Service Unavailable');
      final syncEngine = _PersistingSyncEngine(db, api);
      final messages = <ChatMessage>[
        _user('refused-user', 'Ask while the proxy is down'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);

      await check(
        runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      ).throws<ChatCompletionHttpException>();

      final answer = container.read(chatMessagesProvider).last;
      check(answer.isStreaming).isTrue();
      check(answer.error).isNull();
      final stored = await storedAnswer();
      check(stored['error']).isNull();
    });

    test('checks the session when the refusal may be the session\'s', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHttpException(
          401,
          'Incorrect API key provided',
        );
      final syncEngine = _PersistingSyncEngine(db, api);
      final messages = <ChatMessage>[
        _user('refused-user', 'Ask with a bad provider key'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);

      await check(
        runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      ).throws<SyncTerminalException>();
      await Future<void>.delayed(Duration.zero);

      check(container.read(chatMessagesProvider).last.error?.failure?.words)
          .equals('Incorrect API key provided');
      check(api.sessionChecks).equals(1);
    });
  });

  test('the outbox pushes chats only for the database the session owns', () {
    final api = _WireCompletionApi();
    final container = _container(
      db: db,
      active: null,
      messages: const <ChatMessage>[],
      api: api,
      syncEngine: _PersistingSyncEngine(db, api),
    );
    addTearDown(container.dispose);
    final another = AppDatabase(NativeDatabase.memory());
    addTearDown(another.close);
    final client = container.read(syncApiClientProvider)!;

    check(client.ownedBy(db)).isNotNull();
    check(client.ownedBy(another)).isNull();
  });

  group('a queued completion the server holds behind a running reply', () {
    // Open WebUI 0.13.4 keeps a message sent while a reply in its chat is
    // still running ({queued: true}, no task), and answers it under new ids
    // once that reply ends. The empty answer the outbox pushed beforehand
    // would make the held message look answered, so the server never would.
    const chatId = 'held-chat';
    const userId = 'held-user';
    const assistantId = 'held-assistant';

    Future<void> seedTurn() async {
      await _seedChat(db, chatId, assistantId: assistantId);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: userId,
              chatId: chatId,
              role: 'user',
              content: 'Say the word: heron',
              createdAt: 1,
              orderIndex: 0,
              payload: jsonEncode(<String, dynamic>{
                'id': userId,
                'role': 'user',
                'content': 'Say the word: heron',
                'timestamp': 1,
              }),
            ),
          );
    }

    Future<Map<String, dynamic>?> storedMessage(String id) async {
      final row = await db.messagesDao.getMessage(chatId, id);
      return row == null
          ? null
          : jsonDecode(row.payload) as Map<String, dynamic>;
    }

    test('keeps the question waiting and records no answer', () async {
      await seedTurn();
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      final syncEngine = _PersistingSyncEngine(db, api);
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);

      // Settled, not thrown: the outbox must not send it again.
      await runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        model: 'model-1',
      );

      check(api.completionCalls).equals(1);
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList()).deepEquals([userId]);
      check(shown.single.isHeldByServer).isTrue();
      check(await storedMessage(assistantId)).isNull();
      check((await storedMessage(userId))!['meta']).isA<Map>().deepEquals({
        'status': 'pending',
      });
      check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
    });

    test('a chat that is not open keeps it waiting too', () async {
      await seedTurn();
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      final syncEngine = _PersistingSyncEngine(db, api);
      final onScreen = <ChatMessage>[_user('other-user', 'Another chat')];
      final container = _container(
        db: db,
        active: _conversation(
          'another-chat',
          onScreen,
          ChatStorageKind.openWebUi,
        ),
        messages: onScreen,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      final history = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];

      await runHeadlessCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        messages: history,
        conversation: _conversation(chatId, history, ChatStorageKind.openWebUi),
        model: 'model-1',
      );

      check(await storedMessage(assistantId)).isNull();
      check((await storedMessage(userId))!['meta']).isA<Map>().deepEquals({
        'status': 'pending',
      });
      check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
      check(_snapshot(container.read(chatMessagesProvider)))
          .equals(_snapshot(onScreen));
    });

    DioException deleteFailure({int? status, bool proxy = false}) {
      final request = RequestOptions(
        path: '/api/v1/chats/$chatId/messages/$assistantId',
      );
      return DioException(
        requestOptions: request,
        type: status == null
            ? DioExceptionType.connectionError
            : DioExceptionType.badResponse,
        response: status == null
            ? null
            : Response<Object?>(
                requestOptions: request,
                statusCode: status,
                data: proxy ? null : {'detail': 'Not Found'},
              ),
      );
    }

    Future<List<Object?>> heldDeletes() async => [
      for (final op in await db.outboxDao.pendingForChat(chatId))
        if (op.kind == OutboxKind.deleteMessages.name)
          (jsonDecode(op.payload) as Map)[kDeleteMessagesIdsKey],
    ];

    // Queues the turn's op; each attempt reads it as the drainer does.
    Future<Future<Map<String, dynamic>> Function()> queue(
      RequestCompletionPayload payload,
    ) async {
      final seq = await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chatId,
        payload: payload.toJson(),
      );
      return () async =>
          jsonDecode((await db.outboxDao.opBySeq(seq))!.payload)
              as Map<String, dynamic>;
    }

    for (final (how, status) in [('offline', null), ('a proxy', 404)]) {
      test('an empty answer not deleted yet ($how) is deleted '
          'later, and the question still waits', () async {
        await seedTurn();
        final api = _GatedCompletionApi(Completer<void>())
          ..deleteFailures.add(deleteFailure(status: status, proxy: true))
          ..onSend = () => throw const ChatCompletionHeld();
        final drains = <String>[];
        final messages = <ChatMessage>[
          _user(userId, 'Say the word: heron'),
          _streamingAssistant(assistantId, ''),
        ];
        final engine = _OrderedDrainSyncEngine(db, api, drains);
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: engine,
        );
        addTearDown(container.dispose);

        await runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        );
        await engine.drained.future;

        check(api.completionCalls).equals(1);
        final shown = container.read(chatMessagesProvider);
        check(shown.map((m) => m.id).toList()).deepEquals([userId]);
        check(shown.single.isHeldByServer).isTrue();
        check(await storedMessage(assistantId)).isNull();
        check(api.deletedMessages).isEmpty();
        check(await heldDeletes()).deepEquals([
          [assistantId],
        ]);
        check(drains).deepEquals(['drain']);
      });
    }

    test('an empty answer already gone from the server is not deleted '
        'again', () async {
      await seedTurn();
      final api = _GatedCompletionApi(Completer<void>())
        ..deleteFailures.add(deleteFailure(status: 404))
        ..onSend = () => throw const ChatCompletionHeld();
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);

      await runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        model: 'model-1',
      );

      check(container.read(chatMessagesProvider).single.isHeldByServer)
          .isTrue();
      check(await heldDeletes()).isEmpty();
    });

    // Another device regenerated the question meanwhile: its answer is the
    // empty answer's sibling, which the copy keeps among its versions.
    test('a copy read straight from the server keeps a question another '
        'device answered unheld', () async {
      await seedTurn();
      await db.outboxDao.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: [assistantId],
        },
      );
      final api = _ServerChatApi(assistantId, {
        userId: _historyEntry(
          userId,
          'user',
          'Say the word: heron',
          childrenIds: ['answer-earlier', 'answer-elsewhere', assistantId],
        ),
        'answer-earlier': _historyEntry(
          'answer-earlier',
          'assistant',
          'egret',
          parentId: userId,
        ),
        'answer-elsewhere': _historyEntry(
          'answer-elsewhere',
          'assistant',
          'heron',
          parentId: userId,
          model: 'model-2',
        ),
        assistantId: _historyEntry(
          assistantId,
          'assistant',
          '',
          parentId: userId,
          done: false,
        ),
      });
      final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
      );
      addTearDown(container.dispose);

      final refreshed = await pullChatOrFetch(container, chatId);

      // The server's newest answer shows in the empty one's place, as Open
      // WebUI makes its parent's last child current once the delete lands.
      check(refreshed!.messages.map((m) => m.id).toList())
          .deepEquals([userId, 'answer-elsewhere']);
      check(refreshed.messages.first.isHeldByServer).isFalse();
      final answer = refreshed.messages.last;
      check(answer.role).equals('assistant');
      check(answer.content).equals('heron');
      check(answer.model).equals('model-2');
      check(answer.isStreaming).isFalse();
      check(answer.versions.map((v) => v.id)).deepEquals(['answer-earlier']);
    });

    // The empty answer regenerates answer-1, which a later turn follows. That
    // turn's question may wait on an empty answer of its own.
    for (final (label, laterAnswer) in [
      ('answered', 'answer-2'),
      ('waiting', 'empty-answer-2'),
    ]) {
      test('a copy read straight from the server keeps the turns below the '
          'answer shown in place of the empty one, $label', () async {
        await seedTurn();
        await db.outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {
            kDeleteMessagesIdsKey: [assistantId, 'empty-answer-2'],
          },
        );
        final api = _ServerChatApi(assistantId, {
          userId: _historyEntry(
            userId,
            'user',
            'Name a bird',
            childrenIds: ['answer-1', assistantId],
          ),
          'answer-1': _historyEntry(
            'answer-1',
            'assistant',
            'heron',
            parentId: userId,
            childrenIds: ['question-2'],
          ),
          'question-2': _historyEntry(
            'question-2',
            'user',
            'Another one',
            parentId: 'answer-1',
            childrenIds: [laterAnswer],
          ),
          laterAnswer: _historyEntry(
            laterAnswer,
            'assistant',
            laterAnswer == 'answer-2' ? 'egret' : '',
            parentId: 'question-2',
            done: laterAnswer == 'answer-2',
          ),
          assistantId: _historyEntry(
            assistantId,
            'assistant',
            '',
            parentId: userId,
            done: false,
          ),
        });
        final messages = <ChatMessage>[_user(userId, 'Name a bird')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
        );
        addTearDown(container.dispose);

        final refreshed = await pullChatOrFetch(container, chatId);

        final waits = laterAnswer != 'answer-2';
        check(refreshed!.messages.map((m) => m.id).toList()).deepEquals([
          userId,
          'answer-1',
          'question-2',
          if (!waits) 'answer-2',
        ]);
        check([
          for (final m in refreshed.messages)
            if (m.isHeldByServer) m.id,
        ]).deepEquals([if (waits) 'question-2']);
      });
    }

    test('a copy read straight from the server leaves the empty answer out of '
        'the versions of an answer it keeps', () async {
      await seedTurn();
      await db.outboxDao.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: [assistantId],
        },
      );
      final api = _ServerCopyApi([
        _user(userId, 'Say the word: heron'),
        ChatMessage(
          id: 'answer-elsewhere',
          role: 'assistant',
          content: 'heron',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
          versions: [
            ChatMessageVersion(
              id: assistantId,
              content: '',
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
            ),
          ],
        ),
      ]);
      final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
      );
      addTearDown(container.dispose);

      final refreshed = await pullChatOrFetch(container, chatId);

      check(refreshed!.messages.map((m) => m.id).toList())
          .deepEquals([userId, 'answer-elsewhere']);
      check(refreshed.messages.last.versions).isEmpty();
    });

    // A delete that lands while the read is out leaves no op behind, but the
    // copy that read returns may still hold the empty answer.
    for (final (label, landsDuringRead) in [
      ('while its delete waits', false),
      ('when its delete lands during the read', true),
    ]) {
      test('a copy read straight from the server leaves the empty answer out '
          '$label', () async {
        await seedTurn();
        final seq = await db.outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {
            kDeleteMessagesIdsKey: [assistantId],
          },
        );
        final api = _ServerCopyApi([
          _user(userId, 'Say the word: heron'),
          _streamingAssistant(assistantId, ''),
        ]);
        if (landsDuringRead) {
          api.whileReading = () => db.outboxDao.markDone(seq);
        }
        final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          // The pull yields nothing, so the server's copy is read directly.
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
        );
        addTearDown(container.dispose);

        final refreshed = await pullChatOrFetch(container, chatId);

        check(api.getConversationCalls).equals(1);
        check(
          refreshed!.messages.map((m) => m.id).toList(),
        ).deepEquals([userId]);
        // The copy answered the question with that empty answer, so it read
        // as answered; without it, the question waits again.
        check(refreshed.messages.single.isHeldByServer).isTrue();
      });
    }

    // A held turn's settle asks for its empty answer's delete, which lands at
    // once: no op is left to name the empty answer.
    Future<void> deleteLands(_ServerChatApi api, String messageId) async {
      final seq = await db.outboxDao.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: chatId,
        payload: {
          kDeleteMessagesIdsKey: [messageId],
        },
      );
      api.deleteMessage(messageId);
      await db.outboxDao.markDone(seq);
      db.chatsDao.notePushLanded(chatId);
    }

    // A held turn's settle deletes its empty answer while the first read is
    // out, or while the last is that pushes of the chat landing during the
    // reads before it allow.
    for (final (label, landsAt) in [
      ('it is read', 1),
      ('the last read pushes allow is out', 3),
    ]) {
      test('a copy read straight from the server leaves out an empty answer '
          'whose delete is asked for and lands while $label', () async {
        await seedTurn();
        final api = _ServerChatApi(assistantId, {
          userId: {
            ..._historyEntry(
              userId,
              'user',
              'Say the word: heron',
              childrenIds: [assistantId],
            ),
            // Open WebUI keeps the question pending until it answers it.
            'meta': {'status': 'pending'},
          },
          assistantId: _historyEntry(
            assistantId,
            'assistant',
            '',
            parentId: userId,
            done: false,
          ),
        });
        api.whileDeleting = () async => api.deleteMessage(assistantId);
        final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
        );
        addTearDown(container.dispose);
        final owner = captureOpenWebUiCompletionOwner(
          container,
          chatId: chatId,
        );
        var reads = 0;
        api.whileReading = () async {
          if (++reads < landsAt) return db.chatsDao.notePushLanded(chatId);
          api.whileReading = null;
          await settleHeldOpenWebUiCompletion(
            container,
            api: api,
            owner: owner,
            questionId: userId,
            assistantMessageIds: const [assistantId],
          );
        };

        final refreshed = await pullChatOrFetch(container, chatId);

        check(reads).equals(landsAt);
        check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
        check(refreshed!.messages.map((m) => m.id).toList())
            .deepEquals([userId]);
        check(refreshed.messages.single.isHeldByServer).isTrue();
      });
    }

    // A long chat's tree is parsed by a worker, and a delete asked for while
    // it parses counts too.
    for (final (label, long) in [
      ('and lands while they are read', false),
      ('while a worker parses them', true),
    ]) {
      test('the turns below the answer shown in place of the empty one leave '
          'out an empty answer whose delete is asked for $label', () async {
        await seedTurn();
        await db.outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {
            kDeleteMessagesIdsKey: [assistantId],
          },
        );
        final earlier = long ? kLocalConversationWorkerThreshold : 0;
        final api = _ServerChatApi(assistantId, {
          for (var i = 0; i < earlier; i++)
            'earlier-$i': _historyEntry(
              'earlier-$i',
              i.isEven ? 'user' : 'assistant',
              'Turn $i',
              parentId: i == 0 ? null : 'earlier-${i - 1}',
              childrenIds: [i == earlier - 1 ? userId : 'earlier-${i + 1}'],
            ),
          userId: _historyEntry(
            userId,
            'user',
            'Name a bird',
            parentId: long ? 'earlier-${earlier - 1}' : null,
            childrenIds: ['answer-1', assistantId],
          ),
          'answer-1': _historyEntry(
            'answer-1',
            'assistant',
            'heron',
            parentId: userId,
            childrenIds: ['question-2'],
          ),
          'question-2': {
            ..._historyEntry(
              'question-2',
              'user',
              'Another one',
              parentId: 'answer-1',
              childrenIds: ['empty-answer-2'],
            ),
            // Open WebUI keeps the question pending until it answers it.
            'meta': {'status': 'pending'},
          },
          'empty-answer-2': _historyEntry(
            'empty-answer-2',
            'assistant',
            '',
            parentId: 'question-2',
            done: false,
          ),
          assistantId: _historyEntry(
            assistantId,
            'assistant',
            '',
            parentId: userId,
            done: false,
          ),
        });
        if (!long) {
          api.whileReadingRaw = () {
            api.whileReadingRaw = null;
            return deleteLands(api, 'empty-answer-2');
          };
        }
        final worker = _HeldWorker(holding: long);
        final messages = <ChatMessage>[_user(userId, 'Name a bird')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
          extraOverrides: [
            workerManagerProvider.overrideWithValue(
              WorkerManager(worker: worker),
            ),
          ],
        );
        addTearDown(container.dispose);

        final read = pullChatOrFetch(container, chatId);
        if (long) {
          await worker.asked.future;
          await db.outboxDao.enqueue(
            kind: OutboxKind.deleteMessages,
            chatId: chatId,
            payload: {
              kDeleteMessagesIdsKey: ['empty-answer-2'],
            },
          );
          worker.release.complete();
        }
        final refreshed = await read;

        check(refreshed!.messages.skip(earlier).map((m) => m.id).toList())
            .deepEquals([userId, 'answer-1', 'question-2']);
        check(refreshed.messages.last.isHeldByServer).isTrue();
      });
    }

    // The newest answer kept beside the empty one shows in its place, with
    // the others as its versions, as Open WebUI makes its parent's last child
    // current once the delete lands. Only the turns below it are not shown.
    for (final (label, emptyMeanwhile) in [
      ('', false),
      (
        ', and leaves out another empty answer whose delete is asked for '
            'meanwhile',
        true,
      ),
    ]) {
      test('a copy read straight from the server shows the sibling of the '
          'empty answer in its place when the turns below that sibling cannot '
          'be read$label', () async {
        await seedTurn();
        await db.outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {
            kDeleteMessagesIdsKey: [assistantId],
          },
        );
        final api = _ServerChatApi(assistantId, {
          userId: _historyEntry(
            userId,
            'user',
            'Say the word: heron',
            childrenIds: ['answer-earlier', 'answer-elsewhere', assistantId],
          ),
          'answer-earlier': _historyEntry(
            'answer-earlier',
            'assistant',
            'egret',
            parentId: userId,
          ),
          'answer-elsewhere': _historyEntry(
            'answer-elsewhere',
            'assistant',
            emptyMeanwhile ? '' : 'heron',
            parentId: userId,
            model: 'model-2',
            done: !emptyMeanwhile,
          ),
          assistantId: _historyEntry(
            assistantId,
            'assistant',
            '',
            parentId: userId,
            done: false,
          ),
        });
        final request = RequestOptions(path: '/api/v1/chats/$chatId');
        api.rawError = DioException(
          requestOptions: request,
          type: DioExceptionType.badResponse,
          response: Response<Object?>(requestOptions: request, statusCode: 503),
        );
        if (emptyMeanwhile) {
          // An earlier hold's empty answer, whose delete a settle asks for
          // while the second read is out.
          api.whileReadingRaw = () async {
            await db.outboxDao.enqueue(
              kind: OutboxKind.deleteMessages,
              chatId: chatId,
              payload: {
                kDeleteMessagesIdsKey: ['answer-elsewhere'],
              },
            );
          };
        }
        final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
        );
        addTearDown(container.dispose);

        final refreshed = await pullChatOrFetch(container, chatId);

        final shown = emptyMeanwhile ? 'answer-earlier' : 'answer-elsewhere';
        check(refreshed!.messages.map((m) => m.id).toList())
            .deepEquals([userId, shown]);
        // Its sibling answers it, so it doesn't wait.
        check(refreshed.messages.first.isHeldByServer).isFalse();
        final answer = refreshed.messages.last;
        check(answer.content).equals(emptyMeanwhile ? 'egret' : 'heron');
        check(answer.isStreaming).isFalse();
        check(answer.versions.map((v) => v.id))
            .deepEquals([if (!emptyMeanwhile) 'answer-earlier']);
      });
    }

    // Another client continued under the empty answer while its delete
    // waited. Those turns are the empty answer's branch, not its sibling's.
    test(
      'a fallback read stops at the sibling shown for the empty answer',
      () async {
        await seedTurn();
        await db.outboxDao.enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: chatId,
          payload: {
            kDeleteMessagesIdsKey: [assistantId],
          },
        );
        final api = _ServerChatApi('answer-2', {
          userId: _historyEntry(
            userId,
            'user',
            'Say the word: heron',
            childrenIds: ['answer-elsewhere', assistantId],
          ),
          'answer-elsewhere': _historyEntry(
            'answer-elsewhere',
            'assistant',
            'heron',
            parentId: userId,
          ),
          assistantId: _historyEntry(
            assistantId,
            'assistant',
            '',
            parentId: userId,
            childrenIds: ['question-2'],
          ),
          'question-2': _historyEntry(
            'question-2',
            'user',
            'And again?',
            parentId: assistantId,
            childrenIds: ['answer-2'],
          ),
          'answer-2': _historyEntry(
            'answer-2',
            'assistant',
            'egret',
            parentId: 'question-2',
          ),
        });
        final request = RequestOptions(path: '/api/v1/chats/$chatId');
        api.rawError = DioException(
          requestOptions: request,
          type: DioExceptionType.badResponse,
          response: Response<Object?>(requestOptions: request, statusCode: 503),
        );
        final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
        );
        addTearDown(container.dispose);

        final refreshed = await pullChatOrFetch(container, chatId);

        check(refreshed!.messages.map((m) => m.id).toList())
            .deepEquals([userId, 'answer-elsewhere']);
      },
    );

    test('a copy read straight from the server is read only as the account '
        'that asked for it', () async {
      final reads = ReadTap();
      await db.close();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      await seedTurn();
      final api = _WireCompletionApi(keepAuthInterceptor: true)
        ..chatBody = <String, dynamic>{
          'id': chatId,
          'chat': <String, dynamic>{},
        }
        ..updateAuthToken('account-a-token');
      final messages = <ChatMessage>[_user(userId, 'Say the word: heron')];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api, landResponse: false),
      );
      addTearDown(container.dispose);
      // The token is replaced, before the app's session says so, while the
      // deletes still to land are read.
      reads.onRead = () => api.updateAuthToken('account-b-token');

      await pullChatOrFetch(container, chatId);

      check(reads.onRead).isNull();
      check([
        for (final request in api.credentials)
          if (request.path == '/api/v1/chats/$chatId') request.authorization,
      ]).isEmpty();
    });

    test('a settle that fails is finished by the retry, which never sends '
        'the question again', () async {
      await seedTurn();
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      final runner = container.read(
        Provider<RequestCompletionRunner>(
          (ref) => ChatRequestCompletionRunner(ref),
        ),
      );
      final attempt = await queue(
        const RequestCompletionPayload(
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      );

      // As a send stores it, under its question.
      await (db.update(db.messages)..where((t) => t.id.equals(assistantId)))
          .write(const MessagesCompanion(parentId: Value(userId)));
      // The server holds the question, its empty answer's delete fails, and
      // the local settle then fails too.
      api.deleteFailures.add(deleteFailure());
      await db.customStatement(
        'CREATE TRIGGER held_settle_fails BEFORE DELETE ON messages '
        "WHEN OLD.id = '$assistantId' "
        "BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END",
      );
      await check(runner.run(chatId: chatId, payload: await attempt()))
          .throws();
      await db.customStatement('DROP TRIGGER held_settle_fails');

      await runner.run(chatId: chatId, payload: await attempt());

      check(api.completionCalls).equals(1);
      check(api.deleteAttempts)
          .deepEquals(['$chatId/$assistantId', '$chatId/$assistantId']);
      check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
      check(await heldDeletes()).isEmpty();
      check(await storedMessage(assistantId)).isNull();
      check((await storedMessage(userId))!['meta'])
          .isA<Map>()
          .deepEquals({'status': 'pending'});
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList()).deepEquals([userId]);
      check(shown.single.isHeldByServer).isTrue();
    });

    test('a comparison whose settle fails is finished by the retry, which '
        'never sends it again', () async {
      const otherId = 'held-assistant-b';
      await seedTurn();
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: otherId,
              chatId: chatId,
              role: 'assistant',
              content: '',
              createdAt: 1,
              orderIndex: 2,
              payload: jsonEncode(<String, dynamic>{
                'id': otherId,
                'role': 'assistant',
                'content': '',
                'timestamp': 1,
                'isStreaming': true,
              }),
            ),
          );
      // As a send stores them, under their question.
      await (db.update(db.messages)
            ..where((t) => t.id.isIn([assistantId, otherId])))
          .write(const MessagesCompanion(parentId: Value(userId)));
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      ChatMessage slot(String id, int column) => ChatMessage(
        id: id,
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
        model: 'model-1',
        isStreaming: true,
        metadata: <String, dynamic>{
          'parentId': userId,
          kMessageModelIdxMetadataKey: column,
        },
      );
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        slot(assistantId, 0),
        slot(otherId, 1),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
        socket: _ConnectedSocket(),
      );
      addTearDown(container.dispose);
      final runner = container.read(
        Provider<RequestCompletionRunner>(
          (ref) => ChatRequestCompletionRunner(ref),
        ),
      );
      final attempt = await queue(
        const RequestCompletionPayload(
          assistantMessageId: assistantId,
          model: 'model-1',
          comparison: ComparisonGroupSnapshot(
            userMessageId: userId,
            slots: [
              ComparisonSlotSnapshot(
                assistantMessageId: assistantId,
                model: 'model-1',
                modelIdx: 0,
              ),
              ComparisonSlotSnapshot(
                assistantMessageId: otherId,
                model: 'model-1',
                modelIdx: 1,
              ),
            ],
          ),
        ),
      );

      // One empty answer leaves the server, the other's delete fails, and the
      // local settle then fails.
      api.deleteFailuresFor[otherId] = deleteFailure();
      await db.customStatement(
        'CREATE TRIGGER held_settle_fails BEFORE DELETE ON messages '
        "WHEN OLD.id = '$assistantId' "
        "BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END",
      );
      await check(runner.run(chatId: chatId, payload: await attempt()))
          .throws();
      await db.customStatement('DROP TRIGGER held_settle_fails');
      check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
      api.deleteFailuresFor[assistantId] = deleteFailure(status: 404);

      await runner.run(chatId: chatId, payload: await attempt());

      check(api.completionCalls).equals(1);
      check(api.deleteAttempts.skip(2)).contains('$chatId/$otherId');
      check(api.deletedMessages)
          .deepEquals(['$chatId/$assistantId', '$chatId/$otherId']);
      check(await heldDeletes()).isEmpty();
      check(await storedMessage(assistantId)).isNull();
      check(await storedMessage(otherId)).isNull();
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList()).deepEquals([userId]);
      check(shown.single.isHeldByServer).isTrue();
    });

    test('a settle that fails after a pull during the delete is finished by '
        'the retry, which never sends the question again', () async {
      await seedTurn();
      // As a send stores it, under its question, in a chat last pulled.
      await (db.update(db.messages)..where((t) => t.id.equals(assistantId)))
          .write(const MessagesCompanion(parentId: Value(userId)));
      await (db.update(db.chats)..where((t) => t.id.equals(chatId))).write(
        const ChatsCompanion(serverUpdatedAt: Value(1)),
      );
      final attempt = await queue(
        const RequestCompletionPayload(
          assistantMessageId: assistantId,
          model: 'model-1',
        ),
      );
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      api.whileDeleting = () async {
        api.whileDeleting = null;
        // The server's copy still has the empty answer, as this device
        // pushed it, without anything marked here since.
        await db.chatsDao.mergeServerChat(
          server: ChatBlobMapper.blobToRows(
            chatId: chatId,
            title: 'A',
            createdAt: 1,
            updatedAt: 2,
            blob: <String, dynamic>{
              'title': 'A',
              'history': <String, dynamic>{
                'currentId': assistantId,
                'messages': <String, dynamic>{
                  userId: <String, dynamic>{
                    'id': userId,
                    'parentId': null,
                    'childrenIds': <String>[],
                    'role': 'user',
                    'content': 'Say the word: heron',
                    'timestamp': 1,
                    'meta': <String, dynamic>{'status': 'pending'},
                  },
                  assistantId: <String, dynamic>{
                    'id': assistantId,
                    'parentId': userId,
                    'childrenIds': <String>[],
                    'role': 'assistant',
                    'content': '',
                    'timestamp': 1,
                    'done': false,
                  },
                },
              },
            },
          ),
          refreshWhenClean: true,
        );
        // The local settle then fails.
        await db.customStatement(
          'CREATE TRIGGER held_settle_fails BEFORE UPDATE ON messages '
          "WHEN OLD.id = '$userId' "
          "BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END",
        );
      };
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      final runner = container.read(
        Provider<RequestCompletionRunner>(
          (ref) => ChatRequestCompletionRunner(ref),
        ),
      );

      await check(runner.run(chatId: chatId, payload: await attempt()))
          .throws();
      await db.customStatement('DROP TRIGGER held_settle_fails');

      await runner.run(chatId: chatId, payload: await attempt());

      check(api.completionCalls).equals(1);
      check(await storedMessage(assistantId)).isNull();
      check((await storedMessage(userId))!['meta'])
          .isA<Map>()
          .deepEquals({'status': 'pending'});
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList()).deepEquals([userId]);
      check(shown.single.isHeldByServer).isTrue();
    });

    // Another hold of the question left its empty answer stored, and it is
    // no answer: the turn's own record names it, or its mark and its delete
    // still to land say so.
    for (final (label, named) in [
      ('the turn\'s record', true),
      ('its own mark and delete', false),
    ]) {
      test('a held turn\'s retry takes another hold\'s empty answer, known by '
          '$label, for no answer', () async {
        const otherHold = 'other-hold';
        await seedTurn();
        await (db.update(db.messages)..where((t) => t.id.equals(assistantId)))
            .write(const MessagesCompanion(parentId: Value(userId)));
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: otherHold,
                chatId: chatId,
                role: 'assistant',
                content: '',
                parentId: const Value(userId),
                createdAt: 2,
                orderIndex: 2,
                payload: jsonEncode(<String, dynamic>{
                  'id': otherHold,
                  'role': 'assistant',
                  'content': '',
                  'timestamp': 2,
                  if (!named)
                    'metadata': <String, dynamic>{
                      'completionSubmitted': true,
                      'completionHeld': true,
                    },
                }),
              ),
            );
        if (!named) {
          await db.outboxDao.enqueue(
            kind: OutboxKind.deleteMessages,
            chatId: chatId,
            payload: {
              kDeleteMessagesIdsKey: [otherHold],
            },
          );
        }
        await (db.update(db.chats)..where((t) => t.id.equals(chatId))).write(
          const ChatsCompanion(currentMessageId: Value(otherHold)),
        );
        // The turn as its hold recorded it, its settle unfinished.
        final seq = await db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: chatId,
          payload: {
            ...const RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
            ).toJson(),
            'held': true,
            'heldQuestionId': userId,
            if (named) 'heldEarlierIds': [otherHold],
          },
        );
        final api = _GatedCompletionApi(Completer<void>());
        final messages = <ChatMessage>[
          _user(userId, 'Say the word: heron'),
          _streamingAssistant(assistantId, ''),
        ];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);
        final runner = container.read(
          Provider<RequestCompletionRunner>(
            (ref) => ChatRequestCompletionRunner(ref),
          ),
        );

        await runner.run(
          chatId: chatId,
          payload: jsonDecode(
            (await db.outboxDao.opBySeq(seq))!.payload,
          ) as Map<String, dynamic>,
        );

        check(api.completionCalls).equals(0);
        check((await storedMessage(userId))!['meta'])
            .isA<Map>()
            .deepEquals({'status': 'pending'});
        check(await storedMessage(otherHold)).isNull();
        check((await db.chatsDao.getChat(chatId))!.currentMessageId)
            .equals(userId);
        final shown = container.read(chatMessagesProvider);
        check(shown.map((m) => m.id).toList()).deepEquals([userId]);
        check(shown.single.isHeldByServer).isTrue();
      });
    }

    test('an empty answer deleted on the server at once lands as a push: a '
        'copy read before it does not bring it back', () async {
      await seedTurn();
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      // The chat as last pulled.
      await (db.update(db.chats)..where((t) => t.id.equals(chatId))).write(
        const ChatsCompanion(serverUpdatedAt: Value(1)),
      );
      // A pull asks for the chat before the delete, as `PullSync` does.
      final pushesAtRead = db.chatsDao.pushVersion(chatId);

      await runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        model: 'model-1',
      );
      check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);

      // Its copy, read before the delete, still has the empty answer.
      final stale = ChatBlobMapper.blobToRows(
        chatId: chatId,
        title: 'A',
        createdAt: 1,
        updatedAt: 2,
        blob: <String, dynamic>{
          'title': 'A',
          'history': <String, dynamic>{
            'currentId': assistantId,
            'messages': <String, dynamic>{
              userId: <String, dynamic>{
                'id': userId,
                'parentId': null,
                'childrenIds': <String>[assistantId],
                'role': 'user',
                'content': 'Say the word: heron',
                'timestamp': 1,
                'meta': <String, dynamic>{'status': 'pending'},
              },
              assistantId: <String, dynamic>{
                'id': assistantId,
                'parentId': userId,
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': '',
                'timestamp': 1,
              },
            },
          },
        },
      );
      final merged = await db.chatsDao.mergeServerChat(
        server: stale,
        refreshWhenClean: true,
        readBeforeLocalWrite: pushesAtRead != db.chatsDao.pushVersion(chatId),
      );

      check(merged.staleRead).isTrue();
      check(await storedMessage(assistantId)).isNull();
    });

    test('a regeneration the server holds fails with the reason when its '
        'question has an answer, and keeps that answer', () async {
      await _seedChat(db, chatId);
      final api = _GatedCompletionApi(Completer<void>())
        ..onSend = () => throw const ChatCompletionHeld();
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        ChatMessage(
          id: 'earlier-answer',
          role: 'assistant',
          content: 'egret',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
          metadata: const {'archivedVariant': true},
        ),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);

      await check(regenerateMessage(container, 'Say the word: heron', null))
          .throws<ChatCompletionHeld>();

      check(api.completionCalls).equals(1);
      final placeholder = api.assistantMessageId!;
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList())
          .deepEquals([userId, 'earlier-answer', placeholder]);
      check(shown.first.isHeldByServer).isFalse();
      check(shown[1].content).equals('egret');
      check(shown.last)
        ..has((m) => m.isStreaming, 'isStreaming').isFalse()
        ..has(
          (m) => m.error?.content,
          'error',
        ).equals('A reply is still running. Stop it, then try again.')
        ..has(
          (m) => m.versions.map((v) => v.id).toList(),
          'versions',
        ).deepEquals(['earlier-answer']);
      check(api.deletedMessages).isEmpty();
    });

    const earlierHoldId = 'earlier-hold';

    // A question whose earlier hold left its empty answer stored: the settle
    // of that hold failed. [marked]: whether that answer's row says so.
    Future<void> seedEarlierHold({bool marked = true}) async {
      await _seedChat(db, chatId);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: userId,
              chatId: chatId,
              role: 'user',
              content: 'Say the word: heron',
              createdAt: 1,
              orderIndex: 0,
              payload: jsonEncode(<String, dynamic>{
                'id': userId,
                'role': 'user',
                'content': 'Say the word: heron',
                'timestamp': 1,
                'childrenIds': <String>[earlierHoldId],
              }),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: earlierHoldId,
              chatId: chatId,
              role: 'assistant',
              content: '',
              parentId: const Value(userId),
              createdAt: 1,
              orderIndex: 1,
              payload: jsonEncode(<String, dynamic>{
                'id': earlierHoldId,
                'role': 'assistant',
                'content': '',
                'timestamp': 1,
                if (marked)
                  'metadata': <String, dynamic>{
                    'completionSubmitted': true,
                    'completionHeld': true,
                  },
              }),
            ),
          );
    }

    // The transcript as a regeneration of the earlier hold's answer leaves
    // it: that answer hidden.
    List<ChatMessage> earlierHoldShown({bool marked = true}) => [
      _user(userId, 'Say the word: heron'),
      ChatMessage(
        id: earlierHoldId,
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
        model: 'model-1',
        metadata: {
          'archivedVariant': true,
          if (marked) ...{'completionSubmitted': true, 'completionHeld': true},
        },
      ),
    ];

    Future<void> checkWaitsAsASendDoes(
      ProviderContainer container,
      _GatedCompletionApi api,
    ) async {
      check(api.completionCalls).equals(1);
      final placeholder = api.assistantMessageId!;
      final shown = container.read(chatMessagesProvider);
      check(shown.map((m) => m.id).toList()).deepEquals([userId]);
      check(shown.single.isHeldByServer).isTrue();
      check(api.deletedMessages).deepEquals(['$chatId/$placeholder']);
      check(await storedMessage(earlierHoldId)).isNull();
      final question = (await storedMessage(userId))!;
      check(question['meta']).isA<Map>().deepEquals({'status': 'pending'});
      check(question['childrenIds']).isA<List>().isEmpty();
    }

    // A question whose only answer is an earlier hold's empty one waits as
    // after a send. The transcript's copy of that answer is usually the one
    // its send showed, which no mark reaches.
    for (final (label, shownMarked, storedMarked, deleteWaits, landsAsRead) in [
      ('its transcript copy', true, false, false, false),
      ('its stored copy', false, true, false, false),
      ('its delete still to land', false, false, true, false),
      ('its delete, landing as it is read', false, false, true, true),
    ]) {
      test('a regeneration the server holds waits when only $label tells the '
          'earlier hold', () async {
        final reads = AnswersReadHook();
        if (landsAsRead) {
          await db.close();
          db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
        }
        await seedEarlierHold(marked: storedMarked);
        if (deleteWaits) {
          final seq = await db.outboxDao.enqueue(
            kind: OutboxKind.deleteMessages,
            chatId: chatId,
            payload: {
              kDeleteMessagesIdsKey: [earlierHoldId],
            },
          );
          // Landed by the drainer, outside any read of the regeneration.
          if (landsAsRead) reads.land = () => db.outboxDao.markDone(seq);
        }
        final api = _GatedCompletionApi(Completer<void>())
          ..onSend = () => throw const ChatCompletionHeld();
        final messages = earlierHoldShown(marked: shownMarked);
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await regenerateMessage(container, 'Say the word: heron', null);

        await checkWaitsAsASendDoes(container, api);
        check(reads.landed).equals(landsAsRead);
      });
    }

    test('a regeneration held after another chat opened is read from its own '
        'chat', () async {
      await seedEarlierHold();
      final releasePost = Completer<void>();
      final api = _GatedCompletionApi(releasePost)..holdOnRelease = true;
      final messages = earlierHoldShown();
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);

      final regenerating = regenerateMessage(
        container,
        'Say the word: heron',
        null,
      );
      await api.postEntered.future;
      final placeholder = api.assistantMessageId!;
      // Its message ids are its own: this one shares the question's, and
      // answers it.
      final other = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        ChatMessage(
          id: 'other-answer',
          role: 'assistant',
          content: 'egret',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
        ),
      ];
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('other-chat', other, ChatStorageKind.openWebUi));
      container.read(chatMessagesProvider.notifier).setMessages(other);
      releasePost.complete();
      await regenerating;

      check(api.deletedMessages).deepEquals(['$chatId/$placeholder']);
      check((await storedMessage(userId))!['meta'])
          .isA<Map>()
          .deepEquals({'status': 'pending'});
      check(_snapshot(container.read(chatMessagesProvider)))
          .equals(_snapshot(other));
    });

    // Open WebUI 0.13.4 holds a regeneration as it holds a new message
    // unless the request names the answer it regenerates. Held, a question
    // that has an answer would lose it: the server answers the held copy
    // under new ids.
    for (final (label, answered) in [
      ('one with an answer says what it regenerates', true),
      ('one waiting on an earlier hold does not', false),
    ]) {
      test('a regeneration on Open WebUI 0.13.4: $label', () async {
        if (answered) {
          await _seedChat(db, chatId);
        } else {
          await seedEarlierHold();
        }
        final api = _WireCompletionApi()
          ..configBody = {..._interpreterConfig(), 'version': '0.13.4'};
        await api.getBackendConfig();
        final messages = answered
            ? <ChatMessage>[
                _user(userId, 'Say the word: heron'),
                ChatMessage(
                  id: 'earlier-answer',
                  role: 'assistant',
                  content: 'egret',
                  timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                  model: 'model-1',
                ),
              ]
            : earlierHoldShown();
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await regenerateMessage(container, 'Say the word: heron', null);

        check(api.completionBodies).length.equals(1);
        check(api.sentBody['regeneration_message_id'])
            .equals(answered ? api.assistantMessageId : null);
      });
    }

    test('a regeneration goes only as the account that started it', () async {
      final reads = AnswersReadHook();
      await db.close();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      await _seedChat(db, chatId);
      final api = _WireCompletionApi(keepAuthInterceptor: true)
        ..configBody = {..._interpreterConfig(), 'version': '0.13.4'}
        ..updateAuthToken('account-a-token');
      await api.getBackendConfig();
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        ChatMessage(
          id: 'earlier-answer',
          role: 'assistant',
          content: 'egret',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
        ),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      // The token is replaced before the app's session says so.
      reads.onRead = () => api.updateAuthToken('account-b-token');

      final failure = await regenerateMessage(
        container,
        'Say the word: heron',
        null,
      ).then<Object?>((_) => null, onError: (Object error) => error);

      check([
        for (final request in api.credentials)
          if (request.path == '/api/chat/completions') request.authorization,
      ]).isEmpty();
      check(failure).isA<ChatCompletionStopped>();
    });

    Future<ProviderContainer> openOnWire(_WireCompletionApi api) async {
      await seedTurn();
      api.updateAuthToken('account-a-token');
      final messages = <ChatMessage>[
        _user(userId, 'Say the word: heron'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: _NoDrainSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      return container;
    }

    test('its empty answer is deleted only as the sending account', () async {
      final api = _WireCompletionApi(keepAuthInterceptor: true)
        ..messageDeleteStatus = 200;
      final container = await openOnWire(api);
      final owner = captureOpenWebUiCompletionOwner(container, chatId: chatId);

      final settling = settleHeldOpenWebUiCompletion(
        container,
        api: api,
        owner: owner,
        questionId: userId,
        assistantMessageIds: const [assistantId],
      );
      // Another account signs in while the answer is marked held.
      api.updateAuthToken('account-b-token');
      await settling;

      check(api.credentials).isEmpty();
      check(await heldDeletes()).deepEquals([
        [assistantId],
      ]);
    });

    test('on a server without the message delete, the chat is rewritten only '
        'as the sending account', () async {
      final api = _WireCompletionApi(keepAuthInterceptor: true)
        ..messageDeleteStatus = 405
        ..chatBody = <String, dynamic>{
          'id': chatId,
          'chat': <String, dynamic>{
            'history': <String, dynamic>{
              'currentId': assistantId,
              'messages': <String, dynamic>{
                userId: <String, dynamic>{
                  'id': userId,
                  'parentId': null,
                  'childrenIds': <String>[assistantId],
                  'role': 'user',
                  'content': 'Say the word: heron',
                },
                assistantId: <String, dynamic>{
                  'id': assistantId,
                  'parentId': userId,
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': '',
                },
              },
            },
          },
        };
      final container = await openOnWire(api);
      final owner = captureOpenWebUiCompletionOwner(container, chatId: chatId);
      // Another account signs in while the chat is read for the rewrite.
      var reads = 0;
      api.duringChatRead = () =>
          ++reads < 2 ? null : api.updateAuthToken('account-b-token');

      await settleHeldOpenWebUiCompletion(
        container,
        api: api,
        owner: owner,
        questionId: userId,
        assistantMessageIds: const [assistantId],
      );

      final asked = api.credentials.map((request) => request.authorization);
      check(asked).deepEquals(List.filled(3, 'Bearer account-a-token'));
      check(await heldDeletes()).deepEquals([[assistantId]]);
    });

    for (final (label, keepsLocalTip, stillPending) in [
      ('', false, false),
      (', even where the pull kept the tip here', true, false),
      // Regenerated elsewhere: the server keeps the question's status.
      (', and the question no longer waits', false, true),
    ]) {
      test('an answer a pull stores meanwhile stays the answer$label', () async {
        await seedTurn();
        // As a send stores it, under its question.
        await (db.update(db.messages)..where((t) => t.id.equals(assistantId)))
            .write(const MessagesCompanion(parentId: Value(userId)));
        final api = _GatedCompletionApi(Completer<void>())
          ..onSend = () => throw const ChatCompletionHeld();
        // The reply ahead ends as the delete lands, and the server answers the
        // question there. A pull stores that answer before the settle.
        api.whileDeleting = () async {
          await db.chatsDao.mergeServerChat(
            server: ChatBlobMapper.blobToRows(
              chatId: chatId,
              title: 'A',
              createdAt: 1,
              updatedAt: 2,
              blob: <String, dynamic>{
                'title': 'A',
                'history': <String, dynamic>{
                  'currentId': 'server-answer',
                  'messages': <String, dynamic>{
                    userId: <String, dynamic>{
                      'id': userId,
                      'parentId': null,
                      'childrenIds': <String>['server-answer'],
                      'role': 'user',
                      'content': 'Say the word: heron',
                      'timestamp': 1,
                      if (stillPending)
                        'meta': <String, dynamic>{
                          'status': 'pending',
                          'origin': 'web',
                        },
                    },
                    'server-answer': <String, dynamic>{
                      'id': 'server-answer',
                      'parentId': userId,
                      'childrenIds': <String>[],
                      'role': 'assistant',
                      'content': 'heron',
                      'timestamp': 2,
                      'done': true,
                    },
                  },
                },
              },
            ),
            refreshWhenClean: true,
          );
          // A pull keeps a tip chosen here; this one names the answer the
          // settle removes.
          if (keepsLocalTip) {
            await (db.update(
              db.chats,
            )..where((t) => t.id.equals(chatId))).write(
              const ChatsCompanion(currentMessageId: Value(assistantId)),
            );
          }
        };
        final messages = <ChatMessage>[
          _user(userId, 'Say the word: heron'),
          _streamingAssistant(assistantId, ''),
        ];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await runQueuedCompletion(
          container,
          chatId: chatId,
          assistantMessageId: assistantId,
          model: 'model-1',
        );

        check(api.deletedMessages).deepEquals(['$chatId/$assistantId']);
        check(await storedMessage(assistantId)).isNull();
        final stored = assembleConversation(
          (await db.chatsDao.getChat(chatId))!,
          await db.messagesDao.getForChat(chatId),
        );
        check(stored.messages.map((m) => m.id).toList())
            .deepEquals([userId, 'server-answer']);
        check(stored.messages.first.isHeldByServer).isFalse();
        check((await db.chatsDao.getChat(chatId))!.currentMessageId)
            .equals('server-answer');
        if (stillPending) {
          check((await storedMessage(userId))!['meta'])
              .isA<Map>()
              .deepEquals({'origin': 'web'});
        }
        check(container.read(chatMessagesProvider).single.isHeldByServer)
            .isFalse();
      });
    }
  });

  test('inline POST navigation continues A headlessly without touching colliding B', () async {
    const chatId = 'same-chat-id';
    await _seedChat(db, chatId);
    final releasePost = Completer<void>();
    final api = _GatedCompletionApi(releasePost);
    final syncEngine = _PersistingSyncEngine(db, api);
    final aMessages = <ChatMessage>[_user('a-user-existing', 'A history')];
    final container = _container(
      db: db,
      active: _conversation(chatId, aMessages, ChatStorageKind.openWebUi),
      messages: aMessages,
      api: api,
      syncEngine: syncEngine,
    );
    addTearDown(container.dispose);

    final send = sendMessageWithContainer(container, 'A new turn', null);
    await api.postEntered.future;
    final assistantId = api.assistantMessageId!;
    final bMessages = <ChatMessage>[
      _user('b-user', 'B exact bytes'),
      _streamingAssistant(assistantId, 'B is still streaming'),
    ];
    final bSnapshot = _snapshot(bMessages);
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation(chatId, bMessages, ChatStorageKind.directLocal));
    container.read(chatMessagesProvider.notifier).setMessages(bMessages);
    container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'b-note', displayName: 'B note');

    releasePost.complete();
    await send;
    await Future<void>.delayed(Duration.zero);

    check(api.completionCalls).equals(1);
    check(syncEngine.pulls).equals(1);
    check(_snapshot(container.read(chatMessagesProvider))).equals(bSnapshot);
    check(container.read(chatMessagesProvider).last.isStreaming).isTrue();
    check(container.read(contextAttachmentsProvider).single.id)
        .equals('b-note');
    final persisted = await db.messagesDao.getMessage(chatId, assistantId);
    check(persisted).isNotNull();
    check(persisted!.content).equals('A safely completed');
  });

  test('queued POST navigation continues A headlessly without touching colliding B', () async {
    const chatId = 'same-queued-chat-id';
    const assistantId = 'same-assistant-id';
    await _seedChat(db, chatId, assistantId: assistantId);
    final releasePost = Completer<void>();
    final api = _GatedCompletionApi(releasePost);
    final syncEngine = _PersistingSyncEngine(db, api);
    final aMessages = <ChatMessage>[
      _user('a-user', 'A queued turn'),
      ChatMessage(
        id: assistantId,
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
        model: 'model-1',
        isStreaming: true,
      ),
    ];
    final container = _container(
      db: db,
      active: _conversation(chatId, aMessages, ChatStorageKind.openWebUi),
      messages: aMessages,
      api: api,
      syncEngine: syncEngine,
    );
    addTearDown(container.dispose);

    final completion = runQueuedCompletion(
      container,
      chatId: chatId,
      assistantMessageId: assistantId,
      model: 'model-1',
    );
    await api.postEntered.future;
    final pendingRow = await db.messagesDao.getMessage(chatId, assistantId);
    final pendingPayload =
        jsonDecode(pendingRow!.payload) as Map<String, dynamic>;
    final pendingMetadata =
        pendingPayload['metadata'] as Map<String, dynamic>? ?? const {};
    check(pendingMetadata['completionSubmitted']).isNull();
    final bMessages = <ChatMessage>[
      _user('b-user', 'B exact bytes'),
      _streamingAssistant(assistantId, 'B is still streaming'),
    ];
    final bSnapshot = _snapshot(bMessages);
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation(chatId, bMessages, ChatStorageKind.directLocal));
    container.read(chatMessagesProvider.notifier).setMessages(bMessages);

    releasePost.complete();
    await completion;
    await Future<void>.delayed(Duration.zero);

    check(api.completionCalls).equals(1);
    check(syncEngine.pulls).equals(1);
    check(_snapshot(container.read(chatMessagesProvider))).equals(bSnapshot);
    check(container.read(chatMessagesProvider).last.isStreaming).isTrue();
    final persisted = await db.messagesDao.getMessage(chatId, assistantId);
    check(persisted).isNotNull();
    check(persisted!.content).equals('A safely completed');
  });

  test(
    'equal OpenWebUI ids on two servers never pull or mutate server B',
    () async {
      const chatId = 'same-server-chat-id';
      const assistantId = 'same-server-assistant-id';
      final dbB = AppDatabase(NativeDatabase.memory());
      addTearDown(dbB.close);
      await _seedChat(db, chatId, assistantId: assistantId, withHistory: true);
      await _seedChat(
        dbB,
        chatId,
        assistantId: assistantId,
        assistantContent: 'B database bytes',
        withHistory: true,
      );

      final releasePost = Completer<void>();
      final apiA = _GatedCompletionApi(releasePost);
      final releaseB = Completer<void>()..complete();
      final apiB = _GatedCompletionApi(releaseB);
      final syncEngineA = _PersistingSyncEngine(db, apiA);
      final aMessages = <ChatMessage>[
        _user('a-user', 'A queued turn'),
        ChatMessage(
          id: assistantId,
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
          isStreaming: true,
        ),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, aMessages, ChatStorageKind.openWebUi),
        messages: aMessages,
        api: apiA,
        syncEngine: syncEngineA,
      );
      addTearDown(container.dispose);

      final completion = runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: assistantId,
        model: 'model-1',
      );
      await apiA.postEntered.future;

      final bMessages = <ChatMessage>[
        _user('b-user', 'B exact bytes'),
        _streamingAssistant(assistantId, 'B is still streaming'),
      ];
      container.updateOverrides([
        appDatabaseProvider.overrideWithValue(dbB),
        activeConversationProvider.overrideWith(
          () => _SeededActive(
            _conversation(chatId, bMessages, ChatStorageKind.openWebUi),
          ),
        ),
        chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
        apiServiceProvider.overrideWithValue(apiB),
        isAuthenticatedProvider2.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'model-1', name: 'Model 1'),
        ),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        temporaryChatEnabledProvider.overrideWith(_FalseTemporaryChat.new),
        webSearchEnabledProvider.overrideWith(_FalseWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_FalseImageGeneration.new),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
        selectedFilterIdsProvider.overrideWithValue(const <String>[]),
        selectedTerminalIdProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(() => syncEngineA),
        personalConnectionsAccessProvider.overrideWithValue(
          const PersonalConnectionsAccess.allowed(),
        ),
      ]);
      check(container.read(appDatabaseProvider)).identicalTo(dbB);
      final bSnapshot = _snapshot(bMessages);
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation(chatId, bMessages, ChatStorageKind.openWebUi));
      container.read(chatMessagesProvider.notifier).setMessages(bMessages);

      releasePost.complete();
      await completion;
      await Future<void>.delayed(Duration.zero);

      check(apiA.completionCalls).equals(1);
      check(apiB.completionCalls).equals(0);
      check(syncEngineA.pulls).equals(0);
      check(_snapshot(container.read(chatMessagesProvider))).equals(bSnapshot);
      final persistedB = await dbB.messagesDao.getMessage(chatId, assistantId);
      check(persistedB).isNotNull();
      check(persistedB!.content).equals('B database bytes');
      final persistedA = await db.messagesDao.getMessage(chatId, assistantId);
      check(persistedA).isNotNull();
      final payloadA = jsonDecode(persistedA!.payload) as Map<String, dynamic>;
      final metadataA = payloadA['metadata'] as Map<String, dynamic>;
      check(metadataA['completionSubmitted'] as bool).isTrue();
      check(metadataA['responseDone']).isNull();
    },
  );

  test('accepted-submission marker fails when the row is absent', () async {
    const chatId = 'missing-marker-chat';
    await _seedChat(db, chatId);
    final release = Completer<void>()..complete();
    final api = _GatedCompletionApi(release);
    final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
    final messages = <ChatMessage>[_user('user', 'hello')];
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: syncEngine,
    );
    addTearDown(container.dispose);
    final owner = captureOpenWebUiCompletionOwner(
      container,
      chatId: chatId,
      database: db,
      api: api,
    );

    await check(
      beginOpenWebUiCompletionSubmission(
        container,
        owner: owner,
        assistantMessageId: 'absent-assistant',
      ),
    ).throws<SyncTerminalException>();
    check(api.completionCalls).equals(0);
  });

  // A pull can rewrite the answer's row, mark and all: the op the server
  // took still says so. An op queued before the op kept it has only the row.
  for (final (label, pulledSince) in const [
    ('its answer still marked', false),
    ('a pull since replaced its answer', true),
  ]) {
    test('a recreated runner treats an accepted turn as pull-only recovery '
        '($label)', () async {
      const chatId = 'crash-window-chat';
      const assistantId = 'crash-window-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final release = Completer<void>()..complete();
      final api = _GatedCompletionApi(release);
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[
        _user('user', 'hello'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      const queued = RequestCompletionPayload(
        assistantMessageId: assistantId,
        model: 'model-1',
      );
      final seq = pulledSince
          ? await db.outboxDao.enqueue(
              kind: OutboxKind.requestCompletion,
              chatId: chatId,
              payload: queued.toJson(),
            )
          : null;
      final owner = captureOpenWebUiCompletionOwner(
        container,
        chatId: chatId,
        database: db,
        api: api,
      );
      await beginOpenWebUiCompletionSubmission(
        container,
        owner: owner,
        assistantMessageId: assistantId,
      );
      if (pulledSince) {
        // The server's copy of the answer, still running.
        await container
            .read(chatLocksProvider)
            .runExclusive(
              chatId,
              () => db.chatsDao.mergeServerChat(
                server: ChatBlobMapper.blobToRows(
                  chatId: chatId,
                  title: 'A',
                  createdAt: 1,
                  updatedAt: 2,
                  blob: <String, dynamic>{
                    'title': 'A',
                    'history': <String, dynamic>{
                      'currentId': assistantId,
                      'messages': <String, dynamic>{
                        assistantId: <String, dynamic>{
                          'id': assistantId,
                          'parentId': null,
                          'childrenIds': <String>[],
                          'role': 'assistant',
                          'content': 'The grey',
                          'model': 'model-1',
                          'timestamp': 1,
                          'done': false,
                        },
                      },
                    },
                  },
                ),
              ),
            );
      }

      final runnerProvider = Provider<RequestCompletionRunner>(
        (ref) => ChatRequestCompletionRunner(
          ref,
          recoveryAttempts: 1,
          recoveryDelay: Duration.zero,
        ),
      );
      final runner = container.read(runnerProvider);
      final run = runner.run(
        chatId: chatId,
        payload: seq == null
            ? queued.toJson()
            : jsonDecode((await db.outboxDao.opBySeq(seq))!.payload)
                  as Map<String, dynamic>,
      );
      // The server's own copy says it is unfinished: it is come back to.
      await (pulledSince ? check(run).throws<OutboxDeferralException>() : run);

      check(api.completionCalls).equals(0);
      check(syncEngine.pulls).equals(1);
      final persisted = await db.messagesDao.getMessage(chatId, assistantId);
      final payload = jsonDecode(persisted!.payload) as Map<String, dynamic>;
      check(payload['done']).equals(!pulledSince);
      check(payload['error'] == null).equals(pulledSince);
    });
  }

  test(
    'drain and pull failure settles the captured placeholder explicitly',
    () async {
      const chatId = 'drain-failure-chat';
      const assistantId = 'drain-failure-assistant';
      await _seedChat(db, chatId, assistantId: assistantId);
      final release = Completer<void>()..complete();
      final api = _GatedCompletionApi(release);
      final syncEngine = _PersistingSyncEngine(db, api, throwOnPull: true);
      final messages = <ChatMessage>[
        _user('user', 'hello'),
        _streamingAssistant(assistantId, ''),
      ];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      var aborted = false;
      final session = ChatCompletionSession.httpStream(
        messageId: assistantId,
        conversationId: chatId,
        byteStream: Stream<List<int>>.error(StateError('stream failed')),
        abort: () async {
          aborted = true;
        },
      );

      await finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
        container,
        session: session,
        chatId: chatId,
        assistantMessageId: assistantId,
        recoveryAttempts: 2,
        recoveryDelay: Duration.zero,
      );

      check(aborted).isTrue();
      check(syncEngine.pulls).equals(2);
      final persisted = await db.messagesDao.getMessage(chatId, assistantId);
      final payload = jsonDecode(persisted!.payload) as Map<String, dynamic>;
      check(payload['done'] as bool).isTrue();
      check(payload['error']).isNotNull();
    },
  );

  // Pullfrog 4651773023.
  test('a held reply abandoned as its client closes leaves the turn queued, '
      'neither recovered nor failed', () async {
    const chatId = 'abandoned-chat';
    const assistantId = 'abandoned-assistant';
    await _seedChat(db, chatId, assistantId: assistantId);
    final release = Completer<void>()..complete();
    final api = _GatedCompletionApi(release);
    final syncEngine = _PersistingSyncEngine(db, api);
    final messages = <ChatMessage>[
      _user('user', 'hello'),
      _streamingAssistant(assistantId, ''),
    ];
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: syncEngine,
    );
    addTearDown(container.dispose);
    final session = ChatCompletionSession.httpStream(
      messageId: assistantId,
      conversationId: chatId,
      byteStream: Stream<List<int>>.error(const HeldReplyAbandoned()),
      abort: () async {},
    );

    await check(
      finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
        container,
        session: session,
        chatId: chatId,
        assistantMessageId: assistantId,
        recoveryAttempts: 2,
        recoveryDelay: Duration.zero,
      ),
    ).throws<OutboxDeferralException>();

    check(syncEngine.pulls).equals(0);
    final payload = jsonDecode(
      (await db.messagesDao.getMessage(chatId, assistantId))!.payload,
    ) as Map<String, dynamic>;
    check(payload['error']).isNull();
    check(payload['done']).not((it) => it.equals(true));
  });

  // Greptile 4651926090, Pullfrog 4651927642.
  test('a held reply whose client closed before its wait was listened to '
      'leaves the turn queued', () async {
    const chatId = 'closed-first-chat';
    const assistantId = 'closed-first-assistant';
    await _seedChat(db, chatId, assistantId: assistantId);
    final release = Completer<void>()..complete();
    final api = _GatedCompletionApi(release);
    final syncEngine = _PersistingSyncEngine(db, api);
    final messages = <ChatMessage>[
      _user('user', 'hello'),
      _streamingAssistant(assistantId, ''),
    ];
    final container = _container(
      db: db,
      active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
      messages: messages,
      api: api,
      syncEngine: syncEngine,
    );
    addTearDown(container.dispose);
    // A request the server holds past its wait: its saved reply is waited for.
    final held = ApiService(
      serverConfig: const ServerConfig(
        id: 'held',
        name: 'Held',
        url: 'https://example.com',
      ),
      workerManager: WorkerManager(),
    );
    held.dio
      ..httpClientAdapter = _ReplyHeldPastItsWait()
      ..interceptors.clear();
    final session = await held.sendMessageSession(
      messages: const [
        {'role': 'user', 'content': 'hello'},
      ],
      model: 'model-1',
      conversationId: chatId,
      responseMessageId: assistantId,
    );
    // Shutdown cuts the client before the wait is listened to.
    held.closeNow();

    await check(
      finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
        container,
        session: session,
        chatId: chatId,
        assistantMessageId: assistantId,
        recoveryAttempts: 2,
        recoveryDelay: Duration.zero,
      ),
    ).throws<OutboxDeferralException>();

    check(syncEngine.pulls).equals(0);
    final payload = jsonDecode(
      (await db.messagesDao.getMessage(chatId, assistantId))!.payload,
    ) as Map<String, dynamic>;
    check(payload['error']).isNull();
    check(payload['done']).not((it) => it.equals(true));
  });

  test(
    'socket bind loss returns unattached and cannot mutate the new chat',
    () async {
      final releasePost = Completer<void>()..complete();
      final api = _GatedCompletionApi(releasePost);
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final aMessages = <ChatMessage>[_streamingAssistant('assistant-a', '')];
      final container = _container(
        db: db,
        active: _conversation('chat-a', aMessages, ChatStorageKind.openWebUi),
        messages: aMessages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      final releaseConnection = Completer<void>();
      final socket = _GatedSocketService(releaseConnection);
      addTearDown(socket.dispose);
      var owns = true;

      final dispatch = dispatchChatTransport(
        ref: container,
        session: ChatCompletionSession.taskSocket(
          messageId: 'assistant-a',
          conversationId: 'chat-a',
          taskId: 'task-a',
        ),
        assistantMessageId: 'assistant-a',
        modelId: 'model-1',
        modelItem: const <String, dynamic>{'id': 'model-1'},
        activeConversationId: 'chat-a',
        api: api,
        socketService: socket,
        workerManager: WorkerManager(),
        webSearchEnabled: false,
        imageGenerationEnabled: false,
        isBackgroundFlow: false,
        modelUsesReasoning: false,
        toolsEnabled: false,
        isTemporary: false,
        ownsActiveConversation: () => owns,
      );
      await socket.connectionEntered.future;
      final bMessages = <ChatMessage>[
        _streamingAssistant('assistant-b', 'B exact bytes'),
      ];
      final bSnapshot = _snapshot(bMessages);
      owns = false;
      container.read(chatMessagesProvider.notifier).setMessages(bMessages);
      releaseConnection.complete();

      check(await dispatch).isFalse();
      check(_snapshot(container.read(chatMessagesProvider))).equals(bSnapshot);
    },
  );

  test(
    'chat inactive clears global activity after foreground ownership changes',
    () async {
      final releasePost = Completer<void>()..complete();
      final api = _GatedCompletionApi(releasePost);
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[_streamingAssistant('assistant-a', '')];
      final container = _container(
        db: db,
        active: _conversation('chat-a', messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      final socket = _CountingPassiveSocketService();
      addTearDown(socket.dispose);
      var owns = true;

      final attached = await dispatchChatTransport(
        ref: container,
        session: ChatCompletionSession.taskSocket(
          messageId: 'assistant-a',
          sessionId: 'passive-socket',
          conversationId: 'chat-a',
          taskId: 'task-a',
        ),
        assistantMessageId: 'assistant-a',
        modelId: 'model-1',
        modelItem: const <String, dynamic>{'id': 'model-1'},
        activeConversationId: 'chat-a',
        api: api,
        socketService: socket,
        workerManager: WorkerManager(),
        webSearchEnabled: false,
        imageGenerationEnabled: false,
        isBackgroundFlow: false,
        modelUsesReasoning: false,
        toolsEnabled: false,
        isTemporary: false,
        ownsActiveConversation: () => owns,
      );
      check(attached).isTrue();
      check(container.read(activeChatIdsProvider)).contains('chat-a');

      owns = false;
      socket.emitChatEvent(
        type: 'chat:active',
        payload: const <String, dynamic>{'active': false},
        chatId: 'chat-a',
        messageId: 'assistant-a',
        sessionId: 'passive-socket',
      );
      await Future<void>.delayed(Duration.zero);

      check(container.read(activeChatIdsProvider))
          .not((activeIds) => activeIds.contains('chat-a'));
    },
  );

  test(
    'synchronous buffered completion is not re-registered after teardown',
    () async {
      final releasePost = Completer<void>()..complete();
      final api = _GatedCompletionApi(releasePost);
      final syncEngine = _PersistingSyncEngine(db, api, landResponse: false);
      final messages = <ChatMessage>[_streamingAssistant('assistant-a', '')];
      final container = _container(
        db: db,
        active: _conversation(
          'local:chat-a',
          messages,
          ChatStorageKind.openWebUi,
        ),
        messages: messages,
        api: api,
        syncEngine: syncEngine,
      );
      addTearDown(container.dispose);
      final socket = _SynchronousCompletionSocketService();
      addTearDown(socket.dispose);

      final attached = await dispatchChatTransport(
        ref: container,
        session: ChatCompletionSession.taskSocket(
          messageId: 'assistant-a',
          conversationId: 'local:chat-a',
          taskId: 'task-a',
        ),
        assistantMessageId: 'assistant-a',
        modelId: 'model-1',
        modelItem: const <String, dynamic>{'id': 'model-1'},
        activeConversationId: 'local:chat-a',
        api: api,
        socketService: socket,
        workerManager: WorkerManager(),
        webSearchEnabled: false,
        imageGenerationEnabled: false,
        isBackgroundFlow: false,
        modelUsesReasoning: false,
        toolsEnabled: false,
        isTemporary: true,
      );

      final notifier = container.read(
        chatMessagesProvider.notifier,
      ) as _TestMessagesNotifier;
      check(attached).isTrue();
      check(container.read(chatMessagesProvider).single.content)
          .equals('Already completed');
      check(container.read(chatMessagesProvider).single.isStreaming).isFalse();
      check(socket.chatSubscriptionDisposals).equals(1);
      check(socket.channelRegistrationCalls).equals(0);
      check(notifier.socketRegistrationCalls).equals(0);
    },
  );

  test(
    'stale OpenWebUI remap is rejected after the selected server changes',
    () async {
      final dbB = AppDatabase(NativeDatabase.memory());
      addTearDown(dbB.close);
      final apiA = _GatedCompletionApi(Completer<void>()..complete());
      final apiB = _GatedCompletionApi(Completer<void>()..complete());
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(apiA),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('local-a', const [], ChatStorageKind.openWebUi));
      container
          .read(activeConversationInPlaceRemapProvider.notifier)
          .mark(fromId: 'local-a', toId: 'server-id');

      container.updateOverrides([
        appDatabaseProvider.overrideWithValue(dbB),
        apiServiceProvider.overrideWithValue(apiB),
      ]);
      check(container.read(appDatabaseProvider)).identicalTo(dbB);
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('server-id', const [], ChatStorageKind.openWebUi));

      check(isActiveConversationInPlaceRemap(container, 'local-a', 'server-id'))
          .isFalse();
    },
  );

  test(
    'OpenWebUI storage keeps its remap fence after a direct transport turn',
    () {
      final api = _GatedCompletionApi(Completer<void>()..complete());
      final epoch = Object();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(api),
          openWebUiAuthSessionEpochProvider.overrideWithValue(epoch),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation(
              'local-direct-turn',
              const <ChatMessage>[],
              ChatStorageKind.openWebUi,
              backend: kDirectTransport,
            ),
          );

      container
          .read(activeConversationProvider.notifier)
          .remapIdInPlace(
            fromId: 'local-direct-turn',
            toId: 'server-direct-turn',
          );

      final remap = container.read(activeConversationInPlaceRemapProvider);
      check(remap).isNotNull();
      check(remap!.namespace)
          .equals(ActiveConversationRemapNamespace.openWebUi);
      check(remap.openWebUiDatabase).identicalTo(db);
      check(remap.openWebUiApi).identicalTo(api);
      check(remap.openWebUiAuthSessionEpoch).identicalTo(epoch);
      check(
        isActiveConversationInPlaceRemap(
          container,
          'local-direct-turn',
          'server-direct-turn',
        ),
      ).isTrue();
    },
  );

  test(
    'OpenWebUI storage keeps passive sync after a direct transport turn',
    () {
      final api = _GatedCompletionApi(Completer<void>()..complete());
      final socket = _CountingPassiveSocketService();
      addTearDown(socket.dispose);
      final active = _conversation(
        'server-direct-turn',
        <ChatMessage>[_user('user-direct-turn', 'Hello')],
        ChatStorageKind.openWebUi,
        backend: kDirectTransport,
      );
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(api),
          socketServiceProvider.overrideWithValue(socket),
          activeConversationProvider.overrideWith(() => _SeededActive(active)),
        ],
      );
      addTearDown(container.dispose);
      container.read(openWebUiDatabaseAccessProvider.notifier).open();

      check(container.read(chatMessagesProvider)).deepEquals(active.messages);
      check(socket.chatRegistrationCalls).equals(1);
    },
  );

  test('Hermes remap cannot disguise a later direct conversation switch', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final hermes = Conversation(
      id: 'shared-from',
      title: 'Hermes',
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
      metadata: const <String, dynamic>{'backend': 'hermes'},
    );
    container.read(activeConversationProvider.notifier).set(hermes);
    container
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(
          fromId: 'shared-from',
          toId: 'shared-to',
          namespace: ActiveConversationRemapNamespace.hermes,
        );
    container
        .read(activeConversationProvider.notifier)
        .set(_conversation('shared-to', const [], ChatStorageKind.directLocal));

    check(
      isActiveConversationInPlaceRemap(container, 'shared-from', 'shared-to'),
    ).isFalse();
  });

  // Account A and account B each hold a chat with the same id in a database
  // of their own, each with a history, as a pulled chat has. The switch
  // replaces A's database, API and sign-in with B's while the chat is open.
  // Every list the open chat shows from then on is B's: a write to A's
  // database, at any point of B's first read of its own, never appears.
  group('a same-id server switch', () {
    const chatId = 'same-live-chat';
    const assistantId = 'same-live-assistant';
    // Long enough to be assembled by the worker, so B's first read can be
    // held while it runs.
    final bStored =
        'B stored bytes ${'b' * kLocalConversationWorkerPayloadThreshold}';

    for (final backend in <String?>[null, kDirectTransport]) {
      final transport = backend == null
          ? 'same-id server switch tears down A and rejects a late A '
                'database emission'
          : 'direct transport in OpenWebUI storage tears down with its '
                'account context';
      for (final point in _LateWrite.values) {
        test('$transport: written ${point.label}', () async {
          final dbB = AppDatabase(NativeDatabase.memory());
          addTearDown(dbB.close);
          await _seedChat(
            db,
            chatId,
            assistantId: assistantId,
            assistantContent: 'A original',
            withHistory: true,
          );
          await _seedChat(
            dbB,
            chatId,
            assistantId: assistantId,
            assistantContent: bStored,
            withHistory: true,
          );
          final worker = _HeldWorker(holding: point == _LateWrite.duringRead);
          final workers = WorkerManager(worker: worker);
          final apiA = _GatedCompletionApi(Completer<void>()..complete());
          final apiB = _GatedCompletionApi(Completer<void>()..complete());
          final container = ProviderContainer(
            overrides: [
              appDatabaseProvider.overrideWithValue(db),
              apiServiceProvider.overrideWithValue(apiA),
              socketServiceProvider.overrideWithValue(null),
              workerManagerProvider.overrideWithValue(workers),
            ],
          );
          addTearDown(container.dispose);
          container.read(openWebUiDatabaseAccessProvider.notifier).open();
          container
              .read(activeConversationProvider.notifier)
              .set(
                _conversation(
                  chatId,
                  [_streamingAssistant(assistantId, 'A original')],
                  ChatStorageKind.openWebUi,
                  backend: backend,
                ),
              );
          final shown = <String>{};
          final bRead = Completer<void>();
          container.listen(chatMessagesProvider, (_, next) {
            for (final message in next) {
              shown.add(message.content);
            }
            if (next.any((m) => m.content == bStored) && !bRead.isCompleted) {
              bRead.complete();
            }
          }, fireImmediately: true);
          var transportDisposals = 0;
          container.read(chatMessagesProvider.notifier).setSocketSubscriptions(
            assistantId,
            <void Function()>[() => transportDisposals++],
          );

          container
              .read(activeConversationProvider.notifier)
              .set(
                _conversation(
                  chatId,
                  [_streamingAssistant(assistantId, 'B exact bytes')],
                  ChatStorageKind.openWebUi,
                  backend: backend,
                ),
              );
          container.updateOverrides([
            appDatabaseProvider.overrideWithValue(dbB),
            apiServiceProvider.overrideWithValue(apiB),
            socketServiceProvider.overrideWithValue(null),
            workerManagerProvider.overrideWithValue(workers),
          ]);
          check(container.read(appDatabaseProvider)).identicalTo(dbB);

          Future<void> lateWriteToA(String content) =>
              db.messagesDao.upsertLocalEcho(
                MessageRowData(
                  id: assistantId,
                  chatId: chatId,
                  role: 'assistant',
                  content: content,
                  createdAt: 2,
                  orderIndex: 1,
                  payload: <String, dynamic>{
                    'id': assistantId,
                    'role': 'assistant',
                    'content': content,
                    'timestamp': 2,
                    'done': true,
                  },
                ),
              );
          switch (point) {
            case _LateWrite.beforeRead:
              await lateWriteToA('late A database bytes');
            case _LateWrite.duringRead:
              await worker.asked.future;
              await lateWriteToA('late A database bytes');
              worker.release.complete();
            case _LateWrite.afterRead:
              break;
          }
          await bRead.future;
          check(shown).contains(bStored);

          // A write to A's database after B's read, then one to B's: B's is
          // shown, A's never is.
          worker.holding = false;
          await lateWriteToA('later A database bytes');
          final bWritten = Completer<void>();
          final sub = container.listen(chatMessagesProvider, (_, next) {
            if (next.any((m) => m.content == 'B later bytes') &&
                !bWritten.isCompleted) {
              bWritten.complete();
            }
          });
          addTearDown(sub.close);
          await dbB.messagesDao.upsertLocalEcho(
            MessageRowData(
              id: assistantId,
              chatId: chatId,
              role: 'assistant',
              content: 'B later bytes',
              createdAt: 3,
              orderIndex: 1,
              payload: const <String, dynamic>{
                'id': assistantId,
                'role': 'assistant',
                'content': 'B later bytes',
                'timestamp': 3,
                'done': true,
              },
            ),
          );
          await bWritten.future;

          check(transportDisposals).equals(1);
          check(shown)
            ..not((it) => it.contains('late A database bytes'))
            ..not((it) => it.contains('later A database bytes'));
          check(container.read(chatMessagesProvider).map((m) => m.content))
              .deepEquals(['B later bytes']);
        });
      }
    }
  });

  test(
    'pull fallback never crosses into the API selected after its await',
    () async {
      final dbB = AppDatabase(NativeDatabase.memory());
      addTearDown(dbB.close);
      final apiA = _CountingConversationApi('pull-a');
      final apiB = _CountingConversationApi('pull-b');
      final sync = _GatedNullPullSyncEngine();
      final authEpoch = Object();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(apiA),
          syncEngineProvider.overrideWith(() => sync),
          openWebUiAuthSessionEpochProvider.overrideWithValue(authEpoch),
        ],
      );
      addTearDown(container.dispose);

      final pull = pullChatOrFetch(container, 'same-chat-id');
      await sync.entered.future;
      container.updateOverrides([
        appDatabaseProvider.overrideWithValue(dbB),
        apiServiceProvider.overrideWithValue(apiB),
        syncEngineProvider.overrideWith(_GatedNullPullSyncEngine.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(authEpoch),
      ]);
      sync.release.complete();

      check(await pull).isNull();
      check(apiA.getConversationCalls).equals(0);
      check(apiB.getConversationCalls).equals(0);
    },
  );

  group('saved chat settings reach every Open WebUI request path', () {
    const chatId = 'settings-chat';
    const assistantId = 'settings-assistant';

    Future<_GatedCompletionApi> replay({
      required RequestCompletionPayload payload,
      Map<String, dynamic>? storedParams,
      required bool foreground,
      Map<String, dynamic> globalSettings = const {},
      Map<String, dynamic> foregroundParams = const {},
      String? legacySystem,
    }) async {
      await _seedChat(
        db,
        chatId,
        assistantId: assistantId,
        storedParams: storedParams,
      );
      final api = _GatedCompletionApi(Completer<void>()..complete())
        ..settings = globalSettings;
      final messages = foreground
          ? <ChatMessage>[
              _user('settings-user', 'hello'),
              _streamingAssistant(assistantId, ''),
            ]
          : <ChatMessage>[_user('foreground-user', 'a different chat')];
      final active =
          _conversation(
            foreground ? chatId : 'foreground-chat',
            messages,
            ChatStorageKind.openWebUi,
          ).copyWith(
            chatParams: foreground ? const {} : foregroundParams,
            systemPrompt: foreground ? legacySystem : null,
          );
      final container = _container(
        db: db,
        active: active,
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
      );
      addTearDown(container.dispose);
      await container
          .read(
            Provider<RequestCompletionRunner>(
              (ref) => ChatRequestCompletionRunner(ref),
            ),
          )
          .run(chatId: chatId, payload: payload.toJson());
      return api;
    }

    RequestCompletionPayload payloadWith(
      OpenWebUiChatSettingsSnapshot? snapshot,
    ) => RequestCompletionPayload(
      assistantMessageId: assistantId,
      model: 'model-1',
      chatSettings: snapshot,
    );

    String? systemOf(_GatedCompletionApi api) => api.submittedMessages
        ?.where((m) => m['role'] == 'system')
        .map((m) => m['content'] as String)
        .firstOrNull;

    for (final foreground in [true, false]) {
      final path = foreground ? 'live' : 'headless';

      test(
        '$path replay uses the admitted settings, not a later edit',
        () async {
          final api = await replay(
            foreground: foreground,
            storedParams: {'system': 'Edited later', 'temperature': 0.9},
            payload: payloadWith(
              OpenWebUiChatSettingsSnapshot(
                params: {'system': 'Admitted', 'temperature': 0.1},
                reasoningEffort: 'high',
              ),
            ),
          );

          check(api.submittedChatParams)
              .isNotNull()
              .deepEquals({'system': 'Admitted', 'temperature': 0.1});
          check(systemOf(api)).equals('Admitted');
          check(api.submittedReasoningEffort).equals('high');
        },
      );

      test(
        '$path replay of an older op reads the chat\'s stored params',
        () async {
          final api = await replay(
            foreground: foreground,
            storedParams: {'system': 'Stored', 'seed': 5},
            payload: payloadWith(null),
          );

          check(api.submittedChatParams)
              .isNotNull()
              .deepEquals({'system': 'Stored', 'seed': 5});
          check(systemOf(api)).equals('Stored');
        },
      );

      test(
        '$path replay of an empty snapshot ignores params gained since',
        () async {
          final api = await replay(
            foreground: foreground,
            storedParams: {'system': 'Gained later', 'temperature': 0.9},
            payload: payloadWith(OpenWebUiChatSettingsSnapshot()),
          );

          check(api.submittedChatParams).isNotNull().isEmpty();
          check(systemOf(api)).isNull();
        },
      );

      test(
        '$path replay: an explicit empty system replaces the global prompt',
        () async {
          final api = await replay(
            foreground: foreground,
            payload: payloadWith(
              OpenWebUiChatSettingsSnapshot(params: {'system': ''}),
            ),
            globalSettings: {
              'ui': {'system': 'Global prompt'},
            },
          );

          check(api.submittedMessages).isNotNull().deepEquals([
            {'role': 'system', 'content': ''},
          ]);
        },
      );

      test(
        '$path replay: with no chat prompt the global one applies',
        () async {
          final api = await replay(
            foreground: foreground,
            payload: payloadWith(OpenWebUiChatSettingsSnapshot()),
            globalSettings: {
              'ui': {'system': 'Global prompt'},
            },
          );

          check(systemOf(api)).equals('Global prompt');
        },
      );
    }

    test(
      'headless replay reads the target chat, never the one on screen',
      () async {
        final api = await replay(
          foreground: false,
          storedParams: {'seed': 1},
          foregroundParams: {'seed': 2, 'system': 'ON SCREEN'},
          payload: payloadWith(null),
        );

        check(api.submittedChatParams).isNotNull().deepEquals({'seed': 1});
        check(systemOf(api)).isNull();
      },
    );

    test(
      'live replay keeps the legacy chat.system when params have none',
      () async {
        final api = await replay(
          foreground: true,
          legacySystem: 'Legacy prompt',
          payload: payloadWith(OpenWebUiChatSettingsSnapshot()),
        );

        check(systemOf(api)).equals('Legacy prompt');
      },
    );

    test(
      'inline send reads the stored params, not a stale in-memory copy',
      () async {
        await _seedChat(
          db,
          chatId,
          storedParams: {'seed': 5, 'system': 'Stored'},
        );
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final container = _container(
          db: db,
          active: _conversation(
            chatId,
            messages,
            ChatStorageKind.openWebUi,
          ).copyWith(chatParams: {'seed': 0}),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await sendMessageWithContainer(container, 'next turn', null);

        check(api.submittedChatParams)
            .isNotNull()
            .deepEquals({'seed': 5, 'system': 'Stored'});
        check(systemOf(api)).equals('Stored');
      },
    );

    test(
      'inline send in a brand-new chat carries the draft settings',
      () async {
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final container = _container(
          db: db,
          active: null,
          messages: const [],
          api: api,
          syncEngine: _PersistingSyncEngine(db, api),
        );
        addTearDown(container.dispose);
        container.read(pendingOpenWebUiChatSettingsProvider.notifier).replace({
          'system': 'Draft prompt',
          'temperature': 0.2,
        });

        await sendMessageWithContainer(container, 'first turn', null);

        check(api.createdChatParams)
            .isNotNull()
            .deepEquals({'system': 'Draft prompt', 'temperature': 0.2});
        check(api.submittedChatParams)
            .isNotNull()
            .deepEquals({'system': 'Draft prompt', 'temperature': 0.2});
        check(systemOf(api)).equals('Draft prompt');
        // The chat now exists and owns them; the draft does not linger.
        check(container.read(pendingOpenWebUiChatSettingsProvider)).isEmpty();
        check(container.read(activeConversationProvider)!.chatParams)
            .deepEquals({'system': 'Draft prompt', 'temperature': 0.2});
      },
    );

    test(
      'regeneration reads the stored params, not a stale in-memory copy',
      () async {
        await _seedChat(
          db,
          chatId,
          storedParams: {'seed': 5, 'system': 'Stored'},
        );
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final messages = <ChatMessage>[
          _user('u1', 'question'),
          ChatMessage(
            id: 'a1',
            role: 'assistant',
            content: 'first answer',
            timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
            model: 'model-1',
          ),
        ];
        final container = _container(
          db: db,
          active: _conversation(
            chatId,
            messages,
            ChatStorageKind.openWebUi,
          ).copyWith(chatParams: {'seed': 0}),
          messages: messages,
          api: api,
          syncEngine: _PersistingSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await regenerateMessage(container, 'question', null);

        check(api.completionCalls).equals(1);
        check(api.submittedChatParams)
            .isNotNull()
            .deepEquals({'seed': 5, 'system': 'Stored'});
        check(systemOf(api)).equals('Stored');
      },
    );

    group('durable admission', () {
      Future<List<OutboxOp>> pendingOps(String id) =>
          db.outboxDao.pendingForChat(id);

      RequestCompletionPayload completionOf(List<OutboxOp> ops) =>
          RequestCompletionPayload.fromJson(
            jsonDecode(
              ops.singleWhere((op) => op.kind == 'requestCompletion').payload,
            ) as Map<String, dynamic>,
          );

      test('a voice reply is stored as a finished answer, and runs nothing', () async {
        await _seedChat(db, chatId);
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);
        const userVoice = {'call_id': 'call-1', 'input_item_id': 'item-1'};
        const replyVoice = {
          'call_id': 'call-1',
          'model': 'gpt-realtime',
          'speech': [
            {'item_id': 'speech-1', 'transcript': 'Hi! How can I help?'},
          ],
        };

        await durableSend(
          container,
          'Hello',
          null,
          contextAttachments: const [],
          voice: const ChatSendVoiceContext.answered(
            userVoice: userVoice,
            reply: ChatVoiceReply(
              text: 'Hi! How can I help?',
              model: 'gpt-realtime',
              voice: replyVoice,
            ),
          ),
        );

        check((await pendingOps(chatId)).map((op) => op.kind))
            .not((it) => it.contains('requestCompletion'));
        final rows = await db.messagesDao.getForChat(chatId);
        final user = jsonDecode(
          rows.singleWhere((row) => row.content == 'Hello').payload,
        ) as Map<String, dynamic>;
        check(user['meta']).isA<Map<String, dynamic>>().deepEquals({
          'voice': userVoice,
        });
        final reply = rows.singleWhere((row) => row.role == 'assistant');
        check(reply.content).equals('Hi! How can I help?');
        check(reply.model).equals('gpt-realtime');
        final payload = jsonDecode(reply.payload) as Map<String, dynamic>;
        check(payload['done']).equals(true);
        check(payload['meta']).isA<Map<String, dynamic>>().deepEquals({
          'voice': replyVoice,
        });
        final shown = container.read(chatMessagesProvider).last;
        check(shown.isStreaming).isFalse();
        check(shown.content).equals('Hi! How can I help?');
        check(api.completionCalls).equals(0);
      });

      test('a delegated voice turn is admitted like a typed one, marked as said', () async {
        await _seedChat(db, chatId);
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await durableSend(
          container,
          'Weather in Oslo?',
          null,
          contextAttachments: const [],
          voice: const ChatSendVoiceContext.delegated(
            userVoice: {'call_id': 'call-1', 'input_item_id': 'item-2'},
          ),
        );

        check((await pendingOps(chatId)).map((op) => op.kind))
            .contains('requestCompletion');
        final user = (await db.messagesDao.getForChat(chatId))
            .singleWhere((row) => row.content == 'Weather in Oslo?');
        check((jsonDecode(user.payload) as Map)['meta'])
            .isA<Map<dynamic, dynamic>>()
            .deepEquals({
              'voice': {'call_id': 'call-1', 'input_item_id': 'item-2'},
            });
      });

      group('a chat a voice reply starts', () {
        const exchange = ChatSendVoiceContext.answered(
          userVoice: {'call_id': 'call-1', 'input_item_id': 'item-1'},
          reply: ChatVoiceReply(
            text: 'Sure, here is a plan.',
            model: 'gpt-realtime',
            voice: {'call_id': 'call-1', 'model': 'gpt-realtime'},
          ),
        );

        // The titling and tagging the send left to itself.
        late Future<void> made;

        ProviderContainer opened(
          _VoiceMetadataApi api, {
          _RemappingSyncEngine? engine,
          ApiService? Function()? rebuiltApi,
        }) {
          final container = _container(
            db: db,
            active: null,
            messages: const [],
            api: api,
            rebuiltApi: rebuiltApi,
            syncEngine:
                engine ?? _RemappingSyncEngine(db, api, remapOnDrain: true),
            extraOverrides: [
              voiceChatMetadataDetachedProvider.overrideWithValue(
                (run) => made = run,
              ),
            ],
          );
          addTearDown(container.dispose);
          return container;
        }

        Future<void> say(ProviderContainer container) => durableSend(
          container,
          'Plan a weekend in Oslo',
          null,
          contextAttachments: const [],
          voice: exchange,
        );

        test('is titled and tagged once its creation lands', () async {
          final api = _VoiceMetadataApi();
          await say(opened(api));
          await made;

          check(api.taskChatIds).deepEquals(['server-chat', 'server-chat']);
          check(api.taskMessages).isNotNull().deepEquals([
            {'role': 'user', 'content': 'Plan a weekend in Oslo'},
          ]);
          check(api.renamed).deepEquals([('server-chat', 'Weekend in Oslo')]);
          check(api.tagged).deepEquals([('server-chat', 'Travel')]);
          check(api.completionCalls).equals(0);
          // Each goes with the session that sent, so a sign-in change on the
          // way cancels it rather than sending it as another account.
          check(api.requests).deepEquals({
            'settings': true,
            'title': true,
            'chat': true,
            'rename': true,
            'tags': true,
            'tag': true,
          });
          // The list and the open chat show it without waiting for a pull.
          check((await db.chatsDao.getChat('server-chat'))?.title)
              .equals('Weekend in Oslo');
        });

        test('keeps a title the user gave it while it synced', () async {
          final api = _VoiceMetadataApi();
          final engine = _RemappingSyncEngine(db, api, remapOnDrain: false);
          await say(opened(api, engine: engine));
          // Renamed here or on the web before the creation landed.
          api.serverTitle = 'My trip';
          await engine.landCreation();
          await made;

          check(api.taskChatIds).deepEquals(['server-chat', 'server-chat']);
          check(api.renamed).isEmpty();
          check(api.tagged).deepEquals([('server-chat', 'Travel')]);
        });

        test('keeps a name given here the server has not heard of', () async {
          final api = _VoiceMetadataApi();
          final engine = _RemappingSyncEngine(db, api, remapOnDrain: false);
          final app = opened(api, engine: engine);
          await say(app);
          final id = app.read(activeConversationProvider)!.id;
          await renameOpenWebUiConversation(app, id, 'My trip');
          await engine.landCreation();
          await made;

          check(api.requests).not((it) => it.containsKey('title'));
          check(api.renamed).isEmpty();
        });

        test('waits for a rename still reaching the server', () async {
          final api = _VoiceMetadataApi();
          final container = opened(api);
          // The user renames the chat while its title is being generated.
          final (renaming, renameSent) = (Completer<void>(), Completer<void>());
          api.answering['title'] = () => unawaited(
            container.read(chatTitleLocksProvider).runExclusive(
              'server-chat',
              () async {
                renaming.complete();
                await renameSent.future;
                api.serverTitle = 'My trip';
              },
            ),
          );
          await say(container);
          await renaming.future;
          await pumpEventQueue();
          renameSent.complete();
          await made;

          check(api.renamed).isEmpty();
          check(api.serverTitle).equals('My trip');
        });

        test('keeps a title another device gave it while its own was on '
            'its way back', () async {
          const elsewhere = 'Oslo, renamed elsewhere';
          final api = _VoiceMetadataApi()..renameResponse = Completer<void>();
          final container = opened(api);
          await say(container);
          await api.renameApplied.future;
          // Renamed on another device once the server took this title, and
          // stored here by a pull, in the chat's lock, before the answer to
          // this title's save came back.
          api.serverTitle = elsewhere;
          final locks = container.read(chatLocksProvider);
          final pulled = locks.runExclusive(
            'server-chat',
            () => db.chatsDao.updateServerGeneratedTitle(
              'server-chat',
              elsewhere,
            ),
          );
          api.renameResponse!.complete();
          await pulled;
          await api.tagAsked.future;
          await locks.runExclusive('server-chat', () async {});

          check((await db.chatsDao.getChat('server-chat'))!.title)
              .equals(elsewhere);
        });

        test('follows the auto-title and auto-tag settings', () async {
          final api = _VoiceMetadataApi()
            ..settings = const {
              'ui': {
                'title': {'auto': false},
                'autoTags': false,
              },
            };
          await say(opened(api));
          await made;

          check(api.settingsReads).equals(1);
          check(api.taskChatIds).isEmpty();
          check(api.renamed).isEmpty();
          check(api.tagged).isEmpty();
        });

        for (final (again, asks) in [('off', false), ('on', true), ('', false)]) {
          test('reads settings it could not read once more, and '
              '${again.isEmpty ? 'asks for nothing without' : 'finds $again'}',
              () async {
            final (api, rebuilt) = (_VoiceMetadataApi(), _VoiceMetadataApi());
            ApiService? inUse;
            final container = opened(api, rebuiltApi: () => inUse);
            Never refuse() => throw StateError('the client is closed');
            api.answering['settings'] = () {
              inUse = rebuilt;
              container.invalidate(apiServiceProvider);
              refuse();
            };
            if (again == 'off') {
              rebuilt.settings = const {'autoTags': false, 'title': {'auto': false}};
            }
            if (again.isEmpty) rebuilt.answering['settings'] = refuse;
            await say(container);
            await made;

            check(api.taskChatIds).isEmpty();
            check(rebuilt.taskChatIds.isNotEmpty).equals(asks);
            check((api.settingsReads, rebuilt.settingsReads)).equals((1, 1));
          });
        }

        for (final (point, request) in [
          ('while the model writes the title', 'title'),
          ('just before the title is saved', 'chat'),
        ]) {
          test('goes on through the client rebuilt $point', () async {
            final (api, rebuilt) = (_VoiceMetadataApi(), _VoiceMetadataApi());
            ApiService? inUse;
            final container = opened(api, rebuiltApi: () => inUse);
            api.answering[request] = () {
              inUse = rebuilt;
              container.invalidate(apiServiceProvider);
            };
            await say(container);
            await rebuilt.tagAsked.future;

            check(api.requests.keys.last).equals(request);
            check(rebuilt.serverTitle).equals('Weekend in Oslo');
            check(rebuilt.requests.values).not((it) => it.contains(false));
          });

          test('sends nothing more once the session changed $point', () async {
            final api = _VoiceMetadataApi();
            final container = opened(api);
            api.answering[request] = () =>
                container.invalidate(openWebUiAuthSessionEpochProvider);
            await say(container);
            await made;

            check(api.requests.keys.last).equals(request);
            check(api.renamed).isEmpty();
          });
        }

        Future<void> older() => Future.delayed(const Duration(minutes: 3));
        for (final (closed, arrange)
            in <(String, void Function(_RemappingSyncEngine, _VoiceMetadataApi, void Function()))>[
          ('it was sent', (engine, _, close) => engine.whileDraining = close),
          ('the model wrote', (_, api, close) => api.answering['title'] = close),
          ('older writes went first, for longer than it waits for its own',
            (engine, _, close) => engine.whileDraining = () {
              close();
              return older();
            }),
          ('another drain, busy that long, had its chat', (engine, _, close) => engine
            ..remapOnDrain = false
            ..whileDraining = close
            ..whileCreating = () => older().whenComplete(
              () => Timer(const Duration(minutes: 1), engine.landCreation),
            )),
        ]) {
          test('is saved, and titled, though its call closed while $closed', () {
            onFakeTime(() async {
              final api = _VoiceMetadataApi();
              final engine = _RemappingSyncEngine(db, api, remapOnDrain: true);
              final scope = ChatSessionScope.open(opened(api, engine: engine));
              const model = Model(id: 'model-1', name: 'Model 1');
              scope.container.read(selectedModelProvider.notifier).set(model);
              arrange(engine, api, scope.dispose);
              await say(scope.container);
              await made;

              check(api.renamed)
                  .deepEquals([('server-chat', 'Weekend in Oslo')]);
            });
          });
        }

        test('keeps its first title when its creation failed, and lands later '
            'than it waits, though other chats were still going out', () {
          onFakeTime(() async {
            final api = _VoiceMetadataApi();
            final engine = _RemappingSyncEngine(db, api, remapOnDrain: false);
            engine.whileDraining = () async {
              final id = await engine.localChatId();
              final create = await db.outboxDao.liveCreateForChat(id);
              await db.outboxDao.markFailedRetryable(create!.seq,
                  error: 'unreachable', nextAttemptAt: 0);
              Timer(const Duration(seconds: 150), engine.landCreation);
              await older();
            };
            await say(opened(api, engine: engine));
            await made;
            check(api.renamed).isEmpty();
          });
        });
      });

      test('an existing chat is admitted with its stored settings and replays them', () async {
        await _seedChat(
          db,
          chatId,
          storedParams: {'temperature': 0.3, 'system': ''},
        );
        final api = _GatedCompletionApi(Completer<void>()..complete());
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final container = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: api,
          syncEngine: _NoDrainSyncEngine(db, api),
        );
        addTearDown(container.dispose);

        await durableSend(container, 'queued turn', null);

        final admitted = completionOf(await pendingOps(chatId));
        check(admitted.chatSettings).isNotNull();
        check(admitted.chatSettings!.params)
            .deepEquals({'temperature': 0.3, 'system': ''});

        // The chat is edited after the user pressed send, before replay.
        await db.chatsDao.patchChatParamsWithOutbox(
          chatId,
          set: {'temperature': 1.7, 'system': 'Edited after'},
          updatedAt: 9,
        );
        final op = (await pendingOps(chatId))
            .singleWhere((op) => op.kind == 'requestCompletion');
        await container
            .read(
              Provider<RequestCompletionRunner>(
                (ref) => ChatRequestCompletionRunner(ref),
              ),
            )
            .run(
              chatId: chatId,
              payload: jsonDecode(op.payload) as Map<String, dynamic>,
            );

        check(api.submittedChatParams)
            .isNotNull()
            .deepEquals({'temperature': 0.3, 'system': ''});
      });

      test(
        'a chat with no params is admitted with an explicit empty snapshot',
        () async {
          await _seedChat(db, chatId);
          final api = _GatedCompletionApi(Completer<void>()..complete());
          final messages = <ChatMessage>[_user('u0', 'earlier')];
          final container = _container(
            db: db,
            active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
            messages: messages,
            api: api,
            syncEngine: _NoDrainSyncEngine(db, api),
          );
          addTearDown(container.dispose);

          await durableSend(container, 'queued turn', null);

          final admitted = completionOf(await pendingOps(chatId));
          check(admitted.chatSettings).isNotNull();
          check(admitted.chatSettings!.params).isEmpty();
        },
      );

      group('a committed admission is certified', () {
        test(
          'once the rows and the completion operation are committed, before the drain, naming that turn',
          () async {
            await _seedChat(db, chatId);
            final api = _GatedCompletionApi(Completer<void>()..complete());
            final events = <String>[];
            final engine = _OrderedDrainSyncEngine(db, api, events);
            final messages = <ChatMessage>[_user('u0', 'earlier')];
            final container = _container(
              db: db,
              active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
              messages: messages,
              api: api,
              syncEngine: engine,
            );
            addTearDown(container.dispose);

            ChatSendAdmissionReceipt? receipt;
            await durableSend(
              container,
              'queued turn',
              null,
              onAdmissionCommitted: (r) {
                events.add('receipt');
                receipt = r;
              },
            );

            check(events).deepEquals(['receipt', 'drain']);
            final stored = await db.messagesDao.getForChat(chatId);
            final ops = await pendingOps(chatId);
            check(receipt).isNotNull();
            check(receipt!.chatId).equals(chatId);
            check(
              stored.map((row) => row.id),
            ).contains(receipt!.userMessageId);
            check(
              stored.map((row) => row.id),
            ).contains(receipt!.assistantMessageId);
            check(completionOf(ops).assistantMessageId)
                .equals(receipt!.assistantMessageId);
            check(receipt!.owner.openWebUiApi).identicalTo(api);
          },
        );

        test(
          'a send that would take an inline path is refused before anything is written',
          () async {
            await _seedChat(db, chatId);
            final api = _GatedCompletionApi(Completer<void>()..complete());
            final messages = <ChatMessage>[_user('u0', 'earlier')];
            final container = _container(
              db: db,
              active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
              messages: messages,
              api: api,
              syncEngine: _NoDrainSyncEngine(db, api),
              // Not an Open WebUI model: ordinarily this goes inline.
              model: hermesSyntheticModel(),
              extraOverrides: [
                hermesApiServiceProvider.overrideWithValue(
                  HermesApiService(
                    config: const HermesConfig(
                      enabled: true,
                      baseUrl: 'https://agent.example.test',
                      apiKey: 'key',
                    ),
                    dio: Dio(),
                  ),
                ),
              ],
            );
            addTearDown(container.dispose);

            var certified = false;
            await check(
              durableSend(
                container,
                'queued turn',
                null,
                onAdmissionCommitted: (_) => certified = true,
              ),
            ).throws<ChatAdmissionNotDurableException>();

            check(certified).isFalse();
            check(container.read(chatMessagesProvider)).length.equals(1);
            check(await db.messagesDao.getForChat(chatId)).isEmpty();
            check(await pendingOps(chatId)).isEmpty();
          },
        );
      });

      group('global defaults are frozen with the turn', () {
        const user = User(
          id: 'u1',
          username: 'u1',
          email: 'u1@example.test',
          role: 'user',
        );

        // The settings document as the browser saves it: generation defaults
        // and the prompt under `ui`, plus an older root-level `params` that
        // must lose to them.
        Map<String, dynamic> settingsDoc({
          required double temperature,
          required String system,
          String? stop,
        }) => {
          'ui': {
            'params': {'temperature': temperature, 'stop': ?stop},
            'system': system,
          },
          'params': {'temperature': 0.8, 'seed': 99},
        };

        final signIn = Object();
        Future<ProviderContainer> admit({
          required _WireCompletionApi api,
          required String chatId,
          required OpenWebUiUserSettingsCache cache,
          bool online = true,
          User account = user,
          Map<String, dynamic>? storedParams,
        }) async {
          await _seedChat(db, chatId, storedParams: storedParams);
          final messages = <ChatMessage>[_user('u0', 'earlier')];
          final container = _container(
            db: db,
            active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
            messages: messages,
            api: api,
            syncEngine: _NoDrainSyncEngine(db, api),
            extraOverrides: [
              isOnlineProvider.overrideWithValue(online),
              currentUserProvider2.overrideWithValue(account),
              openWebUiAuthSessionEpochProvider.overrideWithValue(signIn),
              openWebUiUserSettingsCacheProvider.overrideWithValue(cache),
            ],
          );
          addTearDown(container.dispose);
          await durableSend(container, 'queued turn', null);
          return container;
        }

        Future<void> replayQueued(ProviderContainer c, String chatId) async {
          final op = (await pendingOps(chatId))
              .singleWhere((op) => op.kind == 'requestCompletion');
          await c
              .read(
                Provider<RequestCompletionRunner>(
                  (ref) => ChatRequestCompletionRunner(ref),
                ),
              )
              .run(
                chatId: chatId,
                payload: jsonDecode(op.payload) as Map<String, dynamic>,
              );
        }

        test(
          'changed globals and prompts never reach the replayed request',
          () async {
            final api = _WireCompletionApi(
              settings: settingsDoc(
                temperature: 0.1,
                system: 'Prompt at send',
                stop: 'x, y',
              ),
            );
            final container = await admit(
              api: api,
              chatId: chatId,
              cache: OpenWebUiUserSettingsCache(),
              storedParams: {'seed': 5},
            );

            final admitted = completionOf(await pendingOps(chatId));
            // Stored as the server had it (ui.params, not the older root
            // params), with `stop` not yet normalized: that happens once, when
            // the request is composed.
            check(admitted.chatSettings!.baseline!.globalParams)
                .deepEquals({'temperature': 0.1, 'stop': 'x, y'});
            check(admitted.chatSettings!.baseline!.systemMessage)
                .equals('Prompt at send');

            // Before replay the user changes every global default and prompt,
            // here and on the server, and the chat's legacy prompt too.
            api.settings = settingsDoc(
              temperature: 0.9,
              system: 'Prompt changed later',
              stop: 'z',
            );
            container
                .read(activeConversationProvider.notifier)
                .set(
                  container
                      .read(activeConversationProvider)!
                      .copyWith(systemPrompt: 'Legacy prompt changed later'),
                );
            await replayQueued(container, chatId);

            check(api.completionBodies).length.equals(1);
            check(api.sentParams).deepEquals({
              'temperature': 0.1,
              'stop': ['x', 'y'],
              'seed': 5,
            });
            check(api.sentSystem).equals('Prompt at send');
          },
        );

        test('a chat prompt of its own is frozen the same way', () async {
          final api = _WireCompletionApi(
            settings: settingsDoc(temperature: 0.1, system: 'Global'),
          );
          final container = await admit(
            api: api,
            chatId: chatId,
            cache: OpenWebUiUserSettingsCache(),
            storedParams: {'system': ''},
          );

          api.settings = settingsDoc(temperature: 0.9, system: 'Other global');
          await replayQueued(container, chatId);

          // An explicit empty chat prompt replaced the global one at send time
          // and still does.
          check(api.sentSystem).equals('');
          check(api.sentParams).deepEquals({'temperature': 0.1, 'system': ''});
        });

        test(
          'offline, the account\'s last-seen defaults are admitted without a fetch',
          () async {
            final cache = OpenWebUiUserSettingsCache();
            // An earlier send, online, is where the app last saw the settings.
            await admit(
              api: _WireCompletionApi(
                settings: settingsDoc(temperature: 0.3, system: 'Last seen'),
              ),
              chatId: 'warm-chat',
              cache: cache,
            );

            final offlineApi = _WireCompletionApi(
              settings: settingsDoc(temperature: 0.9, system: 'Unreachable'),
            );
            final container = await admit(
              api: offlineApi,
              chatId: chatId,
              cache: cache,
              online: false,
            );

            check(offlineApi.settingsReads).equals(0);
            final baseline =
                completionOf(await pendingOps(chatId)).chatSettings!.baseline!;
            check(baseline.globalParams).deepEquals({'temperature': 0.3});
            check(baseline.systemMessage).equals('Last seen');

            // Connectivity returns and the server's settings differ by now.
            await replayQueued(container, chatId);
            check(offlineApi.sentParams).deepEquals({'temperature': 0.3});
            check(offlineApi.sentSystem).equals('Last seen');
          },
        );

        test(
          'offline with nothing seen for the account, they are read as the '
          'turn goes out',
          () async {
            final cache = OpenWebUiUserSettingsCache();
            await admit(
              api: _WireCompletionApi(
                settings: settingsDoc(temperature: 0.3, system: 'Account one'),
              ),
              chatId: 'warm-chat',
              cache: cache,
            );

            // Another account on the same server: it never reads the first's.
            const other = User(
              id: 'u2',
              username: 'u2',
              email: 'u2@example.test',
              role: 'user',
            );
            final api = _WireCompletionApi(
              settings: settingsDoc(temperature: 0.9, system: 'Account two'),
            );
            final container = await admit(
              api: api,
              chatId: chatId,
              cache: cache,
              online: false,
              account: other,
              storedParams: {'seed': 2},
            );

            // Stored as every released app reads "not known": by leaving it out.
            final stored = completionOf(await pendingOps(chatId)).chatSettings!;
            check(stored.toJson().keys).not((it) => it.contains('baseline'));
            check(stored.baseline).isNull();

            await replayQueued(container, chatId);
            check(api.sentParams).deepEquals({'temperature': 0.9, 'seed': 2});
            check(api.sentSystem).equals('Account two');
          },
        );

        test(
          'online, a server that does not answer falls back to the last-seen '
          'defaults',
          () async {
            final cache = OpenWebUiUserSettingsCache();
            await admit(
              api: _WireCompletionApi(
                settings: settingsDoc(temperature: 0.3, system: 'Last seen'),
              ),
              chatId: 'warm-chat',
              cache: cache,
            );

            final api = _WireCompletionApi();
            api.dio.httpClientAdapter = _FailingSettingsAdapter(
              api.dio.httpClientAdapter,
            );
            await admit(api: api, chatId: chatId, cache: cache);

            final baseline =
                completionOf(await pendingOps(chatId)).chatSettings!.baseline!;
            check(baseline.globalParams).deepEquals({'temperature': 0.3});
            check(baseline.systemMessage).equals('Last seen');
          },
        );

        test(
          'an account switch while the send prepares its files cannot recall '
          'the next account\'s cached defaults',
          () async {
            await _seedChat(db, chatId);
            final api = _WireCompletionApi();
            final cache = OpenWebUiUserSettingsCache();
            final messages = <ChatMessage>[_user('u0', 'earlier')];
            final container = _container(
              db: db,
              active: _conversation(
                chatId,
                messages,
                ChatStorageKind.openWebUi,
              ),
              messages: messages,
              api: api,
              syncEngine: _NoDrainSyncEngine(db, api),
              extraOverrides: [
                isOnlineProvider.overrideWithValue(false),
                currentUserProvider2.overrideWith(
                  (ref) => ref.watch(_switchableAccountProvider),
                ),
                openWebUiAuthSessionEpochProvider.overrideWith(
                  (ref) => ref.watch(_signInEpochProvider),
                ),
                openWebUiUserSettingsCacheProvider.overrideWithValue(cache),
              ],
            );
            addTearDown(container.dispose);

            cache.remember(openWebUiSettingsOwnerKey(container, api)!, {
              'ui': {
                'params': {'temperature': 0.2},
                'system': 'A private prompt',
              },
            });

            // A sends. durableSend runs up to its first await (the empty
            // attachment preparation) before control returns here; B signs in
            // on the same server, API and database at exactly that point.
            final send = durableSend(container, 'started by A', null);
            container.read(_switchableAccountProvider.notifier).switchToB();
            container.read(_signInEpochProvider.notifier).rotate();
            await send;

            // The turn is still A's: admitted in A's chat with A's defaults,
            // never relabelled with B's private ones.
            final baseline = completionOf(await pendingOps(chatId))
                .chatSettings!
                .baseline!;
            check(baseline.globalParams).deepEquals({'temperature': 0.2});
            check(baseline.systemMessage).equals('A private prompt');

            // And what finally goes out on replay is that same frozen A turn.
            await replayQueued(container, chatId);
            check(api.completionBodies).length.equals(1);
            check(api.sentParams).deepEquals({'temperature': 0.2});
            check(api.sentSystem).equals('A private prompt');
          },
        );
      });

      test(
        'a new chat admitted by the next account does not inherit the '
        'previous account\'s draft',
        () async {
          final api = _GatedCompletionApi(Completer<void>()..complete());
          final container = _container(
            db: db,
            active: null,
            messages: const [],
            api: api,
            syncEngine: _NoDrainSyncEngine(db, api),
            extraOverrides: [
              openWebUiAuthSessionEpochProvider.overrideWith(
                (ref) => ref.watch(_signInEpochProvider),
              ),
            ],
          );
          addTearDown(container.dispose);
          container
              .read(pendingOpenWebUiChatSettingsProvider.notifier)
              .replace({'system': 'Account A prompt', 'temperature': 0.2});

          // Account B signs in on the same server: same API, same database.
          container.read(_signInEpochProvider.notifier).rotate();
          await durableSend(container, 'first turn from B', null);

          final created = container.read(activeConversationProvider)!;
          check(created.chatParams).isEmpty();
          check(await db.chatsDao.getChatParams(created.id))
              .isNotNull()
              .isEmpty();
          final ops = await pendingOps(created.id);
          check(completionOf(ops).chatSettings!.params).isEmpty();
          check(completionOf(ops).chatSettings!.baseline).isNull();
        },
      );

      test(
        'a new chat starts with the draft settings in its first stored blob',
        () async {
          final api = _GatedCompletionApi(Completer<void>()..complete());
          final container = _container(
            db: db,
            active: null,
            messages: const [],
            api: api,
            syncEngine: _NoDrainSyncEngine(db, api),
          );
          addTearDown(container.dispose);
          container.read(pendingOpenWebUiChatSettingsProvider.notifier).replace(
            {'system': 'Draft prompt', 'stop': 'a,b'},
          );

          await durableSend(container, 'first turn', null);

          final created = container.read(activeConversationProvider)!;
          check(created.id).startsWith('local:');
          check(created.chatParams)
              .deepEquals({'system': 'Draft prompt', 'stop': 'a,b'});
          check(await db.chatsDao.getChatParams(created.id))
              .isNotNull()
              .deepEquals({'system': 'Draft prompt', 'stop': 'a,b'});
          final ops = await pendingOps(created.id);
          check(ops.map((op) => op.kind).toList())
              .deepEquals(['createChat', 'requestCompletion']);
          check(completionOf(ops).chatSettings!.params)
              .deepEquals({'system': 'Draft prompt', 'stop': 'a,b'});
          check(container.read(pendingOpenWebUiChatSettingsProvider)).isEmpty();
        },
      );

      group('a folder project\'s context stays the server\'s to apply', () {
        const folderPrompt = 'Answer as the project librarian';
        const projectFile = {
          'type': 'collection',
          'id': 'kb-project',
          'name': 'Project docs',
        };

        setUp(() async {
          await db.foldersDao.replaceServerFolders([
            {
              'id': 'f-1',
              'name': 'Project',
              'created_at': 1,
              'updated_at': 2,
              'data': {
                'system_prompt': folderPrompt,
                'files': [projectFile],
                'model_ids': ['model-1'],
              },
            },
          ]);
        });

        test('a new chat started in the folder is stored in it', () async {
          final api = _WireCompletionApi();
          final container = _container(
            db: db,
            active: null,
            messages: const [],
            api: api,
            syncEngine: _NoDrainSyncEngine(db, api),
          );
          addTearDown(container.dispose);
          container.read(pendingFolderIdProvider.notifier).set('f-1');

          await durableSend(
            container,
            'first turn',
            null,
            pendingFolderIdOverride: 'f-1',
          );

          final created = container.read(activeConversationProvider)!;
          check(created.folderId).equals('f-1');
          check((await db.chatsDao.getChat(created.id))!.folderId)
              .equals('f-1');
          final ops = await pendingOps(created.id);
          check(ops.map((op) => op.kind).toList())
              .deepEquals(['createChat', 'updateChat', 'requestCompletion']);
          check(jsonDecode(ops[1].payload) as Map)
              .deepEquals({'v': 2, 'folderEdit': true});
          // The folder id is what the server resolves the project from; the
          // queued turn does not carry the project's own content.
          final queued = ops.map((op) => op.payload).join();
          check(queued).not((it) => it.contains(folderPrompt));
          check(queued).not((it) => it.contains('kb-project'));
          check(container.read(pendingFolderIdProvider)).isNull();
        });

        test(
          'the completion for a chat in it repeats none of the project',
          () async {
            await _seedChat(db, chatId);
            await (db.update(db.chats)..where((t) => t.id.equals(chatId)))
                .write(const ChatsCompanion(folderId: Value('f-1')));
            final api = _WireCompletionApi();
            final messages = <ChatMessage>[_user('u0', 'earlier')];
            final container = _container(
              db: db,
              active: _conversation(
                chatId,
                messages,
                ChatStorageKind.openWebUi,
              ).copyWith(folderId: 'f-1'),
              messages: messages,
              api: api,
              syncEngine: _NoDrainSyncEngine(db, api),
            );
            addTearDown(container.dispose);

            await durableSend(container, 'queued turn', null);
            final op = (await pendingOps(chatId))
                .singleWhere((op) => op.kind == 'requestCompletion');
            await container
                .read(
                  Provider<RequestCompletionRunner>(
                    (ref) => ChatRequestCompletionRunner(ref),
                  ),
                )
                .run(
                  chatId: chatId,
                  payload: jsonDecode(op.payload) as Map<String, dynamic>,
                );

            check(api.completionBodies).length.equals(1);
            final wire = jsonEncode(api.sentBody);
            check(wire).not((it) => it.contains(folderPrompt));
            check(wire).not((it) => it.contains('kb-project'));
            check(api.sentBody.containsKey('files')).isFalse();
            check(api.sentSystem).isNull();
          },
        );
      });
    });
  });

  group('the code interpreter reaches every Open WebUI request path', () {
    const chatId = 'interpreter-chat';
    const assistantId = 'interpreter-assistant';

    /// A signed-in member of a server that runs the interpreter on Jupyter,
    /// with the interpreter chosen in the composer. [terminalId] and [model]
    /// are what the composer has selected when the turn is sent.
    Future<({_WireCompletionApi api, ProviderContainer container})> open({
      required List<ChatMessage> messages,
      String? chatIdOnScreen = chatId,
      Model model = const Model(id: 'model-1', name: 'Model 1'),
      String? terminalId,
      bool selected = true,
      bool switchableAccount = false,
      bool keepAuthInterceptor = false,
      void Function(_WireCompletionApi api)? serve,
    }) async {
      final api = _WireCompletionApi(keepAuthInterceptor: keepAuthInterceptor)
        ..modelsBody = <String, dynamic>{
          'data': <Map<String, dynamic>>[
            // No capability entry: capable, as Open WebUI treats it.
            <String, dynamic>{'id': 'model-1', 'name': 'Model 1'},
            <String, dynamic>{'id': 'other-model', 'name': 'Other model'},
          ],
        };
      serve?.call(api);
      final container = _container(
        db: db,
        active: chatIdOnScreen == null
            ? null
            : _conversation(
                chatIdOnScreen,
                messages,
                ChatStorageKind.openWebUi,
              ),
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db, api),
        model: model,
        terminalId: terminalId,
        extraOverrides: [
          isOnlineProvider.overrideWithValue(true),
          if (switchableAccount) ...[
            currentUserProvider2.overrideWith(
              (ref) => ref.watch(_switchableAccountProvider),
            ),
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_signInEpochProvider),
            ),
          ] else ...[
            currentUserProvider2.overrideWithValue(_accountA),
            openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          ],
          backendConfigProvider.overrideWith(() => _FetchedConfig(api)),
          openWebUiUserSettingsCacheProvider.overrideWithValue(
            OpenWebUiUserSettingsCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(backendConfigProvider.future);
      await container.read(userPermissionsProvider.future);
      if (selected) {
        container.read(codeInterpreterEnabledProvider.notifier).set(true);
      }
      return (api: api, container: container);
    }

    Map<String, dynamic> featuresOf(_WireCompletionApi api) =>
        api.sentBody['features'] as Map<String, dynamic>;

    Future<void> replay(
      ProviderContainer container,
      RequestCompletionPayload payload,
    ) => container
        .read(
          Provider<RequestCompletionRunner>(
            (ref) => ChatRequestCompletionRunner(ref),
          ),
        )
        .run(chatId: chatId, payload: payload.toJson());

    Future<OutboxOp> queuedOp(String id) async =>
        (await db.outboxDao.pendingForChat(id))
            .singleWhere((op) => op.kind == 'requestCompletion');

    test('a normal send carries it', () async {
      await _seedChat(db, chatId);
      final messages = <ChatMessage>[_user('u0', 'earlier')];
      final session = await open(messages: messages);

      await sendMessageWithContainer(session.container, 'plot this', null);

      check(featuresOf(session.api)['code_interpreter']).equals(true);
    });

    test('a send without the choice says it is off', () async {
      await _seedChat(db, chatId);
      final messages = <ChatMessage>[_user('u0', 'earlier')];
      final session = await open(messages: messages, selected: false);

      await sendMessageWithContainer(session.container, 'plot this', null);

      check(featuresOf(session.api)['code_interpreter']).equals(false);
    });

    test('a regeneration carries it', () async {
      await _seedChat(db, chatId);
      final messages = <ChatMessage>[
        _user('u1', 'question'),
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'first answer',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
        ),
      ];
      final session = await open(messages: messages);

      await regenerateMessage(session.container, 'question', null);

      check(session.api.completionBodies).length.equals(1);
      check(featuresOf(session.api)['code_interpreter']).equals(true);
    });

    test(
      'a durable send admits it, and the replay sends what was admitted',
      () async {
        await _seedChat(db, chatId);
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final session = await open(messages: messages);
        // Hold the drain so the admission can be read as written.
        final held = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: session.api,
          syncEngine: _NoDrainSyncEngine(db, session.api),
          extraOverrides: [
            isOnlineProvider.overrideWithValue(true),
            currentUserProvider2.overrideWithValue(_accountA),
            openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
            backendConfigProvider.overrideWith(
              () => _FetchedConfig(session.api),
            ),
            openWebUiUserSettingsCacheProvider.overrideWithValue(
              OpenWebUiUserSettingsCache(),
            ),
          ],
        );
        addTearDown(held.dispose);
        await held.read(backendConfigProvider.future);
        await held.read(userPermissionsProvider.future);
        held.read(codeInterpreterEnabledProvider.notifier).set(true);

        await durableSend(held, 'queued turn', null);

        final op = await queuedOp(chatId);
        check(
          RequestCompletionPayload.fromJson(
            jsonDecode(op.payload) as Map<String, dynamic>,
          ).enableCodeInterpreter,
        ).isTrue();

        // The composer changes after the turn was admitted: it is off, and the
        // model on screen is another one.
        held.read(codeInterpreterEnabledProvider.notifier).set(false);
        await replay(
          held,
          RequestCompletionPayload.fromJson(
            jsonDecode(op.payload) as Map<String, dynamic>,
          ),
        );

        check(featuresOf(session.api)['code_interpreter']).equals(true);
      },
    );

    test(
      'a durable send admits none for a turn that did not choose it',
      () async {
        await _seedChat(db, chatId);
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final session = await open(messages: messages, selected: false);

        await durableSend(session.container, 'queued turn', null);
        await pumpEventQueue();

        final payload = jsonDecode(
          (await db.outboxDao.pendingForChat(chatId))
              .singleWhere((op) => op.kind == 'requestCompletion')
              .payload,
        ) as Map<String, dynamic>;
        check(payload.containsKey('enableCodeInterpreter')).isFalse();
      },
    );

    for (final foreground in [true, false]) {
      final path = foreground ? 'live' : 'headless';

      test('a $path replay of an admitted turn carries it', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
          selected: false,
        );

        await replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        );

        check(session.api.completionBodies).length.equals(1);
        check(featuresOf(session.api)['code_interpreter']).equals(true);
      });

      test('a $path replay of an older op never gains it', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        // The composer has it on now; the op was queued before it existed.
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
        );
        final askedBeforeReplay = session.api.paths.length;

        await replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
          ),
        );

        check(featuresOf(session.api)['code_interpreter']).equals(false);
        check(
          session.api.paths.skip(askedBeforeReplay),
        ).not((paths) => paths.contains('/api/config'));
      });

      test('a $path replay is not sent, and says why, when the server moved to '
          'its browser engine', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
        );
        session.api.configBody = _interpreterConfig(engine: 'pyodide');

        await expectLater(
          replay(
            session.container,
            const RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
              enableCodeInterpreter: true,
            ),
          ),
          throwsA(isA<SyncTerminalException>()),
        );

        check(session.api.completionBodies).isEmpty();
        final row = (await db.messagesDao.getMessage(chatId, assistantId))!;
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        check(payload['isStreaming']).equals(false);
        check((payload['error'] as Map)['content'] as String)
            .contains('runs code in the web browser');
        if (foreground) {
          final shown = session.container
              .read(chatMessagesProvider)
              .singleWhere((message) => message.id == assistantId);
          check(shown.isStreaming).isFalse();
          check(shown.error?.content)
              .isNotNull()
              .contains('runs code in the web browser');
        }
      });
    }

    for (final foreground in [true, false]) {
      final path = foreground ? 'live' : 'headless';

      test('a $path turn refused for the interpreter is sent, once, when the '
          'server supports it again', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
        );
        const payload = RequestCompletionPayload(
          assistantMessageId: assistantId,
          model: 'model-1',
          enableCodeInterpreter: true,
        );
        session.api.configBody = _interpreterConfig(engine: 'pyodide');

        // Retrying while the server still cannot run it refuses again.
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
            replay(session.container, payload),
            throwsA(isA<SyncTerminalException>()),
          );
        }
        check(session.api.completionBodies).isEmpty();
        final refused = (await db.messagesDao.getMessage(
          chatId,
          assistantId,
        ))!;
        check((jsonDecode(refused.payload) as Map<String, dynamic>)['error'])
            .isNotNull();

        // The turn was never sent, so the retry sends it as it was admitted:
        // with the interpreter, not without.
        session.api.configBody = _interpreterConfig(engine: 'jupyter');
        await replay(session.container, payload);
        check(session.api.completionBodies).length.equals(1);
        check(featuresOf(session.api)['code_interpreter']).equals(true);

        // Once sent, the turn is fenced against a second submission.
        await replay(session.container, payload);
        check(session.api.completionBodies).length.equals(1);
      });
    }

    // The refusal marker can stay on the row after the retry; it must never
    // reopen a turn that was sent afterwards.
    final sentAfterRefusal = <String, Future<void> Function()>{
      'was sent and completed': () => db.messagesDao.markAssistantResponseDone(
        chatId: chatId,
        messageId: assistantId,
      ),
      'was sent and could not be recovered': () =>
          db.messagesDao.markAssistantCompletionRecoveryFailed(
            chatId: chatId,
            messageId: assistantId,
            error: 'recovery failed',
          ),
    };

    for (final MapEntry(:key, :value) in sentAfterRefusal.entries) {
      test('a turn that was refused, then $key, is not sent again', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        await db.messagesDao.markAssistantCompletionRefused(
          chatId: chatId,
          messageId: assistantId,
          error: const ChatMessageError(content: 'refused'),
        );
        await value();
        final session = await open(
          messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
          chatIdOnScreen: 'foreground-chat',
        );

        await replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        );

        check(session.api.completionBodies).isEmpty();
      });
    }

    test('a refused turn that is retried under another account is not sent '
        'and is not lost', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final session = await open(
        messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
        chatIdOnScreen: 'foreground-chat',
        switchableAccount: true,
      );
      const payload = RequestCompletionPayload(
        assistantMessageId: assistantId,
        model: 'model-1',
        enableCodeInterpreter: true,
      );
      session.api.configBody = _interpreterConfig(engine: 'pyodide');
      await expectLater(
        replay(session.container, payload),
        throwsA(isA<SyncTerminalException>()),
      );

      // Support returns, but account B signs in while the retry is reading it.
      session.api.configBody = _interpreterConfig(engine: 'jupyter');
      session.api.duringConfig = () {
        session.container.read(_switchableAccountProvider.notifier).switchToB();
        session.container.read(_signInEpochProvider.notifier).rotate();
      };
      final askedBeforeRetry = session.api.paths.length;
      await expectLater(
        replay(session.container, payload),
        throwsA(isA<OutboxDeferralException>()),
      );
      check(session.api.paths.skip(askedBeforeRetry))
        ..not((paths) => paths.contains('/api/v1/users/permissions'))
        ..not((paths) => paths.contains('/api/models'));
      check(session.api.completionBodies).isEmpty();
    });

    for (final foreground in [true, false]) {
      final path = foreground ? 'live' : 'headless';

      test('a $path replay is judged on the turn\'s own model, never the one '
          'on screen', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        // The composer has moved on to a model that allows the interpreter;
        // the server turns it off for the model the turn was queued with.
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
          selected: false,
          model: const Model(id: 'other-model', name: 'Other model'),
          serve: (api) => api.modelsBody = <String, dynamic>{
            'data': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'model-1',
                'name': 'Model 1',
                'info': <String, dynamic>{
                  'meta': <String, dynamic>{
                    'capabilities': <String, dynamic>{
                      'code_interpreter': false,
                    },
                  },
                },
              },
              <String, dynamic>{
                'id': 'other-model',
                'name': 'Other model',
                'info': <String, dynamic>{
                  'meta': <String, dynamic>{
                    'capabilities': <String, dynamic>{
                      'code_interpreter': true,
                    },
                  },
                },
              },
            ],
          },
        );

        await expectLater(
          replay(
            session.container,
            const RequestCompletionPayload(
              assistantMessageId: assistantId,
              model: 'model-1',
              enableCodeInterpreter: true,
            ),
          ),
          throwsA(isA<SyncTerminalException>()),
        );

        check(session.api.completionBodies).isEmpty();
      });

      test('a $path replay is sent when its own model allows it, whatever the '
          'model on screen does', () async {
        await _seedChat(db, chatId, assistantId: assistantId);
        final messages = foreground
            ? <ChatMessage>[
                _user('u0', 'hello'),
                _streamingAssistant(assistantId, ''),
              ]
            : <ChatMessage>[_user('elsewhere', 'a different chat')];
        const withoutInterpreter = <String, dynamic>{
          'info': <String, dynamic>{
            'meta': <String, dynamic>{
              'capabilities': <String, dynamic>{'code_interpreter': false},
            },
          },
        };
        final session = await open(
          messages: messages,
          chatIdOnScreen: foreground ? chatId : 'foreground-chat',
          selected: false,
          model: const Model(
            id: 'other-model',
            name: 'Other model',
            metadata: withoutInterpreter,
          ),
          serve: (api) => api.modelsBody = <String, dynamic>{
            'data': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'model-1', 'name': 'Model 1'},
              <String, dynamic>{
                'id': 'other-model',
                'name': 'Other model',
                ...withoutInterpreter,
              },
            ],
          },
        );

        await replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        );

        check(featuresOf(session.api)['code_interpreter']).equals(true);
      });
    }

    test('a replay is not sent when the server does not list its model', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final session = await open(
        messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
        chatIdOnScreen: 'foreground-chat',
        // The model on screen is listed and capable; the queued one is not
        // listed, so nothing says whether it can run the interpreter.
        model: const Model(id: 'other-model', name: 'Other model'),
        serve: (api) => api.modelsBody = <String, dynamic>{
          'data': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'other-model', 'name': 'Other model'},
          ],
        },
      );

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<SyncTerminalException>()),
      );

      check(session.api.completionBodies).isEmpty();
    });

    test('a replay whose model list cannot be read retries', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final session = await open(
        messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
        chatIdOnScreen: 'foreground-chat',
        serve: (api) => api.modelsBody = null,
      );

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<CodeInterpreterRecheckFailed>()),
      );

      check(session.api.completionBodies).isEmpty();
    });

    test('a replay reads nothing more once another account has signed in', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final session = await open(
        messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
        chatIdOnScreen: 'foreground-chat',
        switchableAccount: true,
      );
      // Account B signs in on the same server, API and database while the
      // config is being read. The token is unchanged here, so only the
      // ownership check can stop the next read.
      session.api.duringConfig = () {
        session.container.read(_switchableAccountProvider.notifier).switchToB();
        session.container.read(_signInEpochProvider.notifier).rotate();
      };
      final askedBeforeReplay = session.api.paths.length;

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<OutboxDeferralException>()),
      );

      check(session.api.paths.skip(askedBeforeReplay))
        ..not((paths) => paths.contains('/api/v1/users/permissions'))
        ..not((paths) => paths.contains('/api/models'));
      check(session.api.completionBodies).isEmpty();
    });

    test('a replay never reads under the token of an account that replaced '
        'its own', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final session = await open(
        messages: <ChatMessage>[_user('elsewhere', 'a different chat')],
        chatIdOnScreen: 'foreground-chat',
        keepAuthInterceptor: true,
        serve: (api) => api.updateAuthToken('account-a-token'),
      );
      // The session's token changes while the config is being read, before
      // anything else could notice, so only the request itself can refuse.
      session.api.duringConfig = () =>
          session.api.updateAuthToken('account-b-token');
      session.api.credentials.clear();

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<CodeInterpreterRecheckFailed>()),
      );

      check(
        session.api.credentials.where(
          (request) => request.authorization == 'Bearer account-b-token',
        ),
      ).isEmpty();
      check(session.api.completionBodies).isEmpty();
    });

    test('a replay stops, rather than runs without it, once the account may not use it', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final messages = <ChatMessage>[_user('elsewhere', 'a different chat')];
      final session = await open(
        messages: messages,
        chatIdOnScreen: 'foreground-chat',
      );
      session.api.permissionsBody = _interpreterPermissions(allowed: false);

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<SyncTerminalException>()),
      );

      check(session.api.completionBodies).isEmpty();
    });

    test('a replay that cannot reach the server retries instead of dropping the turn', () async {
      await _seedChat(db, chatId, assistantId: assistantId);
      final messages = <ChatMessage>[_user('elsewhere', 'a different chat')];
      final session = await open(
        messages: messages,
        chatIdOnScreen: 'foreground-chat',
      );
      session.api.configFails = true;

      await expectLater(
        replay(
          session.container,
          const RequestCompletionPayload(
            assistantMessageId: assistantId,
            model: 'model-1',
            enableCodeInterpreter: true,
          ),
        ),
        throwsA(isA<CodeInterpreterRecheckFailed>()),
      );

      check(session.api.completionBodies).isEmpty();
      final row = (await db.messagesDao.getMessage(chatId, assistantId))!;
      check((jsonDecode(row.payload) as Map<String, dynamic>)['isStreaming'])
          .equals(true);
    });

    // The choice was made while the server allowed it. Each case is a change
    // on the server before the next send.
    final changedAfterChoice = <String, void Function(_WireCompletionApi api)>{
      'the server moves to its browser engine': (api) =>
          api.configBody = _interpreterConfig(engine: 'pyodide'),
      'the administrator switches the interpreter off': (api) =>
          api.configBody = _interpreterConfig(enabled: false),
      'the account loses the permission': (api) =>
          api.permissionsBody = _interpreterPermissions(allowed: false),
    };

    for (final MapEntry(:key, :value) in changedAfterChoice.entries) {
      test('a send is not made with it once $key', () async {
        await _seedChat(db, chatId);
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        final session = await open(messages: messages);
        check(session.container.read(codeInterpreterEnabledProvider)).isTrue();

        value(session.api);
        session.container
          ..invalidate(backendConfigProvider)
          ..invalidate(userPermissionsProvider);
        await session.container.read(backendConfigProvider.future);
        await session.container.read(userPermissionsProvider.future);
        await sendMessageWithContainer(session.container, 'plot this', null);

        check(featuresOf(session.api)['code_interpreter']).equals(false);
      });
    }

    test(
      'a terminal selected for the turn leaves the interpreter out',
      () async {
        await _seedChat(db, chatId);
        final messages = <ChatMessage>[_user('u0', 'earlier')];
        // The choice was made before the terminal was selected, which the real
        // selection would have ended; the request must not depend on that.
        final session = await open(messages: messages);
        final withTerminal = _container(
          db: db,
          active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
          messages: messages,
          api: session.api,
          syncEngine: _PersistingSyncEngine(db, session.api),
          terminalId: 'terminal-1',
          extraOverrides: [
            currentUserProvider2.overrideWithValue(_accountA),
            openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
            backendConfigProvider.overrideWith(
              () => _FetchedConfig(session.api),
            ),
            codeInterpreterEnabledProvider.overrideWith(_AlwaysSelected.new),
          ],
        );
        addTearDown(withTerminal.dispose);
        await withTerminal.read(backendConfigProvider.future);
        await withTerminal.read(userPermissionsProvider.future);

        await sendMessageWithContainer(withTerminal, 'run it', null);

        check(featuresOf(session.api)['code_interpreter']).equals(false);
        check(session.api.sentBody['terminal_id']).equals('terminal-1');
      },
    );

    test('a model that turns it off is sent without it', () async {
      await _seedChat(db, chatId);
      final messages = <ChatMessage>[_user('u0', 'earlier')];
      final session = await open(
        messages: messages,
        model: const Model(id: 'model-1', name: 'Model 1'),
      );
      final capable = session.container;
      check(capable.read(codeInterpreterBlockProvider)).isNull();

      final off = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: session.api,
        syncEngine: _PersistingSyncEngine(db, session.api),
        model: const Model(
          id: 'model-1',
          name: 'Model 1',
          metadata: {
            'info': {
              'meta': {
                'capabilities': {'code_interpreter': false},
              },
            },
          },
        ),
        extraOverrides: [
          currentUserProvider2.overrideWithValue(_accountA),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          backendConfigProvider.overrideWith(() => _FetchedConfig(session.api)),
          codeInterpreterEnabledProvider.overrideWith(_AlwaysSelected.new),
        ],
      );
      addTearDown(off.dispose);
      await off.read(backendConfigProvider.future);
      await off.read(userPermissionsProvider.future);

      await sendMessageWithContainer(off, 'run it', null);

      check(featuresOf(session.api)['code_interpreter']).equals(false);
    });
  });

  group('merging the answers of a comparison', () {
    const chatId = 'merge-chat';
    const userId = 'merge-user';
    const firstId = 'merge-answer-0';
    const secondId = 'merge-answer-1';

    Map<String, dynamic> answerPayload(
      String id,
      int slot,
      String content, {
      Map<String, dynamic> extra = const {},
    }) => <String, dynamic>{
      'id': id,
      'parentId': userId,
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': content,
      'model': 'model-1',
      'modelName': 'Model 1',
      'modelIdx': slot,
      'timestamp': 2,
      'done': true,
      ...extra,
    };

    Future<void> seedTurn({
      Map<String, dynamic>? firstMerged,
      Map<String, dynamic>? shownMerged,
      String? storedOwner,
    }) async {
      await _seedChat(db, chatId);
      if (storedOwner != null) {
        await (db.update(db.chats)..where((chat) => chat.id.equals(chatId)))
            .write(ChatsCompanion(userId: Value(storedOwner)));
      }
      Future<void> insert(
        String id,
        String role,
        String content,
        Map<String, dynamic> payload, {
        String? parent,
      }) => db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: chatId,
              role: role,
              parentId: Value(parent),
              content: content,
              model: role == 'assistant' ? const Value('model-1') : const Value.absent(),
              createdAt: 1,
              orderIndex: id == userId ? 0 : (id == firstId ? 1 : 2),
              payload: jsonEncode(payload),
            ),
          );
      await insert(userId, 'user', 'Name a prime number.', <String, dynamic>{
        'id': userId,
        'parentId': null,
        'childrenIds': [firstId, secondId],
        'role': 'user',
        'content': 'Name a prime number.',
        'models': ['model-1', 'model-1'],
        'timestamp': 1,
      });
      await insert(
        firstId,
        'assistant',
        '13 is prime.',
        answerPayload(
          firstId,
          0,
          '13 is prime.',
          extra: {
            'x_future_key': {'keep': true},
            'merged': ?firstMerged,
          },
        ),
        parent: userId,
      );
      await insert(
        secondId,
        'assistant',
        '17 is prime.',
        answerPayload(
          secondId,
          1,
          '17 is prime.',
          extra: {'merged': ?shownMerged},
        ),
        parent: userId,
      );
    }

    /// The transcript as a saved comparison opens: the second answer shown,
    /// the first held beside it as a stored alternative.
    Future<({_FanOutApi api, ProviderContainer container})> open({
      Map<String, dynamic>? firstMerged,
      Map<String, dynamic>? shownMerged,
      User? signedInAs,
      String? cachedOwner,
      String? storedOwner,
    }) async {
      await seedTurn(
        firstMerged: firstMerged,
        shownMerged: shownMerged,
        storedOwner: storedOwner,
      );
      final api = _FanOutApi();
      final shown = ChatMessage(
        id: secondId,
        role: 'assistant',
        content: '17 is prime.',
        timestamp: DateTime.utc(2026, 7, 13),
        model: 'model-1',
        metadata: {
          'parentId': userId,
          'modelIdx': 1,
          'merged': ?shownMerged,
        },
        versions: [
          ChatMessageVersion(
            id: firstId,
            content: '13 is prime.',
            timestamp: DateTime.utc(2026, 7, 13),
            model: 'model-1',
            modelIdx: 0,
            merged: firstMerged,
          ),
        ],
      );
      final messages = <ChatMessage>[
        ChatMessage(
          id: userId,
          role: 'user',
          content: 'Name a prime number.',
          timestamp: DateTime.utc(2026, 7, 13),
        ),
        shown,
      ];
      final container = _container(
        db: db,
        active: _conversation(
          chatId,
          messages,
          ChatStorageKind.openWebUi,
        ).copyWith(userId: cachedOwner),
        messages: messages,
        api: api,
        syncEngine: _QuietSyncEngine(db, api),
        extraOverrides: [
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_signInEpochProvider),
          ),
          if (signedInAs != null) ..._signedInAs(signedInAs),
        ],
      );
      addTearDown(container.dispose);
      return (api: api, container: container);
    }

    Future<Map<String, dynamic>> storedPayload(String id) async =>
        jsonDecode((await db.messagesDao.getMessage(chatId, id))!.payload)
            as Map<String, dynamic>;

    Future<void> startMerge(
      ProviderContainer container, {
      required Completer<Object?> outcome,
      String target = secondId,
    }) {
      return container
          .read(comparisonMergeProvider.notifier)
          .merge(
            targetMessageId: target,
            displayedMessageId: secondId,
            parentMessageId: userId,
            model: 'model-1',
            responses: const ['13 is prime.', '17 is prime.'],
          )
          .then(
            (_) => outcome.complete(null),
            onError: (Object error) => outcome.complete(error),
          );
    }

    ChatMessage shownAnswer(ProviderContainer container) => container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.id == secondId);

    test('streams into the chosen answer, then saves it in Open WebUI\'s own '
        'field and leaves every original byte for byte', () async {
      final (:api, :container) = await open();
      final firstBefore = (await db.messagesDao.getMessage(chatId, firstId))!
          .payload;
      final secondBefore = await storedPayload(secondId);
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await Future<void>.delayed(Duration.zero);

      // Exactly the request Open WebUI's own client makes.
      check(api.merges).length.equals(1);
      check(api.merges.single.model).equals('model-1');
      check(api.merges.single.prompt).equals('Name a prime number.');
      check(api.merges.single.responses).deepEquals([
        '13 is prime.',
        '17 is prime.',
      ]);
      check(container.read(comparisonMergeProvider)).equals(secondId);

      final stream = api.mergeUpdates!;
      stream.add(const OpenWebUIContentDelta('\n'));
      stream.add(const OpenWebUIContentDelta('Both '));
      await Future<void>.delayed(Duration.zero);
      check(shownAnswer(container).mergedResponse?.content).equals('Both ');
      stream.add(const OpenWebUIContentDelta('agree.'));
      stream.add(const OpenWebUIStreamDone());
      await stream.close();
      check(await outcome.future).isNull();

      // The answer itself is still its own text; the merge sits beside it.
      check(shownAnswer(container).content).equals('17 is prime.');
      check(shownAnswer(container).mergedResponse?.content).equals(
        'Both agree.',
      );
      final saved = await storedPayload(secondId);
      check(saved['merged']).isA<Map<String, dynamic>>().deepEquals({
        'status': true,
        'content': 'Both agree.',
      });
      check(saved['content']).equals('17 is prime.');
      check(saved['modelIdx']).equals(1);
      check({...saved}..remove('merged')).deepEquals(secondBefore);
      check(
        (await db.messagesDao.getMessage(chatId, firstId))!.payload,
      ).equals(firstBefore);
      check(
        (await db.outboxDao.pendingForChat(chatId)).where(
          (op) => op.kind == 'updateChat',
        ),
      ).isNotEmpty();
      check(container.read(comparisonMergeProvider)).isNull();
    });

    test('stopping keeps the text that arrived and fails no source answer', () async {
      final (:api, :container) = await open();
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await Future<void>.delayed(Duration.zero);
      api.mergeUpdates!.add(const OpenWebUIContentDelta('Half a merge'));
      await Future<void>.delayed(Duration.zero);

      await container.read(comparisonMergeProvider.notifier).cancel();
      check(await outcome.future).isNull();

      check((await storedPayload(secondId))['merged']).isA<Map<String, dynamic>>()
          .deepEquals({'status': true, 'content': 'Half a merge'});
      for (final id in [firstId, secondId]) {
        final payload = await storedPayload(id);
        check(payload.containsKey('error')).isFalse();
        check(payload['done']).equals(true);
      }
      check(shownAnswer(container).error).isNull();
      check(shownAnswer(container).versions.single.error).isNull();
      check(container.read(comparisonMergeProvider)).isNull();
    });

    for (final headers in [false, true]) {
      test('a chat scope closed while the merge '
          '${headers ? 'waits for its answer' : 'streams'} stops it and '
          'writes nothing', () async {
        final (:api, :container) = await open();
        // A scope's own merge, the rest read from the root.
        final scope = ProviderContainer(
          parent: container,
          overrides: [
            comparisonMergeProvider.overrideWith(ComparisonMergeController.new),
          ],
        );
        final hold = headers ? Completer<void>() : null;
        api.holdMergeHeaders = hold;
        final outcome = Completer<Object?>();
        unawaited(startMerge(scope, outcome: outcome));
        await api.mergeEntered.future;
        if (!headers) {
          await api.mergeSubscribed.future;
          final shown = Completer<void>();
          final watch = container.listen(chatMessagesProvider, (_, _) {
            final merged = shownAnswer(container).metadata?['merged'];
            if (merged is Map &&
                merged['content'] == 'Half a merge' &&
                !shown.isCompleted) {
              shown.complete();
            }
          });
          addTearDown(watch.close);
          api.mergeUpdates!.add(const OpenWebUIContentDelta('Half a merge'));
          await shown.future;
        }

        scope.dispose();
        hold?.complete();

        check(await outcome.future).isA<ComparisonMergeException>().has(
          (e) => e.reason,
          'reason',
        ).equals(ComparisonMergeFailure.ownerChanged);
        check(api.mergeCancels).equals(1);
        check((await storedPayload(secondId)).containsKey('merged')).isFalse();
      });
    }

    test('a server without the endpoint is explained and never asked '
        'through a chat completion', () async {
      final (:api, :container) = await open();
      api.mergeEndpointMissing = true;
      final outcome = Completer<Object?>();
      await startMerge(container, outcome: outcome);

      final error = await outcome.future;
      check(error).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.unavailable);
      check(api.requests).isEmpty();
      check((await storedPayload(secondId)).containsKey('merged')).isFalse();
      check(shownAnswer(container).mergedResponse).isNull();
      check(container.read(comparisonMergeProvider)).isNull();
    });

    test('a sign-in change mid-merge writes nothing for the new account',
        () async {
      final (:api, :container) = await open();
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await Future<void>.delayed(Duration.zero);
      api.mergeUpdates!.add(const OpenWebUIContentDelta('Some text'));
      await Future<void>.delayed(Duration.zero);

      container.read(_signInEpochProvider.notifier).rotate();
      api.mergeUpdates!.add(const OpenWebUIContentDelta(' more'));
      await Future<void>.delayed(Duration.zero);

      check(await outcome.future).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.ownerChanged);
      check((await storedPayload(secondId)).containsKey('merged')).isFalse();
      check(
        (await db.outboxDao.pendingForChat(chatId)).where(
          (op) => op.kind == 'updateChat',
        ),
      ).isEmpty();
    });

    test('answers with no text yet cannot be merged', () async {
      final (:api, :container) = await open();
      await check(
        container
            .read(comparisonMergeProvider.notifier)
            .merge(
              targetMessageId: secondId,
              displayedMessageId: secondId,
              parentMessageId: userId,
              model: 'model-1',
              responses: const ['13 is prime.', '  '],
            ),
      ).throws<ComparisonMergeException>();
      check(api.merges).isEmpty();
    });

    test('a second merge started at once is refused as busy and makes no '
        'second request', () async {
      final (:api, :container) = await open();
      final first = Completer<Object?>();
      final second = Completer<Object?>();
      unawaited(startMerge(container, outcome: first));
      // Both calls begin before the owner has been read.
      unawaited(startMerge(container, outcome: second));
      await api.mergeEntered.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      check(api.merges).length.equals(1);
      check(await second.future).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.busy);
      check(container.read(comparisonMergeProvider)).equals(secondId);

      await container.read(comparisonMergeProvider.notifier).cancel();
      check(await first.future).isNull();
      check(container.read(comparisonMergeProvider)).isNull();
    });

    test('Stop pressed while the owner is still being read sends no request',
        () async {
      final (:api, :container) = await open(
        shownMerged: const {'status': true, 'content': 'Old merge of the shown'},
      );
      final before = await storedPayload(secondId);
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      // The merge has taken the answer but has not read its owner yet.
      check(container.read(comparisonMergeProvider)).equals(secondId);
      await container.read(comparisonMergeProvider.notifier).cancel();

      check(
        await outcome.future.timeout(
          const Duration(seconds: 1),
          onTimeout: () => 'the merge went on to wait for text',
        ),
      ).isNull();
      check(api.merges).isEmpty();
      check(shownAnswer(container).mergedResponse?.content)
          .equals('Old merge of the shown');
      check(await storedPayload(secondId)).deepEquals(before);
      check(container.read(comparisonMergeProvider)).isNull();
    });

    test('a merge refused for its owner leaves the answer free for an allowed '
        'caller', () async {
      final (:api, :container) = await open(
        signedInAs: _accountA,
        storedOwner: 'account-b',
      );
      final refused = Completer<Object?>();
      await startMerge(container, outcome: refused);
      check(await refused.future).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.notMergeable);
      check(container.read(comparisonMergeProvider)).isNull();

      // The chat is now the signed-in account's own.
      await (db.update(db.chats)..where((chat) => chat.id.equals(chatId)))
          .write(ChatsCompanion(userId: Value(_accountA.id)));
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;
      await Future<void>.delayed(Duration.zero);
      api.mergeUpdates!.add(const OpenWebUIContentDelta('Both agree.'));
      api.mergeUpdates!.add(const OpenWebUIStreamDone());
      await api.mergeUpdates!.close();

      check(await outcome.future).isNull();
      check(api.merges).length.equals(1);
      check((await storedPayload(secondId))['merged']).isA<Map<String, dynamic>>()
          .deepEquals({'status': true, 'content': 'Both agree.'});
    });

    test('a sign-in change while the owner is still being read sends no '
        'request and leaves the answer free', () async {
      final (:api, :container) = await open();
      final before = await storedPayload(secondId);
      final changed = Completer<Object?>();
      unawaited(startMerge(container, outcome: changed));
      container.read(_signInEpochProvider.notifier).rotate();

      check(await changed.future).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.ownerChanged);
      check(api.merges).isEmpty();
      check(await storedPayload(secondId)).deepEquals(before);
      check(container.read(comparisonMergeProvider)).isNull();

      // Under the new sign-in the same answer can be merged.
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;
      await Future<void>.delayed(Duration.zero);
      api.mergeUpdates!.add(const OpenWebUIContentDelta('Both agree.'));
      api.mergeUpdates!.add(const OpenWebUIStreamDone());
      await api.mergeUpdates!.close();

      check(await outcome.future).isNull();
      check(api.merges).length.equals(1);
    });

    const shownMerge ={'status': true, 'content': 'Old merge of the shown'};
    const firstMerge = {'status': true, 'content': 'Old merge of the first'};

    Future<Iterable<OutboxOp>> queuedUpdates() async => (await db.outboxDao
            .pendingForChat(chatId))
        .where((op) => op.kind == 'updateChat');

    test('stopping while the server is still answering stops that response '
        'unread and keeps what the answer showed before', () async {
      final (:api, :container) = await open(shownMerged: shownMerge);
      final before = await storedPayload(secondId);
      api.holdMergeHeaders = Completer<void>();
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;

      await container.read(comparisonMergeProvider.notifier).cancel();
      api.holdMergeHeaders!.complete();
      await Future<void>.delayed(Duration.zero);

      // The response that arrived after Stop is stopped without being read.
      check(api.mergeCancels).equals(1);
      check(await outcome.future).isNull();
      check(shownAnswer(container).mergedResponse?.content)
          .equals('Old merge of the shown');
      check(await storedPayload(secondId)).deepEquals(before);
      check(await queuedUpdates()).isEmpty();
      check(container.read(comparisonMergeProvider)).isNull();
    });

    test('a sign-in change while the server is still answering stops that '
        'response unread', () async {
      final (:api, :container) = await open();
      final before = await storedPayload(secondId);
      api.holdMergeHeaders = Completer<void>();
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;

      container.read(_signInEpochProvider.notifier).rotate();
      api.holdMergeHeaders!.complete();
      await Future<void>.delayed(Duration.zero);

      check(api.mergeCancels).equals(1);
      check(await outcome.future).isA<ComparisonMergeException>().has(
        (e) => e.reason,
        'reason',
      ).equals(ComparisonMergeFailure.ownerChanged);
      check(await storedPayload(secondId)).deepEquals(before);
      check(await queuedUpdates()).isEmpty();
    });

    for (final (name, target) in [
      ('the answer being shown', secondId),
      ('a stored alternative of it', firstId),
    ]) {
      test('a replacement that fails before any text leaves the merge it '
          'replaced: $name', () async {
        final (:api, :container) = await open(
          firstMerged: firstMerge,
          shownMerged: shownMerge,
        );
        final storedBefore = [
          await storedPayload(firstId),
          await storedPayload(secondId),
        ];
        api.mergeFailure = const MoaCompletionFailed(500, 'boom');
        final outcome = Completer<Object?>();
        await startMerge(container, outcome: outcome, target: target);

        check(await outcome.future).isA<ComparisonMergeException>().has(
          (e) => e.reason,
          'reason',
        ).equals(ComparisonMergeFailure.failed);
        // Both merges are back on screen exactly as they were, and untouched
        // in the database; no source answer failed.
        check(shownAnswer(container).mergedResponse?.content)
            .equals('Old merge of the shown');
        check(shownAnswer(container).versions.single.merged)
            .isNotNull()
            .deepEquals(firstMerge);
        check(shownAnswer(container).error).isNull();
        check(await storedPayload(firstId)).deepEquals(storedBefore[0]);
        check(await storedPayload(secondId)).deepEquals(storedBefore[1]);
        check(await queuedUpdates()).isEmpty();
      });
    }

    test('a merge with no earlier merge leaves none when it fails before any '
        'text', () async {
      final (:api, :container) = await open();
      api.mergeFailure = const MoaCompletionFailed(500, 'boom');
      final outcome = Completer<Object?>();
      await startMerge(container, outcome: outcome);

      check(await outcome.future).isA<ComparisonMergeException>();
      check(shownAnswer(container).mergedResponse).isNull();
      check(shownAnswer(container).metadata!.containsKey('merged')).isFalse();
    });

    test('a newer merge that landed while a replacement failed is not erased',
        () async {
      final (:api, :container) = await open(shownMerged: shownMerge);
      api.holdMergeHeaders = Completer<void>();
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;

      // A pull stores another device's merge for the same answer meanwhile.
      container.read(chatMessagesProvider.notifier).updateMessageById(
        secondId,
        (message) => message.copyWith(
          metadata: {
            ...?message.metadata,
            'merged': {'status': true, 'content': 'Newer merge'},
          },
        ),
      );
      api.mergeFailure = const MoaCompletionFailed(500, 'boom');
      api.holdMergeHeaders!.complete();

      check(await outcome.future).isA<ComparisonMergeException>();
      check(shownAnswer(container).mergedResponse?.content)
          .equals('Newer merge');
    });

    for (final (name, cachedOwner, storedOwner) in [
      ('the stored chat names another owner', null, 'account-b'),
      ('the cached copy names another owner', 'account-b', null),
    ]) {
      test('another account\'s comparison is never merged: $name', () async {
        final (:api, :container) = await open(
          signedInAs: _accountA,
          cachedOwner: cachedOwner,
          storedOwner: storedOwner,
        );
        final storedBefore = [
          await storedPayload(firstId),
          await storedPayload(secondId),
        ];
        final outcome = Completer<Object?>();
        unawaited(startMerge(container, outcome: outcome));
        // A merge that was allowed to start would sit waiting for text.
        final error = await outcome.future.timeout(
          const Duration(seconds: 1),
          onTimeout: () => 'the merge went on to wait for text',
        );

        check(error).isA<ComparisonMergeException>().has(
          (e) => e.reason,
          'reason',
        ).equals(ComparisonMergeFailure.notMergeable);
        check(api.merges).isEmpty();
        check(shownAnswer(container).mergedResponse).isNull();
        check(await storedPayload(firstId)).deepEquals(storedBefore[0]);
        check(await storedPayload(secondId)).deepEquals(storedBefore[1]);
        check(await queuedUpdates()).isEmpty();
        check(container.read(comparisonMergeProvider)).isNull();
      });
    }

    test('the signed-in owner of a comparison can merge it', () async {
      final (:api, :container) = await open(
        signedInAs: _accountA,
        cachedOwner: _accountA.id,
        storedOwner: _accountA.id,
      );
      final outcome = Completer<Object?>();
      unawaited(startMerge(container, outcome: outcome));
      await api.mergeEntered.future;
      await Future<void>.delayed(Duration.zero);
      api.mergeUpdates!.add(const OpenWebUIContentDelta('Both agree.'));
      api.mergeUpdates!.add(const OpenWebUIStreamDone());
      await api.mergeUpdates!.close();

      check(await outcome.future).isNull();
      check((await storedPayload(secondId))['merged']).isA<Map<String, dynamic>>()
          .deepEquals({'status': true, 'content': 'Both agree.'});
    });
  });

  group('a model comparison is one durable turn and one request', () {
    const chatId = 'comparison-chat';
    const duplicate = Model(id: 'model-1', name: 'Model 1', isMultimodal: true);

    RequestCompletionPayload completionOf(List<OutboxOp> ops) =>
        RequestCompletionPayload.fromJson(
          jsonDecode(
                ops.singleWhere((op) => op.kind == 'requestCompletion').payload,
              )
              as Map<String, dynamic>,
        );

    Future<({_FanOutApi api, _GroupSocket socket, ProviderContainer container})>
    open({
      List<Model> available = const [duplicate],
      Map<String, dynamic>? storedParams,
      Map<String, String> picks = const {},
      bool socketConnected = true,
      bool trackSignIn = false,
      _QuietSyncEngine Function(AppDatabase, _FanOutApi)? engine,
      Map<String, dynamic>? storedBlob,
      User? account,
      bool webSearchAvailable = false,
      bool imageGenerationAvailable = false,
      bool modelSelectable = false,
      WorkerPort? worker,
      List<Override> overrides = const [],
    }) async {
      if (storedBlob == null) {
        await _seedChat(db, chatId, storedParams: storedParams);
      } else {
        // A chat the way the server stores it: envelope fields, and a history
        // the blob can be rebuilt from.
        await db.chatsDao.upsertServerChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: chatId,
            title: 'A',
            createdAt: 1,
            updatedAt: 1,
            blob: storedBlob,
          ),
        );
      }
      final api = _FanOutApi();
      final socket = _GroupSocket(chatId: chatId, connected: socketConnected);
      final messages = <ChatMessage>[_user('u0', 'earlier')];
      final container = _container(
        db: db,
        active: _conversation(chatId, messages, ChatStorageKind.openWebUi),
        messages: messages,
        api: api,
        syncEngine: engine?.call(db, api) ?? _QuietSyncEngine(db, api),
        socket: socket,
        webSearchAvailable: webSearchAvailable,
        imageGenerationAvailable: imageGenerationAvailable,
        modelSelectable: modelSelectable,
        extraOverrides: [
          modelsProvider.overrideWith(() => _ListedModels(available)),
          // The picker's own pick per model id, on the fan-out server.
          localReasoningEffortsProvider.overrideWith(
            () => _FixedEfforts({
              for (final MapEntry(:key, :value) in picks.entries)
                'openwebui:fan-out:$key': value,
            }),
          ),
          if (account != null) ..._signedInAs(account),
          if (trackSignIn)
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_signInEpochProvider),
            ),
          if (worker != null)
            workerManagerProvider.overrideWithValue(
              WorkerManager(worker: worker),
            ),
          ...overrides,
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsProvider.future);
      return (api: api, socket: socket, container: container);
    }

    ChatRequestCompletionRunner runnerFor(ProviderContainer container) =>
        container.read(
          Provider<ChatRequestCompletionRunner>(
            (ref) => ChatRequestCompletionRunner(
              ref,
              recoveryAttempts: 1,
              recoveryDelay: Duration.zero,
            ),
          ),
        );

    /// The chat blob the server would be sent, rebuilt from the stored rows.
    Future<Map<String, dynamic>> rebuiltBlob(String id) async => ChatBlobMapper
        .rowsToBlob(
          chatRowsFromDb(
            (await db.chatsDao.getChat(id))!,
            await db.messagesDao.getForChat(id),
          ),
        );

    Future<void> replay(ProviderContainer container) async {
      final op = (await db.outboxDao.pendingForChat(
        chatId,
      )).singleWhere((op) => op.kind == 'requestCompletion');
      await runnerFor(container).run(
        chatId: chatId,
        payload: jsonDecode(op.payload) as Map<String, dynamic>,
      );
    }

    test('admits one user row, one placeholder per model in its column and '
        'ONE completion op', () async {
      final (:api, :socket, :container) = await open();

      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      check(handles).length.equals(2);

      final rows = await db.messagesDao.getForChat(chatId);
      final user = rows.singleWhere((row) => row.role == 'user');
      final assistants = rows.where((row) => row.role == 'assistant').toList()
        ..sort((a, b) => a.orderIndex.compareTo(b.orderIndex));
      check(assistants.map((row) => row.id)).deepEquals([
        for (final handle in handles) handle.assistantMessageId,
      ]);
      check(assistants.map((row) => row.parentId)).every(
        (it) => it.equals(user.id),
      );
      check(
        assistants.map(
          (row) =>
              (jsonDecode(row.payload) as Map<String, dynamic>)['modelIdx'],
        ),
      ).deepEquals([0, 1]);
      final userPayload = jsonDecode(user.payload) as Map<String, dynamic>;
      check(userPayload['childrenIds']).isA<List<Object?>>().deepEquals([
        for (final handle in handles) handle.assistantMessageId,
      ]);
      check(userPayload['models']).isA<List<Object?>>().deepEquals([
        'model-1',
        'model-1',
      ]);

      final ops = await db.outboxDao.pendingForChat(chatId);
      final completions = ops.where((op) => op.kind == 'requestCompletion');
      check(completions).length.equals(1);
      final admitted = completionOf(ops);
      check(admitted.comparison).isNotNull();
      check(admitted.comparison!.isUsable).isTrue();
      check(admitted.comparison!.userMessageId).equals(user.id);
      check(
        admitted.comparison!.slots.map((slot) => slot.assistantMessageId),
      ).deepEquals([for (final handle in handles) handle.assistantMessageId]);
      check(admitted.assistantMessageId).equals(handles.first.assistantMessageId);
      // The chat opens on the first answer.
      check((await db.chatsDao.getChat(chatId))!.currentMessageId).equals(
        handles.first.assistantMessageId,
      );
      // Both placeholders are on screen, streaming, in their columns.
      final live = container.read(chatMessagesProvider);
      check(live.where((m) => m.role == 'assistant').map((m) => m.modelSlot))
          .deepEquals([0, 1]);
      check(api.requests).isEmpty();
    });

    test('admits any number of models: three answers, one column each, in '
        'ONE completion op', () async {
      final (:api, :socket, :container) = await open();

      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate, duplicate],
      );

      check(handles).length.equals(3);
      final assistants =
          (await db.messagesDao.getForChat(chatId))
              .where((row) => row.role == 'assistant')
              .toList()
            ..sort((a, b) => a.orderIndex.compareTo(b.orderIndex));
      check(
        assistants.map(
          (row) =>
              (jsonDecode(row.payload) as Map<String, dynamic>)['modelIdx'],
        ),
      ).deepEquals([0, 1, 2]);
      final ops = await db.outboxDao.pendingForChat(chatId);
      check(ops.where((op) => op.kind == 'requestCompletion')).length.equals(1);
      final ids = [for (final handle in handles) handle.assistantMessageId];
      check(
        completionOf(ops).comparison!.slots
            .map((slot) => slot.assistantMessageId),
      ).deepEquals(ids);

      // The queued turn, sent: one request naming each answer with its own
      // column, under its own question (the server reads the history from
      // that question's parent).
      await replay(container);
      final request = api.requests.single;
      check(request.messageIds!.map((t) => t.messageId)).deepEquals(ids);
      check(request.messageIds!.map((t) => t.modelIdx)).deepEquals([0, 1, 2]);
      final question = request.userMessage!;
      check(question['content']).equals('compare these');
      check(question['parentId']).equals('u0');
      check(question['childrenIds']).isA<List<Object?>>().deepEquals(ids);
    });

    test('refuses one model alone, writing nothing', () async {
      final (:api, :socket, :container) = await open();

      await check(
        durableCompareSend(
          container,
          'compare these',
          null,
          models: const [duplicate],
        ),
      ).throws<ComparisonAdmissionException>(
        (it) => it
            .has((e) => e.reason, 'reason')
            .equals(ComparisonAdmissionFailure.wrongModelCount),
      );
      check(await db.messagesDao.getForChat(chatId)).isEmpty();
    });

    test('replay sends ONE request that names every answer and binds each '
        'task to its own message', () async {
      final (:api, :socket, :container) = await open();
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final ids = [for (final h in handles) h.assistantMessageId];

      await replay(container);

      check(api.requests).length.equals(1);
      final request = api.requests.single;
      check(request.responseMessageId).equals(ids.first);
      check(request.messageIds!.map((t) => t.messageId)).deepEquals(ids);
      check(request.messageIds!.map((t) => t.modelIdx)).deepEquals([0, 1]);
      check(request.messageIds!.map((t) => t.modelId)).deepEquals([
        'model-1',
        'model-1',
      ]);
      final userMessage = request.userMessage!;
      check(userMessage['childrenIds']).isA<List<Object?>>().deepEquals(ids);
      check(userMessage['models']).isA<List<Object?>>().deepEquals([
        'model-1',
        'model-1',
      ]);
      check(userMessage['parentId']).equals('u0');

      // Every answer is marked submitted, so no later run can send again.
      for (final id in ids) {
        final row = (await db.messagesDao.getMessage(chatId, id))!;
        final metadata =
            (jsonDecode(row.payload) as Map<String, dynamic>)['metadata']
                as Map<String, dynamic>;
        check(metadata['completionSubmitted']).equals(true);
      }
      // Each live answer carries the task the server started for it.
      final live = {
        for (final m in container.read(chatMessagesProvider)) m.id: m,
      };
      check(live[ids[0]]!.metadata?['taskId']).equals('task-0');
      check(live[ids[1]]!.metadata?['taskId']).equals('task-1');
    });

    test('interleaved socket updates reach only their own answer, and one '
        'answer finishing does not finish the turn', () async {
      final (:api, :socket, :container) = await open();
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);

      String contentOf(String id) => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == id)
          .content;
      bool streaming(String id) => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == id)
          .isStreaming;

      socket.deliver(a, 'chat:completion', {'content': 'A one'});
      socket.deliver(b, 'chat:completion', {'content': 'B one'});
      socket.deliver(a, 'chat:completion', {'content': 'A one and two'});
      check(contentOf(a)).equals('A one and two');
      check(contentOf(b)).equals('B one');

      // The second answer (the list tail) finishes first.
      socket.deliver(b, 'chat:completion', {'content': 'B final', 'done': true});
      check(streaming(b)).isFalse();
      check(contentOf(b)).equals('B final');
      check(streaming(a)).isTrue();
      check(contentOf(a)).equals('A one and two');
      check(container.read(isChatStreamingProvider)).isTrue();

      // The first answer keeps streaming after its sibling finished.
      socket.deliver(a, 'chat:completion', {'content': 'A final', 'done': true});
      check(streaming(a)).isFalse();
      check(contentOf(a)).equals('A final');
      check(contentOf(b)).equals('B final');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('a failed answer fails alone and stopping one task leaves the other '
        'running', () async {
      final (:api, :socket, :container) = await open(account: _admin);
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);

      ChatMessage message(String id) => container
          .read(chatMessagesProvider)
          .firstWhere((candidate) => candidate.id == id);

      socket.deliver(b, 'chat:message:error', {
        'error': {'content': 'model b exploded'},
        'done': true,
      });
      check(message(b).error?.content).equals('model b exploded');
      check(message(b).isStreaming).isFalse();
      check(message(a).error).isNull();
      check(message(a).isStreaming).isTrue();

      socket.deliver(a, 'chat:completion', {'content': 'A partial'});
      await container.read(stopComparisonAnswerProvider)(a);
      check(api.stoppedTasks).deepEquals(['task-0']);
      check(message(a).isStreaming).isFalse();
      check(message(a).content).equals('A partial');
    });

    test("an answer from a model one of the user's devices offers reads Open "
        "WebUI's own words for a failure as a relay that may have run there, "
        'and so does that answer once it is asked again; another model\'s '
        'answer does not', () async {
      final (:api, :socket, :container) = await open(
        available: [duplicate, _deviceModel],
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: [duplicate, _deviceModel],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);

      // What 0.13.4's completion router reports for any relay failure before
      // the device answered: the relay's own words do not reach the client.
      for (final id in [a, b]) {
        socket.deliver(id, 'chat:message:error', {
          'error': {'content': 'Open WebUI: Server Connection Error'},
          'done': true,
        });
      }

      TetherRelayFailure? relayFailureOf(String id) => assistantMessageBlocks(
        container.read(chatMessagesProvider).firstWhere((m) => m.id == id),
      ).whereType<AssistantErrorBlock>().single.relayFailure;
      check(relayFailureOf(a)).isNull();
      check(relayFailureOf(b)).equals(TetherRelayFailure.interrupted);

      // Asked again, the failed answer becomes an earlier version of the
      // device's answer, and still reads as a relay that may have run.
      await regenerateMessage(container, 'compare these', null);
      final regenerated = container
          .read(chatMessagesProvider)
          .firstWhere(
            (m) => m.id == api.requests.last.messageIds!.single.messageId,
          );
      final earlier = regenerated.versions.singleWhere(
        (version) => version.id == b,
      );
      check(
        assistantVersionBlocks(
          earlier,
        ).whereType<AssistantErrorBlock>().single.relayFailure,
      ).equals(TetherRelayFailure.interrupted);
    });

    // As for one answer: a status a later attempt may pass goes back to the
    // outbox; a failed relay to a device settles every answer, since the
    // turn may have run there.
    for (final (detail, relay, outcome)
        in <(String, TetherRelayFailure?, String)>[
          (
            'Tether is offline.',
            TetherRelayFailure.unavailable,
            'settles every answer',
          ),
          ('Service Unavailable', null, 'is sent again later'),
        ]) {
      test('a comparison refused with 503 "$detail" $outcome', () async {
        final (:api, :socket, :container) = await open(
          available: [duplicate, _deviceModel],
        );
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: [duplicate, _deviceModel],
        );
        api.onRequest = () => throw ChatCompletionHttpException(503, detail);

        if (relay == null) {
          await check(replay(container)).throws<ChatCompletionHttpException>();
        } else {
          await check(replay(container)).throws<SyncTerminalException>();
        }

        for (final handle in handles) {
          final shown = container
              .read(chatMessagesProvider)
              .firstWhere((m) => m.id == handle.assistantMessageId);
          check(shown.isStreaming).equals(relay == null);
          check(shown.error?.relay).equals(relay);
        }
        check(api.requests).length.equals(1);
      });
    }

    test("a queued answer is read as its device's though the device leaves "
        'while it is sent', () async {
      final (:api, :socket, :container) = await open(
        available: [duplicate, _deviceModel],
      );
      const answer = 'queued-device-answer';
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: answer,
              chatId: chatId,
              role: 'assistant',
              content: '',
              model: Value(_deviceModel.id),
              createdAt: 1,
              orderIndex: 1,
              // As the turn was admitted, with the device's model picked.
              payload: jsonEncode(<String, dynamic>{
                'id': answer,
                'role': 'assistant',
                'content': '',
                'model': _deviceModel.id,
                'timestamp': 1,
                'isStreaming': true,
                'metadata': <String, dynamic>{kCompletionViaTetherKey: true},
              }),
            ),
          );
      // The picker holds another model; the device leaves while the turn
      // queued for its model is on its way.
      final listed = container.read(modelsProvider.notifier) as _ListedModels;
      api.onRequest = () => listed.offer(const [duplicate]);

      await runQueuedCompletion(
        container,
        chatId: chatId,
        assistantMessageId: answer,
        model: _deviceModel.id,
      );
      socket.deliver(answer, 'chat:message:error', {
        'error': {'content': 'Open WebUI: Server Connection Error'},
        'done': true,
      });

      check(
        assistantMessageBlocks(
          container.read(chatMessagesProvider).firstWhere((m) => m.id == answer),
        ).whereType<AssistantErrorBlock>().single.relayFailure,
      ).equals(TetherRelayFailure.interrupted);
    });

    test("a queued answer is read as its device's though it runs before the "
        'model list has the device again', () async {
      final (:api, :socket, :container) = await open(
        available: [duplicate, _deviceModel],
        modelSelectable: true,
      );
      final picker = container.read(selectedModelProvider.notifier);
      picker.set(_deviceModel);
      String? answer;
      await durableSend(
        container,
        'Ask the device',
        null,
        onAssistantPlaceholderCreated: (handle) =>
            answer = handle.assistantMessageId,
      );
      // The op runs later, with another model picked and a model list that
      // does not have the device yet.
      picker.set(duplicate);
      (container.read(modelsProvider.notifier) as _ListedModels).offer(const [
        duplicate,
      ]);

      await replay(container);
      socket.deliver(answer!, 'chat:message:error', {
        'error': {'content': 'Open WebUI: Server Connection Error'},
        'done': true,
      });

      check(
        assistantMessageBlocks(
          container
              .read(chatMessagesProvider)
              .firstWhere((m) => m.id == answer),
        ).whereType<AssistantErrorBlock>().single.relayFailure,
      ).equals(TetherRelayFailure.interrupted);
    });

    group('a turn whose attached files are still being prepared', () {
      Future<
        ({
          _FanOutApi api,
          ProviderContainer container,
          Future<List<ChatSendPlaceholderHandle>> admitted,
          List<String> navigated,
        })
      >
      begin() async {
        final (:api, :socket, :container) = await open(webSearchAvailable: true);
        (container.read(webSearchEnabledProvider.notifier) as _FalseWebSearch)
            .use(true);
        container
            .read(contextAttachmentsProvider.notifier)
            .addWeb(
              displayName: 'Page',
              content: 'page text',
              url: 'https://example.test/page',
            );
        api.holdFileInfo = Completer<void>();
        final navigated = <String>[];
        final admitted = durableCompareSend(
          container,
          'compare these',
          ['file-1'],
          models: const [duplicate, duplicate],
          onCommitted: () => navigated.add('chat'),
        );
        await api.fileInfoEntered.future.timeout(const Duration(seconds: 10));
        return (
          api: api,
          container: container,
          admitted: admitted,
          navigated: navigated,
        );
      }

      /// The composer as the user changes it while the files are prepared.
      void changeComposer(ProviderContainer container) {
        (container.read(webSearchEnabledProvider.notifier) as _FalseWebSearch)
            .use(false);
        container.read(contextAttachmentsProvider.notifier)
          ..clear()
          ..addWeb(
            displayName: 'Newer',
            content: 'newer text',
            url: 'https://example.test/newer',
          );
      }

      /// The turn as stored: after the chat's own last message, carrying only
      /// the context and the toggles it was sent with.
      Future<void> expectTurnAsSent() async {
        final rows = await db.messagesDao.getForChat(chatId);
        final user = jsonDecode(rows.singleWhere((r) => r.role == 'user').payload)
            as Map<String, dynamic>;
        check(user['parentId']).equals('u0');
        final urls = [
          for (final file in user['files'] as List<dynamic>)
            if ((file as Map<String, dynamic>)['url'] != null) file['url'],
        ];
        // The attached file and the page that was in the composer when sent.
        check(urls).deepEquals(['file-1', 'https://example.test/page']);
        final ops = await db.outboxDao.pendingForChat(chatId);
        check(ops.where((op) => op.kind == 'requestCompletion')).length.equals(1);
        check(completionOf(ops).enableWebSearch).isTrue();
      }

      test('a chat opened meanwhile keeps its transcript and composer, and the '
          'turn lands in the chat it was sent from', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        final opened = [_user('b0', 'Another chat')];
        container
            .read(activeConversationProvider.notifier)
            .set(_conversation('chat-b', opened, ChatStorageKind.openWebUi));
        container.read(chatMessagesProvider.notifier).setMessages(opened);
        changeComposer(container);

        api.holdFileInfo!.complete();
        final handles = await admitted;

        check(handles).length.equals(2);
        // The chat on screen is not given the turn, nor navigated away from.
        check(container.read(activeConversationProvider)!.id).equals('chat-b');
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals(['b0']);
        check(navigated).isEmpty();
        check(
          container.read(contextAttachmentsProvider).map((a) => a.displayName),
        ).deepEquals(['Newer']);
        await expectTurnAsSent();
      });

      test('a toggle or context changed meanwhile does not reach the turn and '
          'is not lost', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        changeComposer(container);

        api.holdFileInfo!.complete();
        final handles = await admitted;

        // The turn is shown once, in the chat it was sent from.
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals([
          'u0',
          handles.first.userMessageId!,
          for (final handle in handles) handle.assistantMessageId,
        ]);
        check(navigated).deepEquals(['chat']);
        await expectTurnAsSent();
        // What the user changed the composer to is theirs: not sent, not cleared.
        check(
          container.read(contextAttachmentsProvider).map((a) => a.displayName),
        ).deepEquals(['Newer']);
        check(container.read(webSearchEnabledProvider)).isFalse();
      });

      test('Temporary Chat switched on meanwhile is for the next message', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        container.read(temporaryChatEnabledProvider.notifier).set(true);

        api.holdFileInfo!.complete();
        await admitted;

        check(navigated).deepEquals(['chat']);
        await expectTurnAsSent();
      });
    });

    group('stopping one answer needs the server to accept it', () {
      Future<
        ({
          _FanOutApi api,
          ProviderContainer container,
          ChatMessage Function(String) message,
          String a,
          String b,
        })
      >
      running(User account) async {
        final (:api, :socket, :container) = await open(account: account);
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: const [duplicate, duplicate],
        );
        final [a, b] = [for (final h in handles) h.assistantMessageId];
        await replay(container);
        socket.deliver(a, 'chat:completion', {'content': 'A partial'});
        socket.deliver(b, 'chat:completion', {'content': 'B partial'});
        return (
          api: api,
          container: container,
          message: (String id) => container
              .read(chatMessagesProvider)
              .firstWhere((candidate) => candidate.id == id),
          a: a,
          b: b,
        );
      }

      test('a regular user is never sent to the admin-only route, even by a '
          'stale call', () async {
        final (:api, :container, :message, :a, :b) = await running(_accountA);

        await container.read(stopComparisonAnswerProvider)(a);

        check(api.stoppedTasks).isEmpty();
        for (final id in [a, b]) {
          check(message(id).isStreaming).isTrue();
          check(message(id).error).isNull();
        }
        check(message(a).metadata?['taskId']).equals('task-0');
        check(message(a).content).equals('A partial');
      });

      test('a refused stop leaves the answer live, with its text and task, '
          'and its sibling untouched', () async {
        final (:api, :container, :message, :a, :b) = await running(_admin);
        api.stopFailure = DioException.badResponse(
          statusCode: 401,
          requestOptions: RequestOptions(path: '/api/tasks/stop/task-0'),
          response: Response<dynamic>(
            requestOptions: RequestOptions(path: '/api/tasks/stop/task-0'),
            statusCode: 401,
          ),
        );

        await container.read(stopComparisonAnswerProvider)(a);

        check(api.stoppedTasks).deepEquals(['task-0']);
        check(message(a).isStreaming).isTrue();
        check(message(a).content).equals('A partial');
        check(message(a).metadata?['taskId']).equals('task-0');
        check(message(a).error).isNull();
        check(message(b).isStreaming).isTrue();
        check(message(b).content).equals('B partial');
        check(message(b).metadata?['taskId']).equals('task-1');
      });

      test('the answer settles only once the server has acknowledged, and '
          'then only that answer', () async {
        final (:api, :container, :message, :a, :b) = await running(_admin);
        final acknowledge = Completer<void>();
        api.holdStop = acknowledge;
        final told = <Set<String>>[];
        container.listen(stoppedAnswersProvider, (_, ids) => told.add(ids));

        final stopping = container.read(stopComparisonAnswerProvider)(a);
        await Future<void>.delayed(Duration.zero);
        check(api.stoppedTasks).deepEquals(['task-0']);
        check((message(a).isStreaming, told.length)).equals((true, 0));
        acknowledge.complete();
        await stopping;
        check(told.map((it) => [...it])).deepEquals([[a], []]);
        check((message(a).content, message(b).isStreaming))
            .equals(('A partial', true));
      });

      // Whether its reply then comes back or is lost.
      for (final replyLost in [false, true]) {
        test('an answer the server ends while the stop is out is reported '
            'stopped (reply lost: $replyLost)', () async {
          final (:api, :socket, :container) = await open(account: _admin);
          final handles = await durableCompareSend(
            container,
            'compare these',
            null,
            models: const [duplicate, duplicate],
          );
          final [a, b] = [for (final h in handles) h.assistantMessageId];
          await replay(container);
          socket.deliver(a, 'chat:completion', {'content': 'A partial'});
          socket.deliver(b, 'chat:completion', {'content': 'B partial'});
          ChatMessage message(String id) => container
              .read(chatMessagesProvider)
              .firstWhere((candidate) => candidate.id == id);
          final acknowledge = api.holdStop = Completer<void>();

          final stopping = container.read(stopComparisonAnswerProvider)(a);
          // The stop is out (its reply held).
          check(api.stoppedTasks).deepEquals(['task-0']);
          // Its end comes before that reply, and a refresh drops its task.
          socket.deliver(a, 'chat:completion', {
            'content': 'A partial',
            'done': true,
          });
          container
              .read(chatMessagesProvider.notifier)
              .updateMessageById(a, (m) => m.copyWith(metadata: const {}));
          check(message(a).isStreaming).isFalse();
          if (replyLost) api.stopFailure = StateError('no reply');
          acknowledge.complete();

          check(await stopping).equals(ComparisonAnswerStop.stopped);
          check(message(a).content).equals('A partial');
          check(message(b).isStreaming).isTrue();
        });
      }

      // The second sign-in is the same account, so only the authentication
      // session tells it apart from the one that asked.
      for (final (name, signIns) in [
        ('the account changed', [_accountB]),
        ('the same account left and signed back in', [_accountB, _admin]),
      ]) {
        test('an acknowledgement that arrives after $name alters nothing '
            'for the new sign-in', () async {
          final (:api, :container, :message, :a, :b) = await running(_admin);
          final acknowledge = Completer<void>();
          api.holdStop = acknowledge;

          // The app always has the authentication session observed (the socket
          // and chat sync providers watch it), and a sign-in never follows
          // another without the network between them, so each one is seen as
          // it happens rather than collapsed into the account it returns to.
          container.listen(openWebUiAuthSessionEpochProvider, (_, _) {});
          final stopping = container.read(stopComparisonAnswerProvider)(a);
          await Future<void>.delayed(Duration.zero);
          final askedUnder = container.read(openWebUiAuthSessionEpochProvider);
          for (final account in signIns) {
            container.read(_switchableAccountProvider.notifier).signIn(account);
            await Future<void>.delayed(Duration.zero);
          }
          check(
            identical(
              askedUnder,
              container.read(openWebUiAuthSessionEpochProvider),
            ),
          ).isFalse();
          acknowledge.complete();
          await stopping;

          check(message(a).isStreaming).isTrue();
          check(message(a).content).equals('A partial');
          check(message(a).error).isNull();
          check(message(b).isStreaming).isTrue();
        });
      }
    });

    test('stop-all settles every answer, including one that is not the '
        'list tail, for a regular user', () async {
      final (:api, :socket, :container) = await open(account: _accountA);
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);

      // The tail finished; the first answer is still running.
      socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});
      check(container.read(isChatStreamingProvider)).isTrue();

      container.read(stopGenerationProvider)();
      // The stop also drops the chat's queued op and stops its tasks; let those
      // finish before the database goes away.
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      // One chat-wide stop covers the tasks of every answer.
      check(api.stoppedChats).isNotEmpty();
      check(api.stoppedChats.toSet()).deepEquals({chatId});
      check(container.read(isChatStreamingProvider)).isFalse();
      check(
        container
            .read(chatMessagesProvider)
            .where((m) => m.role == 'assistant')
            .every((m) => !m.isStreaming),
      ).isTrue();
      // The first answer kept what it had streamed.
      socket.deliver(a, 'chat:completion', {'content': 'late text'});
      check(
        container
            .read(chatMessagesProvider)
            .firstWhere((m) => m.id == a)
            .isStreaming,
      ).isFalse();
    });

    // A pull rewrites the answers' rows, marks and all; the op still says the
    // group was accepted.
    for (final (label, unmarked) in const [
      ('only one answer still shows it was accepted', 1),
      ('a pull replaced every answer', 2),
    ]) {
      test('a replay after acceptance never sends the group again, even when '
          '$label', () async {
        final (:api, :socket, :container) = await open();
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: const [duplicate, duplicate],
        );
        await replay(container);
        check(api.requests).length.equals(1);

        // The last [unmarked] answers carry no sign now: they look fresh.
        for (final handle in handles.reversed.take(unmarked)) {
          final row = (await db.messagesDao.getMessage(
            chatId,
            handle.assistantMessageId,
          ))!;
          final payload = jsonDecode(row.payload) as Map<String, dynamic>
            ..remove('metadata');
          await db.messagesDao.upsertLocalEcho(
            MessageRowData(
              id: row.id,
              chatId: chatId,
              parentId: row.parentId,
              role: 'assistant',
              content: '',
              model: row.model,
              createdAt: row.createdAt,
              orderIndex: row.orderIndex,
              payload: payload,
            ),
          );
        }
        await replay(container);
        check(api.requests).length.equals(1);
      });
    }

    test('an answer that landed first does not complete the group', () async {
      final (:api, :socket, :container) = await open();
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      // The first answer finished (its marker says so) before any replay ran
      // with a stored acceptance marker on the second.
      await db.messagesDao.markAssistantCompletionRecoveryFailed(
        chatId: chatId,
        messageId: handles.first.assistantMessageId,
        error: 'finished elsewhere',
      );

      await replay(container);

      // It is recovery, not a fresh request, and the second is settled with a
      // reason instead of being left as a silent empty bubble.
      check(api.requests).isEmpty();
      final second = (await db.messagesDao.getMessage(
        chatId,
        handles.last.assistantMessageId,
      ))!;
      final payload = jsonDecode(second.payload) as Map<String, dynamic>;
      check(payload['error']).isNotNull();
    });

    test('an unusable snapshot is refused rather than sent as a single '
        'answer', () async {
      final (:api, :socket, :container) = await open();
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final op = (await db.outboxDao.pendingForChat(
        chatId,
      )).singleWhere((op) => op.kind == 'requestCompletion');
      final payload = jsonDecode(op.payload) as Map<String, dynamic>;
      // A group with one slot left decodes as a group, not as "no group".
      (payload['comparison'] as Map<String, dynamic>)['slots'] = [
        (payload['comparison']['slots'] as List).first,
      ];

      await check(
        runnerFor(container).run(chatId: chatId, payload: payload),
      ).throws<SyncTerminalException>();
      check(api.requests).isEmpty();
      check(handles).length.equals(2);
    });

    // Only an ABSENT `comparison` key is a single-answer turn. Whatever else
    // the stored op holds, a group that cannot be read is refused: sent as an
    // ordinary completion it would lose answers, and a shortened group would
    // silently drop one.
    final damages = <String, Object? Function(Map<String, dynamic> group)>{
      'null': (_) => null,
      'scalar': (_) => 'damaged snapshot',
      'a snapshot with no slots': (group) => {
        'userMessageId': group['userMessageId'],
      },
      'a damaged third slot': (group) => {
        ...group,
        'slots': [...(group['slots'] as List), <String, dynamic>{}],
      },
      'a scalar third slot': (group) => {
        ...group,
        'slots': [...(group['slots'] as List), 'asst-2'],
      },
      'repeated answer ids': (group) {
        final slots = group['slots'] as List;
        return {
          ...group,
          'slots': [
            slots.first,
            {
              ...(slots.last as Map<String, dynamic>),
              'assistantMessageId':
                  (slots.first as Map<String, dynamic>)['assistantMessageId'],
            },
          ],
        };
      },
    };
    for (final headless in [false, true]) {
      for (final damage in damages.entries) {
        test('a damaged snapshot (${damage.key}) is refused without a request '
            '${headless ? 'when the chat is not on screen' : 'on screen'}', () async {
          final (:api, :socket, :container) = await open();
          await durableCompareSend(
            container,
            'compare these',
            null,
            models: const [duplicate, duplicate],
          );
          final op = (await db.outboxDao.pendingForChat(
            chatId,
          )).singleWhere((op) => op.kind == 'requestCompletion');
          final payload = jsonDecode(op.payload) as Map<String, dynamic>;
          payload['comparison'] = damage.value(
            payload['comparison'] as Map<String, dynamic>,
          );
          if (headless) {
            (container.read(chatMessagesProvider.notifier)
                    as _TestMessagesNotifier)
                .setMessages(const <ChatMessage>[]);
            container
                .read(activeConversationProvider.notifier)
                .set(
                  _conversation(
                    'another-chat',
                    const <ChatMessage>[],
                    ChatStorageKind.openWebUi,
                  ),
                );
          }

          await check(
            runnerFor(container).run(chatId: chatId, payload: payload),
          ).throws<SyncTerminalException>();
          check(api.requests).isEmpty();
        });
      }
    }

    test('an op queued before comparisons existed still replays as an '
        'ordinary single answer', () async {
      final (:api, :socket, :container) = await open();
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final op = (await db.outboxDao.pendingForChat(
        chatId,
      )).singleWhere((op) => op.kind == 'requestCompletion');
      final payload = jsonDecode(op.payload) as Map<String, dynamic>
        ..remove('comparison');
      check(RequestCompletionPayload.fromJson(payload).comparison).isNull();
      // Replayed with another chat on screen, as the drainer would after a
      // restart, so the turn's own streaming placeholders do not hold it.
      (container.read(chatMessagesProvider.notifier) as _TestMessagesNotifier)
          .setMessages(const <ChatMessage>[]);
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation(
              'another-chat',
              const <ChatMessage>[],
              ChatStorageKind.openWebUi,
            ),
          );

      await runnerFor(container).run(chatId: chatId, payload: payload);

      check(api.requests).length.equals(1);
      check(api.requests.single.messageIds).isNull();
      check(api.requests.single.responseMessageId)
          .equals(handles.first.assistantMessageId);
    });

    test('a failed drain after the turn is committed keeps the turn on screen '
        'and its one op queued, so nothing invites a second send', () async {
      final (:api, :socket, :container) = await open(
        engine: _ThrowingDrainEngine.new,
      );

      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );

      check(handles).length.equals(2);
      check(
        (await db.outboxDao.pendingForChat(
          chatId,
        )).where((op) => op.kind == 'requestCompletion'),
      ).length.equals(1);
      check(
        container.read(chatMessagesProvider).map((m) => m.id),
      ).deepEquals([
        'u0',
        (await db.messagesDao.getForChat(chatId))
            .singleWhere((row) => row.role == 'user')
            .id,
        for (final handle in handles) handle.assistantMessageId,
      ]);
      check(api.requests).isEmpty();
    });

    test('an existing chat\'s model list and answers are in the rebuilt chat '
        'blob, beside every field the server keeps', () async {
      final (:api, :socket, :container) = await open(
        storedBlob: <String, dynamic>{
          'title': 'A',
          'models': <String>['older-model'],
          'params': <String, dynamic>{'temperature': 0.2},
          'x_upstream_only': <String, dynamic>{'keep': true},
          'history': <String, dynamic>{
            'currentId': 'u0',
            'messages': <String, dynamic>{
              'u0': <String, dynamic>{
                'id': 'u0',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'earlier',
                'timestamp': 1,
              },
            },
          },
        },
      );

      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );

      final blob = await rebuiltBlob(chatId);
      check(blob['models']).isA<List<Object?>>().deepEquals([
        'model-1',
        'model-1',
      ]);
      check(blob['params']).isA<Map<String, dynamic>>().deepEquals({
        'temperature': 0.2,
      });
      check(blob['x_upstream_only']).isA<Map<String, dynamic>>().deepEquals({
        'keep': true,
      });
      _expectComparisonHistory(blob, handles);
    });

    test('a new chat\'s blob holds the same model list and answers', () async {
      final api = _FanOutApi();
      final container = _container(
        db: db,
        active: null,
        messages: const <ChatMessage>[],
        api: api,
        syncEngine: _QuietSyncEngine(db, api),
        socket: _GroupSocket(chatId: chatId, connected: true),
        extraOverrides: [
          modelsProvider.overrideWith(() => _ListedModels(const [duplicate])),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsProvider.future);

      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );

      final localId = container.read(activeConversationProvider)!.id;
      final blob = await rebuiltBlob(localId);
      check(blob['models']).isA<List<Object?>>().deepEquals([
        'model-1',
        'model-1',
      ]);
      _expectComparisonHistory(blob, handles);
    });

    test('a server that answers one response keeps it and explains the '
        'rest, without sending again', () async {
      final (:api, :socket, :container) = await open();
      api.answerSynchronously = true;
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );

      await replay(container);

      check(api.requests).length.equals(1);
      final second = (await db.messagesDao.getMessage(
        chatId,
        handles.last.assistantMessageId,
      ))!;
      final payload = jsonDecode(second.payload) as Map<String, dynamic>;
      check(
        (payload['error'] as Map<String, dynamic>)['content'],
      ).isA<String>().contains('cannot compare');
    });

    test('a saved effort joins only the models that would be sent '
        'it', () async {
      // A model that does not advertise reasoning effort is sent only its own
      // pick (issue #611), and the group shares one value, so it joins a
      // saved effort only when it picked that same value. A model that
      // explicitly refuses the parameter blocks the group in either order.
      const reasoning = Model(
        id: 'reasoner',
        name: 'Reasoner',
        supportedParameters: ['reasoning_effort'],
      );
      const plain = Model(id: 'plain', name: 'Plain');
      const picked = Model(id: 'picked', name: 'Picked');
      const refuser = Model(
        id: 'refuser',
        name: 'Refuser',
        capabilities: <String, dynamic>{'reasoning_effort': false},
      );
      final (:api, :socket, :container) = await open(
        available: const [reasoning, plain, picked, refuser],
        storedParams: {'reasoning_effort': 'high'},
        picks: const {'picked': 'high'},
      );

      for (final order in [
        const [reasoning, refuser],
        const [refuser, reasoning],
        const [reasoning, plain],
        const [plain, reasoning],
      ]) {
        await check(
          durableCompareSend(container, 'compare', null, models: order),
        ).throws<ComparisonAdmissionException>(
          (it) => it
              .has((e) => e.reason, 'reason')
              .equals(ComparisonAdmissionFailure.settingsConflict),
        );
      }
      // Nothing was written or left on screen by the refusals.
      check(await db.messagesDao.getForChat(chatId)).isEmpty();
      check(await db.outboxDao.pendingForChat(chatId)).isEmpty();
      check(container.read(chatMessagesProvider)).length.equals(1);
      check(api.requests).isEmpty();

      // With its own matching pick the undeclared model is admitted, and the
      // one shared request carries the saved value for both answers.
      final handles = await durableCompareSend(
        container,
        'compare',
        null,
        models: const [picked, reasoning],
      );
      await replay(container);
      check(api.requests).length.equals(1);
      final params = api.requests.single.chatParams;
      check(params).isNotNull();
      check(params!['reasoning_effort']).equals('high');
      check(handles).length.equals(2);
    });

    test('an undeclared model\'s own pick counts among the picker '
        'values', () async {
      // With nothing saved on the chat the picker's values must wire the
      // same way for every answer. An undeclared model sends its own pick,
      // so it agrees with a reasoning model that picked the same value and
      // conflicts with a model left on Automatic.
      const reasoning = Model(
        id: 'reasoner',
        name: 'Reasoner',
        supportedParameters: ['reasoning_effort'],
      );
      const plain = Model(id: 'plain', name: 'Plain');
      const picked = Model(id: 'picked', name: 'Picked');
      final (:api, :socket, :container) = await open(
        available: const [reasoning, plain, picked],
        picks: const {'reasoner': 'high', 'picked': 'high'},
      );

      await check(
        durableCompareSend(
          container,
          'compare',
          null,
          models: const [picked, plain],
        ),
      ).throws<ComparisonAdmissionException>(
        (it) => it
            .has((e) => e.reason, 'reason')
            .equals(ComparisonAdmissionFailure.settingsConflict),
      );

      final handles = await durableCompareSend(
        container,
        'compare',
        null,
        models: const [picked, reasoning],
      );
      check(handles).length.equals(2);
    });

    test('a chat that is not on screen is driven headlessly: one request, '
        'every answer reconciled, none streamed into the wrong chat', () async {
      final (:api, :socket, :container) = await open(
        engine: (db, api) => _PartialLandingEngine(db, api),
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      (container.read(chatMessagesProvider.notifier) as _TestMessagesNotifier)
          .setMessages(const <ChatMessage>[]);
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('another-chat', const [], ChatStorageKind.openWebUi),
          );
      (container.read(syncEngineProvider.notifier) as _PartialLandingEngine)
          .landedIds = [a];

      await replay(container);

      check(api.requests).length.equals(1);
      check(api.requests.single.messageIds!.map((t) => t.messageId)).deepEquals(
        [a, b],
      );
      // Nothing streams into the chat on screen: no handler was attached.
      check(socket.handlers).isEmpty();
      // The answer that landed is left alone; the one that never did is settled
      // with a reason instead of staying a silent empty bubble.
      final first = jsonDecode(
        (await db.messagesDao.getMessage(chatId, a))!.payload,
      ) as Map<String, dynamic>;
      final second = jsonDecode(
        (await db.messagesDao.getMessage(chatId, b))!.payload,
      ) as Map<String, dynamic>;
      check(first.containsKey('error')).isFalse();
      check(second['error']).isNotNull();
      for (final payload in [first, second]) {
        check((payload['metadata'] as Map)['completionSubmitted']).equals(true);
      }
    });

    /// Admits a comparison of [text] and claims its op, as the drainer does.
    Future<({List<String> ids, Map<String, dynamic> payload})> claimed(
      ProviderContainer container, {
      String text = 'compare these',
    }) async {
      final handles = await durableCompareSend(
        container,
        text,
        null,
        models: const [duplicate, duplicate],
      );
      final op = (await db.outboxDao.pendingForChat(chatId))
          .singleWhere((op) => op.kind == 'requestCompletion');
      await (db.update(db.outboxOps)..where((t) => t.seq.equals(op.seq))).write(
        const OutboxOpsCompanion(status: Value(OutboxStatus.inFlight)),
      );
      return (
        ids: [for (final handle in handles) handle.assistantMessageId],
        payload: jsonDecode(op.payload) as Map<String, dynamic>,
      );
    }

    Future<Map<String, dynamic>> storedAnswerOf(String id) async =>
        jsonDecode((await db.messagesDao.getMessage(chatId, id))!.payload)
            as Map<String, dynamic>;

    // A failed relay to a device is saved with Open WebUI's generic words:
    // only the model each answer was sent to tells it apart, whether the
    // answers are collected as the request ends or by a later run.
    for (final later in [false, true]) {
      test('a comparison that is not on screen reads each answer\'s saved '
          'error with its own model (${later ? 'a later run' : 'as it '
                    'ends'})', () async {
        final (:api, :socket, :container) = await open(
          available: [_deviceModel, duplicate],
          engine: (db, api) => _PartialLandingEngine(db, api),
        );
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: [_deviceModel, duplicate],
        );
        final [device, plain] = [for (final h in handles) h.assistantMessageId];
        (container.read(chatMessagesProvider.notifier) as _TestMessagesNotifier)
            .setMessages(const <ChatMessage>[]);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'another-chat',
                const [],
                ChatStorageKind.openWebUi,
              ),
            );
        final engine =
            container.read(syncEngineProvider.notifier) as _PartialLandingEngine
              ..savedError = const ChatMessageError(
                content: 'Open WebUI: Server Connection Error',
              );
        if (later) {
          // Neither answer has landed when the run that sent them stops
          // looking; the server still runs both.
          api.activeTaskIds = const ['task-device', 'task-plain'];
          await check(replay(container)).throws<OutboxDeferralException>();
          api.activeTaskIds = const [];
        }
        engine.landedIds = [device, plain];

        await replay(container);

        check(api.requests).length.equals(1);
        check(((await storedAnswerOf(device))['error'] as Map)['tetherRelay'])
            .equals('interrupted');
        check(((await storedAnswerOf(plain))['error'] as Map)['tetherRelay'])
            .isNull();
      });
    }

    test(
      "a comparison that is not on screen sends the device's answer as "
      "the device's though another answer is the chat's current one",
      () async {
        final (:api, :socket, :container) = await open(
          available: [_deviceModel, duplicate],
        );
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: [_deviceModel, duplicate],
        );
        final [device, plain] = [for (final h in handles) h.assistantMessageId];
        (container.read(chatMessagesProvider.notifier) as _TestMessagesNotifier)
            .setMessages(const <ChatMessage>[]);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'another-chat',
                const [],
                ChatStorageKind.openWebUi,
              ),
            );
        // The other answer was picked: the chat is read back with the
        // device's answer beside it, among its versions.
        await (db.update(db.chats)..where((t) => t.id.equals(chatId))).write(
          ChatsCompanion(currentMessageId: Value(plain)),
        );
        // What 0.13.4's completion router reports for a relay that failed
        // before the device answered.
        api.refusal = (
          status: 500,
          detail: 'Open WebUI: Server Connection Error',
        );

        await check(replay(container)).throws<SyncTerminalException>();

        check(api.requests).length.equals(1);
        for (final id in [device, plain]) {
          check(((await storedAnswerOf(id))['error'] as Map)['tetherRelay'])
              .equals('interrupted');
        }
      },
    );

    test('a Stop while a comparison that is not on screen is assembled sends '
        'no request, and every answer ends stopped', () async {
      final worker = _HeldWorker(holding: false);
      final (:api, :socket, :container) = await open(worker: worker);
      // Long enough that the chat is assembled on a worker, held below.
      final (:ids, :payload) = await claimed(
        container,
        text: 'Compare these beans. ' * 3000,
      );
      (container.read(chatMessagesProvider.notifier) as _TestMessagesNotifier)
          .setMessages(const <ChatMessage>[]);
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('another-chat', const [], ChatStorageKind.openWebUi),
          );
      worker.holding = true;

      final running = runnerFor(container)
          .run(chatId: chatId, payload: payload);
      await worker.asked.future;
      // Stop aborts the last answer, which nothing has registered yet, and its
      // write marks the op.
      api.cancelStreamingMessage(ids.last);
      await container
          .read(chatLocksProvider)
          .runExclusive(
            chatId,
            () => db.chatsDao.cancelPendingCompletion(chatId),
          );
      worker.release.complete();
      await running;

      check(api.requests).isEmpty();
      for (final id in ids) {
        check((await storedAnswerOf(id))['isStreaming']).equals(false);
      }
    });

    test('a Stop while a comparison on screen prepares its request sends no '
        'request, and no answer shows as streaming again', () async {
      final (:api, :socket, :container) = await open();
      final (:ids, :payload) = await claimed(container);
      // As the composer does.
      container.listen(openChatAnswersProvider, (_, _) {});
      await pumpEventQueue();
      api.holdSettings = Completer<void>();

      final running = runnerFor(container)
          .run(chatId: chatId, payload: payload);
      await api.settingsEntered.future;
      final stopping = container.read(stopGenerationSettledProvider)();
      final streamed = _Streamed(container, ids);
      api.holdSettings!.complete();
      await running;
      await stopping;
      streamed.close();

      check(streamed.ids).isEmpty();
      check(api.requests).isEmpty();
      final shown = {
        for (final message in container.read(chatMessagesProvider))
          message.id: message,
      };
      for (final id in ids) {
        check(shown[id]!.isStreaming).isFalse();
        check((await storedAnswerOf(id))['isStreaming']).equals(false);
      }
    });

    test('a Stop while the last check before a comparison\'s request reads '
        'its op sends no request, and no answer streams again', () async {
      final (:api, :socket, :container) = await open();
      final (:ids, :payload) = await claimed(container);
      // As the composer does.
      container.listen(openChatAnswersProvider, (_, _) {});
      await pumpEventQueue();
      final wire = _HeldCompletionAdapter();
      api.sendOverWire(wire);
      // Taken as the answers' send is registered, right before the check
      // reads the op: the read waits behind it, and Stop's write behind that.
      final locks = container.read(chatLocksProvider);
      final read = Completer<void>();
      final registered = Completer<void>();
      api.onBeginSend = (_) {
        if (registered.isCompleted) return;
        registered.complete();
        unawaited(locks.runExclusive(chatId, () => read.future));
      };

      final running = runnerFor(container)
          .run(chatId: chatId, payload: payload);
      await registered.future;
      final stopping = container.read(stopGenerationSettledProvider)();
      final streamed = _Streamed(container, ids);
      read.complete();
      await running;
      await stopping;
      streamed.close();

      check(streamed.ids).isEmpty();
      check(wire.entered.isCompleted).isFalse();
      final shown = {
        for (final message in container.read(chatMessagesProvider))
          message.id: message,
      };
      for (final id in ids) {
        check(shown[id]!.isStreaming).isFalse();
        check((await storedAnswerOf(id))['isStreaming']).equals(false);
      }
    });

    test('a Stop while a comparison\'s request is on its way aborts it, and '
        'every answer ends stopped, none of them answered', () async {
      final (:api, :socket, :container) = await open();
      final (:ids, :payload) = await claimed(container);
      final wire = _HeldCompletionAdapter();
      api.sendOverWire(wire);

      final running = runnerFor(container)
          .run(chatId: chatId, payload: payload);
      await wire.entered.future;
      // Stop aborts the last answer at once, before the server answers.
      container.read(stopGenerationProvider)();
      wire.release.complete();
      await running;

      for (final id in ids) {
        final answer = await storedAnswerOf(id);
        check(answer['isStreaming']).equals(false);
        check(answer['error']).isNull();
        check(
          (answer['metadata'] as Map<String, dynamic>?)?['completionSubmitted'],
        ).isNull();
      }
      await pumpEventQueue();
    });

    test('an account change during a delayed response sends nothing again and '
        'streams nothing into the next account', () async {
      final (:api, :socket, :container) = await open(trackSignIn: true);
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      api.holdResponse = Completer<void>();

      final replaying = replay(container);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      check(api.requests).length.equals(1);

      // Another account signs in while the server is still answering.
      container.read(_signInEpochProvider.notifier).rotate();
      api.holdResponse!.complete();
      await replaying;

      check(api.requests).length.equals(1);
      check(socket.handlers).isEmpty();
      // The earlier account's answers received nothing from the late response.
      for (final handle in handles) {
        final shown = container
            .read(chatMessagesProvider)
            .firstWhere((m) => m.id == handle.assistantMessageId);
        check(shown.content).isEmpty();
        check(shown.metadata?['taskId']).isNull();
      }
    });

    // Whichever backend's model the composer holds, a compared answer is
    // asked of the chat's server, on its own model, in its own column.
    for (final (composerName, composerOf)
        in <(String, (Model, List<Override>) Function())>[
          ('the first model', () => (duplicate, const <Override>[])),
          // Refused outright before: a LibreChat model continues no other
          // chat.
          (
            'a LibreChat model',
            () => (
              libreChatCatalog(
                startupConfig: const <String, dynamic>{},
                endpoints: const <String, dynamic>{
                  'Sample': <String, dynamic>{'order': 0},
                },
                models: const <String, List<String>>{
                  'Sample': <String>['sample-model'],
                },
              ).single,
              const <Override>[],
            ),
          ),
          // A connection kept in the server: before, the answer was asked of
          // the connection's own model.
          (
            'a Direct model kept in the server',
            () {
              final profile = DirectConnectionProfile(
                id: 'kept-profile',
                name: 'Kept in the server',
                adapterKey: kOpenAiCompatibleAdapterKey,
                baseUrl: 'https://provider.example.test/v1',
                modelIdPrefix: 'kept',
              );
              final registry = DirectModelRegistry();
              final kept = registry
                  .replaceProfileModels(
                    profile,
                    <DirectRemoteModel>[
                      DirectRemoteModel(
                        id: 'provider/model',
                        name: 'Provider model',
                      ),
                    ],
                    source: DirectModelSource.openWebUi,
                    openWebUiUrlIndex: 0,
                  )
                  .single;
              return (
                kept,
                <Override>[
                  directModelRegistryProvider.overrideWithValue(registry),
                  effectiveDirectConnectionProfilesFutureProvider.overrideWith(
                    (ref) async => <DirectConnectionProfile>[profile],
                  ),
                ],
              );
            },
          ),
        ]) {
      test('with $composerName in the composer, regenerating the second '
          'answer asks for ONLY that answer, in its own column, with its own '
          'model', () async {
        const other = Model(id: 'model-2', name: 'Model 2');
        final (composer, overrides) = composerOf();
        final (:api, :socket, :container) = await open(
          available: const [duplicate, other],
          modelSelectable: true,
          overrides: overrides,
        );
        final handles = await durableCompareSend(
          container,
          'compare these',
          null,
          models: const [duplicate, other],
        );
        final [a, b] = [for (final h in handles) h.assistantMessageId];
        await replay(container);
        socket.deliver(a, 'chat:completion', {'content': 'A', 'done': true});
        socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});
        check(api.requests).length.equals(1);
        container.read(selectedModelProvider.notifier).set(composer);

        // The answer being redone is the second slot's, so that model must
        // be asked, in that column.
        await regenerateMessage(container, 'compare these', null);

        check(api.requests).length.equals(2);
        final request = api.requests.last;
        check(request.model).equals('model-2');
        check(request.messageIds).isNotNull().length.equals(1);
        check(request.messageIds!.single.modelId).equals('model-2');
        check(request.messageIds!.single.modelIdx).equals(1);
        final regenerated = container
            .read(chatMessagesProvider)
            .firstWhere((m) => m.id == request.messageIds!.single.messageId);
        check(regenerated.modelSlot).equals(1);
      });
    }

    /// A finished comparison of `model-1` and `model-2`; a Direct model kept
    /// in the server is picked in the chat since, the model list does not
    /// hold it (yet), and [composerOf] says what the composer holds; then the
    /// second answer is regenerated, its failure, if any, kept.
    Future<({_FanOutApi api, Model kept, Object? failure})>
    regeneratedAfterAPickTheListLacks(Model Function(Model kept) composerOf)
    async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final profile = DirectConnectionProfile(
        id: 'kept-profile',
        name: 'Kept in the server',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example.test/v1',
        modelIdPrefix: 'kept',
      );
      final registry = DirectModelRegistry();
      final kept = registry
          .replaceProfileModels(
            profile,
            <DirectRemoteModel>[
              DirectRemoteModel(id: 'provider/model', name: 'Provider model'),
            ],
            source: DirectModelSource.openWebUi,
            openWebUiUrlIndex: 0,
          )
          .single;
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        modelSelectable: true,
        overrides: [
          directModelRegistryProvider.overrideWithValue(registry),
          effectiveDirectConnectionProfilesFutureProvider.overrideWith(
            (ref) async => <DirectConnectionProfile>[profile],
          ),
        ],
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);
      socket.deliver(a, 'chat:completion', {'content': 'A', 'done': true});
      socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});
      final question = container
          .read(chatMessagesProvider)
          .lastWhere((message) => message.role == 'user');
      container
          .read(chatModelPickProvider.notifier)
          .record(chatId: chatId, modelId: kept.id, promptIds: {question.id});
      container.read(selectedModelProvider.notifier).set(composerOf(kept));
      Object? failure;
      try {
        await regenerateMessage(container, 'compare these', null);
      } on Object catch (error) {
        failure = error;
      }
      return (api: api, kept: kept, failure: failure);
    }

    test('a Direct model picked since the turn that the list does not hold '
        'yet is the one in the composer: the column asks it by its wire id',
        () async {
      final (:api, :kept, :failure) = await regeneratedAfterAPickTheListLacks(
        (kept) => kept,
      );
      check(failure).isNull();
      check(api.requests).length.equals(2);
      final request = api.requests.last;
      check(request.model).equals('kept.provider/model');
      check(request.messageIds!.single.modelIdx).equals(1);
    });

    test('a Direct model picked since the turn that neither the list nor the '
        'composer holds is never sent to the server by its direct id',
        () async {
      final (:api, :kept, :failure) = await regeneratedAfterAPickTheListLacks(
        (_) => duplicate,
      );
      check(failure).isNotNull();
      check(api.requests).length.equals(1);
    });

    /// A finished comparison of `model-1` and `model-2`, shown as the phone
    /// shows a stored one (the second column's answer kept among the
    /// first's alternatives, each with [firstFiles] and [secondFiles]), then
    /// Regenerate on the second column's tab, or on the first's when not
    /// [secondTab], with [composer] in the composer: the request that goes
    /// out.
    Future<_FanOutRequest> regenerateSecondColumnTab({
      List<Map<String, dynamic>>? firstFiles,
      List<Map<String, dynamic>>? secondFiles,
      Model? composer = duplicate,
      bool secondTab = true,
    }) async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        modelSelectable: true,
        imageGenerationAvailable: true,
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);
      socket.deliver(a, 'chat:completion', {'content': 'A', 'done': true});
      socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});
      final shown = container.read(chatMessagesProvider);
      final second = shown.singleWhere((m) => m.id == b);
      container.read(chatMessagesProvider.notifier).setMessages([
        for (final message in shown)
          if (message.id == a)
            message.copyWith(
              files: firstFiles,
              versions: [
                ChatMessageVersion(
                  id: b,
                  content: second.content,
                  timestamp: second.timestamp,
                  model: second.model,
                  modelIdx: 1,
                  files: secondFiles,
                ),
              ],
            )
          else if (message.id != b)
            message,
      ]);
      container.read(selectedModelProvider.notifier).set(composer);

      await regenerateHistoricalMessageById(
        container,
        a,
        columnAnswerId: secondTab ? b : null,
      );

      check(api.requests).length.equals(2);
      return api.requests.last;
    }

    test("Regenerate on the second column's tab regenerates that column, "
        'though the first column is the message shown', () async {
      final request = await regenerateSecondColumnTab();
      check(request.model).equals('model-2');
      check(request.messageIds!.single.modelIdx).equals(1);
    });

    test('with no model in the composer, Regenerate on the second column\'s '
        "tab regenerates that column on its own model", () async {
      final second = await regenerateSecondColumnTab(composer: null);
      check(second.model).equals('model-2');
      check(second.messageIds!.single.modelIdx).equals(1);
    });

    test('with no model in the composer, Regenerate on the first column\'s '
        "tab regenerates it on its own model", () async {
      final first = await regenerateSecondColumnTab(
        composer: null,
        secondTab: false,
      );
      check(first.model).equals('model-1');
      check(first.messageIds!.single.modelIdx).equals(0);
    });

    // The composer's image toggle is off in both.
    const image = <String, dynamic>{'type': 'image', 'url': 'generated.png'};

    test("Regenerate on the second column's tab makes an image again when "
        "that column's answer was one", () async {
      final request = await regenerateSecondColumnTab(secondFiles: [image]);
      check(request.imageGeneration).isTrue();
    });

    test("Regenerate on the second column's tab makes no image for the first "
        "column's", () async {
      final request = await regenerateSecondColumnTab(firstFiles: [image]);
      check(request.imageGeneration).isFalse();
    });

    test('once another model is picked, regenerating a compared answer asks '
        'that model, in the answer\'s column', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      const third = Model(id: 'model-3', name: 'Model 3');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other, third],
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);
      socket.deliver(a, 'chat:completion', {'content': 'A', 'done': true});
      socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});

      // The user picks a third model after the comparison was sent: Open
      // WebUI 0.12.5 regenerates with the model picked now.
      await saveChatModelChoice(container, third);
      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-3'],
      ]);
      final row = await db.chatsDao.getChat(chatId);
      check(
        (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['models'],
      ).isA<List>().deepEquals(['model-3']);

      await regenerateMessage(container, 'compare these', null);

      final request = api.requests.last;
      check(request.model).equals('model-3');
      check(request.messageIds!.single.modelIdx).equals(1);
    });

    test('a model picked while a reply streams is stored at once and sent '
        'once the reply ends', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      await replay(container);
      check(container.read(isChatStreamingProvider)).isTrue();

      final saving = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      // A server before 0.12 rewrites the whole chat to merge one key, which
      // could overwrite the streaming reply: nothing is sent yet.
      check(api.savedModels).isEmpty();
      final row = await db.chatsDao.getChat(chatId);
      check(
        (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['models'],
      ).isA<List>().deepEquals(['model-2']);

      for (final h in handles) {
        socket.deliver(h.assistantMessageId, 'chat:completion', {
          'content': 'done',
          'done': true,
        });
      }
      await saving;
      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
    });

    test('of two quick picks the later one is saved', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      const third = Model(id: 'model-3', name: 'Model 3');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other, third],
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      await replay(container);
      final first = saveChatModelChoice(container, other);
      final second = saveChatModelChoice(container, third);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      for (final h in handles) {
        socket.deliver(h.assistantMessageId, 'chat:completion', {
          'content': 'done',
          'done': true,
        });
      }
      await Future.wait([first, second]);

      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-3'],
      ]);
      final row = await db.chatsDao.getChat(chatId);
      check(
        (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['models'],
      ).isA<List>().deepEquals(['model-3']);
    });

    test('a model list is sent only once a push of the chat begun before it '
        'has ended', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      // A push of the whole chat, with the old list, holds the chat.
      final pushing = Completer<void>();
      unawaited(
        container
            .read(chatLocksProvider)
            .runExclusive(chatId, () => pushing.future),
      );

      final saving = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(api.savedModels).isEmpty();

      pushing.complete();
      await saving;
      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
    });

    test('a model list waits while the server runs a task in the chat, '
        'though no reply streams on screen', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      container.read(activeChatIdsProvider.notifier).setActive(chatId);
      check(container.read(isChatStreamingProvider)).isFalse();

      final saving = saveChatModelChoice(container, other);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      check(api.savedModels).isEmpty();

      container.read(activeChatIdsProvider.notifier).setInactive(chatId);
      await saving;
      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
    });

    test('a chat whose reply still runs does not hold up another chat\'s '
        'list', () async {
      final (:api, :socket, :container) = await open();
      container.read(activeChatIdsProvider.notifier).setActive(chatId);
      final queue = container.read(chatModelSaveQueueProvider.notifier);

      final waiting = queue.save(chatId, const ['model-2']);
      unawaited(queue.save('idle-chat', const ['model-3']));
      // The queue looks again within a moment.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([
        'idle-chat',
      ]);

      container.read(activeChatIdsProvider.notifier).setInactive(chatId);
      await waiting;
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([
        'idle-chat',
        chatId,
      ]);
    });

    test('a model list held up by a push is neither stored nor sent once '
        'another sign-in begins', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        trackSignIn: true,
      );
      // A push of the whole chat holds it while the user picks a model.
      final pushing = Completer<void>();
      unawaited(
        container
            .read(chatLocksProvider)
            .runExclusive(chatId, () => pushing.future),
      );
      final saving = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      container.read(_signInEpochProvider.notifier).rotate();
      // What the next account's sync stores for the chat.
      await db.chatsDao.setChatModels(chatId, const ['model-1']);
      pushing.complete();
      await saving;

      check(api.savedModels).isEmpty();
      final row = await db.chatsDao.getChat(chatId);
      check(
        (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['models'],
      ).isA<List>().deepEquals(['model-1']);
    });

    test('a model list held up by a push waits for a reply that started '
        'meanwhile', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      final pushing = Completer<void>();
      unawaited(
        container
            .read(chatLocksProvider)
            .runExclusive(chatId, () => pushing.future),
      );
      final saving = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      // A reply starts in the chat before the push lets go of it.
      container.read(activeChatIdsProvider.notifier).setActive(chatId);
      pushing.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      check(api.savedModels).isEmpty();

      container.read(activeChatIdsProvider.notifier).setInactive(chatId);
      await saving;
      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
    });

    test('a pick from a picker another chat or sign-in came in under is '
        'dropped', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      const third = Model(id: 'model-3', name: 'Model 3');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other, third],
        trackSignIn: true,
        modelSelectable: true,
      );
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      // A picker for the chat open now applies its pick and saves it.
      check(
        applyChatModelPick(
          container,
          other,
          target: captureChatModelPickTarget(container),
        ),
      ).isTrue();
      await settle();
      check(container.read(selectedModelProvider)?.id).equals('model-2');
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([chatId]);

      // A notification opens another chat while the picker is up.
      final opened = captureChatModelPickTarget(container);
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('other-chat', [
              _user('other-u', 'hello'),
            ], ChatStorageKind.openWebUi),
          );
      check(applyChatModelPick(container, third, target: opened)).isFalse();
      await settle();
      check(container.read(selectedModelProvider)?.id).equals('model-2');
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([chatId]);

      // Another sign-in begins while the picker is up.
      final signedIn = captureChatModelPickTarget(container);
      container.read(_signInEpochProvider.notifier).rotate();
      check(applyChatModelPick(container, third, target: signedIn)).isFalse();
      await settle();
      check(container.read(selectedModelProvider)?.id).equals('model-2');
      check(api.savedModels).length.equals(1);
    });

    test('a pick in a chat with a known owner is not saved before this '
        'account is known', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      check(container.read(currentUserProvider2)).isNull();
      final active = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(active.copyWith(userId: 'someone-else'));

      await saveChatModelChoice(container, other);

      check(api.savedModels).isEmpty();
      check(container.read(chatModelPickProvider)).isNull();
    });

    test('a model list the server never takes stops holding over its list',
        () async {
      final waits = ChatModelSaveQueue.modelSaveRetryWaits;
      ChatModelSaveQueue.modelSaveRetryWaits = const [
        Duration.zero,
        Duration.zero,
      ];
      addTearDown(() => ChatModelSaveQueue.modelSaveRetryWaits = waits);
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        engine: _FailingPullEngine.new,
      );
      api.failModelSaves = 3;
      final engine = container.read(syncEngineProvider.notifier)
          as _FailingPullEngine;
      final pullsBefore = engine.pulls;

      await saveChatModelChoice(container, other);

      check(api.savedModels).length.equals(3);
      // Given up: a change made elsewhere shows again, and the server's copy
      // is read, as a pull would skip a chat the server has not changed.
      check(db.chatsDao.hasUnconfirmedModelList(chatId)).isFalse();
      check(engine.pulls).equals(pullsBefore + 1);
      // That read got the chat: it is not read again.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(engine.pulls).equals(pullsBefore + 1);
    });

    test('a chat whose read fails after its model save is given up is read '
        'again, until a read succeeds', () async {
      final waits = ChatModelSaveQueue.modelSaveRetryWaits;
      ChatModelSaveQueue.modelSaveRetryWaits = const [
        Duration.zero,
        Duration.zero,
      ];
      addTearDown(() => ChatModelSaveQueue.modelSaveRetryWaits = waits);
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        engine: _FailingPullEngine.new,
      );
      api.failModelSaves = 3;
      final engine =
          container.read(syncEngineProvider.notifier) as _FailingPullEngine;
      final pullsBefore = engine.pulls;
      engine.failPulls = 1;

      await saveChatModelChoice(container, other);

      // The first read fails; the next one succeeds, and no more are made.
      // Each read again waits a timer turn; more turns pass than it needs.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(engine.pulls).equals(pullsBefore + 2);
    });

    test('a chat read for nothing after its model save is given up is read '
        'again', () async {
      final waits = ChatModelSaveQueue.modelSaveRetryWaits;
      ChatModelSaveQueue.modelSaveRetryWaits = const [
        Duration.zero,
        Duration.zero,
      ];
      addTearDown(() => ChatModelSaveQueue.modelSaveRetryWaits = waits);
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        engine: _FailingPullEngine.new,
      );
      api.failModelSaves = 3;
      final engine =
          container.read(syncEngineProvider.notifier) as _FailingPullEngine;
      final pullsBefore = engine.pulls;
      engine.emptyPulls = 1;

      await saveChatModelChoice(container, other);

      // The engine was not ready for the first read; the next gets the chat.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(engine.pulls).equals(pullsBefore + 2);
    });

    test('a chat whose reads keep failing after its model save is given up '
        'is read only as often as a save is sent', () async {
      final waits = ChatModelSaveQueue.modelSaveRetryWaits;
      ChatModelSaveQueue.modelSaveRetryWaits = const [
        Duration.zero,
        Duration.zero,
      ];
      addTearDown(() => ChatModelSaveQueue.modelSaveRetryWaits = waits);
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        engine: _FailingPullEngine.new,
      );
      api.failModelSaves = 3;
      final engine =
          container.read(syncEngineProvider.notifier) as _FailingPullEngine;
      final pullsBefore = engine.pulls;
      engine.failPulls = 99;

      await saveChatModelChoice(container, other);

      // Each read again waits a timer turn; more turns pass than it needs.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(engine.pulls).equals(pullsBefore + 3);
    });

    test('a model list the server did not take is sent again', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      api.failModelSaves = 1;
      final engine = container.read(syncEngineProvider.notifier)
          as _QuietSyncEngine;
      final pullsBefore = engine.pulls;

      await saveChatModelChoice(container, other);

      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
        ['model-2'],
      ]);
      // The server has it now: copies it sends from here on are taken, and
      // nothing needs reading again.
      check(db.chatsDao.hasUnconfirmedModelList(chatId)).isFalse();
      check(engine.pulls).equals(pullsBefore);
    });

    test('a chat listed as running a task the server no longer runs does not '
        'hold its model list back', () async {
      final saved = ChatModelSaveQueue.listedTaskCheckAfter;
      ChatModelSaveQueue.listedTaskCheckAfter = Duration.zero;
      addTearDown(() => ChatModelSaveQueue.listedTaskCheckAfter = saved);
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      // A listing an event missed left behind; the server runs nothing.
      container.read(activeChatIdsProvider.notifier).setActive(chatId);
      api.activeTaskIds = const [];

      await saveChatModelChoice(
        container,
        other,
      ).timeout(const Duration(seconds: 5));

      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
      // The listing stays: in a shared chat it may be another person's task,
      // which the server's list for this account leaves out.
      check(container.read(activeChatIdsProvider)).contains(chatId);
    });

    test('a slow task lookup for a listed chat holds up neither another '
        'chat\'s list nor a second lookup', () async {
      final saved = ChatModelSaveQueue.listedTaskCheckAfter;
      ChatModelSaveQueue.listedTaskCheckAfter = Duration.zero;
      addTearDown(() => ChatModelSaveQueue.listedTaskCheckAfter = saved);
      final (:api, :socket, :container) = await open();
      container.read(activeChatIdsProvider.notifier).setActive(chatId);
      final lookup = Completer<List<String>>();
      api.holdTaskList = lookup;
      final queue = container.read(chatModelSaveQueueProvider.notifier);

      final waiting = queue.save(chatId, const ['model-2']);
      await api.taskListEntered.future.timeout(const Duration(seconds: 5));
      final asked = api.taskListRequests;
      unawaited(queue.save('idle-chat', const ['model-3']));
      // The queue looks again within a moment, while the lookup still waits.
      await Future<void>.delayed(const Duration(milliseconds: 600));
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([
        'idle-chat',
      ]);
      check(api.taskListRequests).equals(asked);

      // The server runs no task of this account's in the listed chat.
      lookup.complete(const []);
      await waiting.timeout(const Duration(seconds: 5));
      check(api.savedModels.map((saved) => saved.$1)).deepEquals([
        'idle-chat',
        chatId,
      ]);
    });

    test('a model pick is forgotten when another sign-in begins', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        trackSignIn: true,
      );
      await saveChatModelChoice(container, other);
      check(container.read(chatModelPickProvider)).isNotNull();

      container.read(_signInEpochProvider.notifier).rotate();

      check(container.read(chatModelPickProvider)).isNull();
    });

    test('a model list answered after another sign-in is not stored for '
        'it', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
        trackSignIn: true,
      );
      api.holdModelSave = Completer<void>();
      final saving = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(api.savedModels).length.equals(1);

      container.read(_signInEpochProvider.notifier).rotate();
      // What the next account's sync stores for the chat.
      await db.chatsDao.setChatModels(chatId, const ['model-1']);
      api.holdModelSave!.complete();
      await saving;

      final row = await db.chatsDao.getChat(chatId);
      check(
        (jsonDecode(row!.rawExtra) as Map<String, dynamic>)['models'],
      ).isA<List>().deepEquals(['model-1']);
    });

    test('a model list still waiting when another sign-in begins is not '
        'sent', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      const third = Model(id: 'model-3', name: 'Model 3');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other, third],
        trackSignIn: true,
      );
      api.holdModelSave = Completer<void>();
      final first = saveChatModelChoice(container, other);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      // Another pick waits for the first save to be answered.
      final second = saveChatModelChoice(container, third);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      container.read(_signInEpochProvider.notifier).rotate();
      api.holdModelSave!.complete();
      await Future.wait([first, second]);

      check(api.savedModels.map((saved) => saved.$2)).deepEquals([
        ['model-2'],
      ]);
    });

    test('a model picked before a comparison was sent leaves its answers '
        'their own models', () async {
      const other = Model(id: 'model-2', name: 'Model 2');
      final (:api, :socket, :container) = await open(
        available: const [duplicate, other],
      );
      container
          .read(chatModelPickProvider.notifier)
          .record(
            chatId: chatId,
            modelId: duplicate.id,
            promptIds: const {'u0'},
          );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, other],
      );
      final [a, b] = [for (final h in handles) h.assistantMessageId];
      await replay(container);
      socket.deliver(a, 'chat:completion', {'content': 'A', 'done': true});
      socket.deliver(b, 'chat:completion', {'content': 'B', 'done': true});

      await regenerateMessage(container, 'compare these', null);

      check(api.requests.last.model).equals('model-2');
    });

    test('a model the server does not list is refused before anything is '
        'written', () async {
      final (:api, :socket, :container) = await open();
      await check(
        durableCompareSend(
          container,
          'compare',
          null,
          models: const [duplicate, Model(id: 'ghost', name: 'Ghost')],
        ),
      ).throws<ComparisonAdmissionException>(
        (it) => it
            .has((e) => e.reason, 'reason')
            .equals(ComparisonAdmissionFailure.modelUnavailable),
      );
      check(await db.outboxDao.pendingForChat(chatId)).isEmpty();
    });

    /// A new draft showing 'original-project' whose account settings have not
    /// been answered yet: the window in which it can move on before it is
    /// admitted. Nothing has been sent when this returns.
    Future<({_FanOutApi api, ProviderContainer container})>
    projectDraftAwaitingSettings({bool trackSignIn = false}) async {
      final api = _FanOutApi()..holdSettings = Completer<void>();
      final container = _container(
        db: db,
        active: null,
        messages: const <ChatMessage>[],
        api: api,
        syncEngine: _QuietSyncEngine(db, api),
        extraOverrides: [
          isOnlineProvider.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'me',
              username: 'Me',
              email: 'me@example.com',
              role: 'user',
            ),
          ),
          modelsProvider.overrideWith(() => _ListedModels(const [duplicate])),
          if (trackSignIn)
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_signInEpochProvider),
            ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsProvider.future);
      container.read(pendingFolderIdProvider.notifier).set('original-project');
      return (api: api, container: container);
    }

    group('a project draft whose admission waits on the account settings', () {
      Future<
        ({
          _FanOutApi api,
          ProviderContainer container,
          Future<List<ChatSendPlaceholderHandle>> admitted,
          List<String> navigated,
        })
      >
      begin({bool trackSignIn = false}) async {
        final (:api, :container) = await projectDraftAwaitingSettings(
          trackSignIn: trackSignIn,
        );
        final navigated = <String>[];
        final admitted = durableCompareSend(
          container,
          'Original project draft',
          null,
          models: const [duplicate, duplicate],
          onCommitted: () => navigated.add('chat'),
        );
        await api.settingsEntered.future.timeout(const Duration(seconds: 10));
        // Nothing is written, and nobody is sent anywhere, while it waits.
        check(await db.chatsDao.watchChatList().first).isEmpty();
        check(navigated).isEmpty();
        return (
          api: api,
          container: container,
          admitted: admitted,
          navigated: navigated,
        );
      }

      /// The one turn the original draft admitted: one chat in its project, one
      /// user row, one answer per model and one completion op.
      Future<void> expectOriginalTurnAdmittedOnce() async {
        final chats = await db.chatsDao.watchChatList().first;
        check(chats).length.equals(1);
        check(chats.single.folderId).equals('original-project');
        final rows = await db.messagesDao.getForChat(chats.single.id);
        check(rows.where((row) => row.role == 'user')).length.equals(1);
        check(rows.where((row) => row.role == 'assistant')).length.equals(2);
        final ops = await db.outboxDao.pendingForChat(chats.single.id);
        check(
          ops.where((op) => op.kind == 'requestCompletion'),
        ).length.equals(1);
      }

      test('an unchanged draft is admitted in its project and opens the chat '
          'exactly once', () async {
        final (:api, :container, :admitted, :navigated) = await begin();

        api.holdSettings!.complete();
        final handles = await admitted;

        check(handles).length.equals(2);
        await expectOriginalTurnAdmittedOnce();
        check(navigated).deepEquals(['chat']);
        final active = container.read(activeConversationProvider)!;
        check(active.folderId).equals('original-project');
        check(container.read(pendingFolderIdProvider)).isNull();
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals([
          handles.first.userMessageId!,
          for (final handle in handles) handle.assistantMessageId,
        ]);
      });

      test('a draft that moved to another project keeps the project that '
          'admitted the turn and is left alone', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        // What the folder page does when another project starts a draft.
        container.read(pendingFolderIdProvider.notifier).set('new-project');
        container.read(chatMessagesProvider.notifier).setMessages([
          _user('newer', 'A newer draft'),
        ]);

        api.holdSettings!.complete();
        final handles = await admitted;

        check(handles).length.equals(2);
        await expectOriginalTurnAdmittedOnce();
        check(navigated).isEmpty();
        check(container.read(pendingFolderIdProvider)).equals('new-project');
        check(container.read(activeConversationProvider)).isNull();
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals(['newer']);
      });

      test('a draft that only changed project does not keep the rows of a '
          'turn that went elsewhere', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        container.read(pendingFolderIdProvider.notifier).set('new-project');

        api.holdSettings!.complete();
        await admitted;

        await expectOriginalTurnAdmittedOnce();
        check(navigated).isEmpty();
        check(container.read(pendingFolderIdProvider)).equals('new-project');
        check(container.read(activeConversationProvider)).isNull();
        check(container.read(chatMessagesProvider)).isEmpty();
      });

      test('a newer draft in the same project is not given the old rows or '
          'cleared', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        container.read(chatMessagesProvider.notifier).setMessages([
          _user('newer', 'A newer draft'),
        ]);

        api.holdSettings!.complete();
        await admitted;

        await expectOriginalTurnAdmittedOnce();
        check(navigated).isEmpty();
        check(
          container.read(pendingFolderIdProvider),
        ).equals('original-project');
        check(container.read(activeConversationProvider)).isNull();
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals(['newer']);
      });

      test('a chat opened meanwhile stays on screen and is not navigated '
          'away from', () async {
        final (:api, :container, :admitted, :navigated) = await begin();
        final opened = [_user('b0', 'Another chat')];
        container
            .read(activeConversationProvider.notifier)
            .set(_conversation('chat-b', opened, ChatStorageKind.openWebUi));
        container.read(chatMessagesProvider.notifier).setMessages(opened);

        api.holdSettings!.complete();
        await admitted;

        await expectOriginalTurnAdmittedOnce();
        check(navigated).isEmpty();
        check(container.read(activeConversationProvider)!.id).equals('chat-b');
        check(
          container.read(chatMessagesProvider).map((m) => m.id),
        ).deepEquals(['b0']);
        check(
          container.read(pendingFolderIdProvider),
        ).equals('original-project');
      });

      test('a new sign-in meanwhile keeps the turn in the account that sent '
          'it and presents nothing to the next one', () async {
        final (:api, :container, :admitted, :navigated) = await begin(
          trackSignIn: true,
        );
        container.read(_signInEpochProvider.notifier).rotate();

        api.holdSettings!.complete();
        await admitted;

        await expectOriginalTurnAdmittedOnce();
        check(navigated).isEmpty();
        check(container.read(activeConversationProvider)).isNull();
        check(
          container.read(pendingFolderIdProvider),
        ).equals('original-project');
        check(container.read(chatMessagesProvider)).isEmpty();
      });
    });

    test('a project draft whose attached files are still being prepared is '
        'admitted from its own empty start, not from a chat opened meanwhile',
        () async {
      final (:api, :container) = await projectDraftAwaitingSettings();
      api.holdSettings!.complete();
      api.holdFileInfo = Completer<void>();
      final navigated = <String>[];
      final admitted = durableCompareSend(
        container,
        'Original project draft',
        ['file-1'],
        models: const [duplicate, duplicate],
        onCommitted: () => navigated.add('chat'),
      );
      await api.fileInfoEntered.future.timeout(const Duration(seconds: 10));
      final opened = [_user('b0', 'Another chat')];
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('chat-b', opened, ChatStorageKind.openWebUi));
      container.read(chatMessagesProvider.notifier).setMessages(opened);

      api.holdFileInfo!.complete();
      await admitted;

      check(container.read(activeConversationProvider)!.id).equals('chat-b');
      check(
        container.read(chatMessagesProvider).map((m) => m.id),
      ).deepEquals(['b0']);
      check(navigated).isEmpty();
      check(container.read(pendingFolderIdProvider)).equals('original-project');
      // The turn is the first of a new chat in its project: it replies to
      // nothing, not to the last message of the chat that was opened.
      final chats = await db.chatsDao.watchChatList().first;
      check(chats).length.equals(1);
      check(chats.single.folderId).equals('original-project');
      final rows = await db.messagesDao.getForChat(chats.single.id);
      final user = rows.singleWhere((row) => row.role == 'user');
      check(user.parentId).isNull();
      check(rows.where((row) => row.role == 'assistant')).length.equals(2);
      check(
        (await db.outboxDao.pendingForChat(chats.single.id)).where(
          (op) => op.kind == 'requestCompletion',
        ),
      ).length.equals(1);
    });

    group('an ordinary send whose admission waits on the account settings', () {
      Future<
        ({
          _FanOutApi api,
          ProviderContainer container,
          Future<void> admitted,
          List<ChatSendAdmissionReceipt> receipts,
        })
      >
      begin({
        bool trackSignIn = false,
        String? folderOverride,
        bool withContext = false,
      }) async {
        final (:api, :container) = await projectDraftAwaitingSettings(
          trackSignIn: trackSignIn,
        );
        // Context the composer already holds when the send begins.
        if (withContext) {
          container
              .read(contextAttachmentsProvider.notifier)
              .addWeb(
                displayName: 'Page',
                content: 'page text',
                url: 'https://example.com',
              );
        }
        final receipts = <ChatSendAdmissionReceipt>[];
        final admitted = durableSend(
          container,
          'Original project draft',
          null,
          pendingFolderIdOverride: folderOverride,
          onAdmissionCommitted: receipts.add,
        );
        await api.settingsEntered.future.timeout(const Duration(seconds: 10));
        // Nothing is written, and nothing is certified, while it waits.
        check(await db.chatsDao.watchChatList().first).isEmpty();
        check(receipts).isEmpty();
        return (
          api: api,
          container: container,
          admitted: admitted,
          receipts: receipts,
        );
      }

      /// The one turn the draft admitted in [folder]: one chat, one user row,
      /// one answer and one completion op, certified by exactly one receipt.
      Future<void> expectTurnAdmittedOnce(
        List<ChatSendAdmissionReceipt> receipts, {
        String folder = 'original-project',
      }) async {
        final chats = await db.chatsDao.watchChatList().first;
        check(chats).length.equals(1);
        check(chats.single.folderId).equals(folder);
        final rows = await db.messagesDao.getForChat(chats.single.id);
        check(rows.where((row) => row.role == 'user')).length.equals(1);
        check(rows.where((row) => row.role == 'assistant')).length.equals(1);
        final ops = await db.outboxDao.pendingForChat(chats.single.id);
        check(ops.where((op) => op.kind == 'requestCompletion')).length
            .equals(1);
        check(receipts).length.equals(1);
        check(receipts.single.chatId).equals(chats.single.id);
        check(receipts.single.userMessageId)
            .equals(rows.singleWhere((row) => row.role == 'user').id);
      }

      test('an unchanged draft is admitted in its project and takes over '
          'the screen', () async {
        final (:api, :container, :admitted, :receipts) = await begin(
          withContext: true,
        );

        api.holdSettings!.complete();
        await admitted;

        await expectTurnAdmittedOnce(receipts);
        // The context went into the turn, so the composer no longer carries it.
        check(container.read(contextAttachmentsProvider)).isEmpty();
        final active = container.read(activeConversationProvider)!;
        check(active.id).equals(receipts.single.chatId);
        check(active.folderId).equals('original-project');
        check(container.read(pendingFolderIdProvider)).isNull();
        check(container.read(chatMessagesProvider).map((m) => m.id)).deepEquals(
          [receipts.single.userMessageId, receipts.single.assistantMessageId],
        );
      });

      // What the draft on screen turned into while the admission waited, and
      // what must be left exactly as that draft has it.
      final moved =
          <
            ({
              String name,
              bool trackSignIn,
              void Function(ProviderContainer) change,
              String? pending,
              String? activeId,
              List<String> shown,
            })
          >[
            (
              name:
                  'a draft that moved to another project with its own messages',
              trackSignIn: false,
              change: (container) {
                container
                    .read(pendingFolderIdProvider.notifier)
                    .set('new-project');
                container.read(chatMessagesProvider.notifier).setMessages([
                  _user('newer', 'A newer draft'),
                ]);
              },
              pending: 'new-project',
              activeId: null,
              shown: ['newer'],
            ),
            (
              name: 'a draft that only changed project',
              trackSignIn: false,
              change: (container) => container
                  .read(pendingFolderIdProvider.notifier)
                  .set('new-project'),
              pending: 'new-project',
              activeId: null,
              shown: [],
            ),
            (
              name: 'a newer draft in the same project',
              trackSignIn: false,
              change: (container) => container
                  .read(chatMessagesProvider.notifier)
                  .setMessages([_user('newer', 'A newer draft')]),
              pending: 'original-project',
              activeId: null,
              shown: ['newer'],
            ),
            (
              name: 'a chat opened meanwhile',
              trackSignIn: false,
              change: (container) {
                final opened = [_user('b0', 'Another chat')];
                container
                    .read(activeConversationProvider.notifier)
                    .set(
                      _conversation(
                        'chat-b',
                        opened,
                        ChatStorageKind.openWebUi,
                      ),
                    );
                container
                    .read(chatMessagesProvider.notifier)
                    .setMessages(opened);
              },
              pending: 'original-project',
              activeId: 'chat-b',
              shown: ['b0'],
            ),
            (
              name: 'a new sign-in meanwhile',
              trackSignIn: true,
              change: (container) =>
                  container.read(_signInEpochProvider.notifier).rotate(),
              pending: 'original-project',
              activeId: null,
              shown: [],
            ),
          ];

      for (final scenario in moved) {
        test('${scenario.name} keeps the project that admitted the turn, is '
            'left alone, and the receipt still certifies the turn', () async {
          final (:api, :container, :admitted, :receipts) = await begin(
            trackSignIn: scenario.trackSignIn,
          );
          scenario.change(container);

          api.holdSettings!.complete();
          await admitted;

          await expectTurnAdmittedOnce(receipts);
          check(container.read(pendingFolderIdProvider))
              .equals(scenario.pending);
          check(container.read(activeConversationProvider)?.id)
              .equals(scenario.activeId);
          check(container.read(chatMessagesProvider).map((m) => m.id))
              .deepEquals(scenario.shown);
        });
      }

      test('a turn leaves the context of the draft shown by then', () async {
        final (:api, :container, :admitted, :receipts) = await begin(
          withContext: true,
        );
        container.read(pendingFolderIdProvider.notifier).set('new-project');
        final box = container.read(contextAttachmentsProvider.notifier)
          ..addNote(noteId: 'kept', displayName: 'Kept');

        api.holdSettings!.complete();
        await admitted;

        await expectTurnAdmittedOnce(receipts);
        check(box.everywhere.map((item) => item.id)).deepEquals(['kept']);
      });

      test('an explicit project is the one the turn is stored in, and an '
          'unchanged draft still takes over the screen', () async {
        final (:api, :container, :admitted, :receipts) = await begin(
          folderOverride: 'folder-page-project',
        );

        api.holdSettings!.complete();
        await admitted;

        await expectTurnAdmittedOnce(receipts, folder: 'folder-page-project');
        check(container.read(activeConversationProvider)!.folderId)
            .equals('folder-page-project');
        check(container.read(pendingFolderIdProvider)).isNull();
      });

      test('an explicit project keeps its turn when the visible draft moved '
          'to another project', () async {
        final (:api, :container, :admitted, :receipts) = await begin(
          folderOverride: 'folder-page-project',
        );
        container.read(pendingFolderIdProvider.notifier).set('new-project');

        api.holdSettings!.complete();
        await admitted;

        await expectTurnAdmittedOnce(receipts, folder: 'folder-page-project');
        check(container.read(pendingFolderIdProvider)).equals('new-project');
        check(container.read(activeConversationProvider)).isNull();
        check(container.read(chatMessagesProvider)).isEmpty();
      });
    });
  });

  group('a comparison started from a draft stays live once its chat exists', () {
    const duplicate = Model(id: 'model-1', name: 'Model 1', isMultimodal: true);

    /// The whole stack a new comparison crosses: the real sync engine creates the
    /// chat on a server double and remaps its id, the real notifiers watch the
    /// rows, and the real runner sends the group. Only the server's answers are
    /// held back.
    Future<
      ({
        _FanOutApi api,
        _GroupSocket socket,
        FakeSyncApiClient client,
        ProviderContainer container,
      })
    >
    openDraft({bool rotatableSignIn = false, User? account}) async {
      final server = FakeOpenWebUiServer();
      final client = FakeSyncApiClient(server);
      final api = _FanOutApi();
      final socket = _GroupSocket(chatId: 'unassigned');
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          apiServiceProvider.overrideWithValue(api),
          selectedModelProvider.overrideWithValue(duplicate),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(socket),
          temporaryChatEnabledProvider.overrideWith(_FalseTemporaryChat.new),
          webSearchEnabledProvider.overrideWith(_FalseWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(_FalseImageGeneration.new),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
          selectedFilterIdsProvider.overrideWithValue(const <String>[]),
          selectedTerminalIdProvider.overrideWithValue(null),
          modelsProvider.overrideWith(() => _ListedModels(const [duplicate])),
          syncApiClientProvider.overrideWith((ref) => client),
          isAuthenticatedProvider2.overrideWith((ref) => true),
          ..._signedInAs(account ?? FakeOpenWebUiServer.user),
          if (rotatableSignIn)
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_signInEpochProvider),
            ),
          requestCompletionRunnerProvider.overrideWith(
            (ref) => ChatRequestCompletionRunner(
              ref,
              recoveryAttempts: 2,
              recoveryDelay: Duration.zero,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(isOwnChatStreamingProvider, (_, _) {}); // As the app.
      await (container.read(modelsProvider.future), pumpEventQueue()).wait;
      container.read(remapRouteSyncProvider);
      return (api: api, socket: socket, client: client, container: container);
    }

    /// Waits for work that settles on its own through the event loop.
    Future<void> until(bool Function() condition) async {
      for (var i = 0; i < 200 && !condition(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      check(condition()).isTrue();
    }

    /// A draft compared across two runs of one model, sent, created and
    /// remapped: both answers are running on the server and nothing has arrived.
    Future<
      ({
        _FanOutApi api,
        _GroupSocket socket,
        FakeSyncApiClient client,
        ProviderContainer container,
        String serverId,
        String a,
        String b,
      })
    >
    startComparison({User? account, bool rotatableSignIn = false}) async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: account,
        rotatableSignIn: rotatableSignIn,
      );
      final handles = await durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      final serverId = container.read(activeConversationProvider)!.id;
      socket.chatId = serverId;
      // Both answers run as tasks on the server the sync client reads, until
      // a stop the server takes ends them.
      client.server
        ..runTask(serverId, 'task-0')
        ..runTask(serverId, 'task-1');
      api
        ..onChatStopped = client.server.stopTasksByChat
        ..onTaskStopped = (task) => client.server.endTask(serverId, task);
      return (
        api: api,
        socket: socket,
        client: client,
        container: container,
        serverId: serverId,
        a: handles.first.assistantMessageId,
        b: handles.last.assistantMessageId,
      );
    }

    ChatMessage answer(ProviderContainer container, String id) => container
        .read(chatMessagesProvider)
        .firstWhere((message) => message.id == id);

    Future<List<MessageRow>> userTurns(String chatId) async =>
        (await db.messagesDao.getForChat(
          chatId,
        )).where((row) => row.role == 'user').toList();

    Future<Map<String, dynamic>> storedAnswer(String chatId, String id) async =>
        jsonDecode((await db.messagesDao.getMessage(chatId, id))!.payload)
            as Map<String, dynamic>;

    /// What a stopped answer must be in the store whatever turn follows it: the
    /// answer the user saw, finished, in its own column under the same user
    /// turn. The server keeps a stopped answer as its last running checkpoint,
    /// so nothing but this write ever marks it done.
    Future<void> expectStoppedAnswer(
      String chatId, {
      required String id,
      required String content,
      required int slot,
      required String taskId,
    }) async {
      final row = (await db.messagesDao.getMessage(chatId, id))!;
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      check(payload['done']).equals(true);
      check(payload['isStreaming']).not((it) => it.equals(true));
      check(payload['error']).isNull();
      check(payload['content']).equals(content);
      check(payload['modelIdx']).equals(slot);
      final question = (await userTurns(chatId))
          .singleWhere((turn) => turn.parentId == null);
      check(row.parentId).equals(question.id);
      // What the server kept of the answer is kept with it.
      final metadata = payload['metadata'] as Map<String, dynamic>;
      check(metadata['completionSubmitted']).equals(true);
      check(metadata['taskId']).equals(taskId);
    }

    /// The comparison's answers as a reopen reads them from the stored rows:
    /// the one on the branch, and the others as its versions.
    Future<({ChatMessage shown, Map<String, String> contents})> reopened(
      String chatId,
      Set<String> ids,
    ) async {
      final conversation = assembleConversation(
        (await db.chatsDao.getChat(chatId))!,
        await db.messagesDao.getForChat(chatId),
      );
      final shown = conversation.messages.firstWhere(
        (message) => ids.contains(message.id),
      );
      return (
        shown: shown,
        contents: {
          shown.id: shown.content,
          for (final version in shown.versions) version.id: version.content,
        },
      );
    }

    /// The database itself refuses to store either answer as finished, until
    /// the returned function lifts that.
    Future<Future<void> Function()> rejectStoppedAnswers(
      String a,
      String b,
    ) async {
      await db.customStatement('''
        CREATE TEMP TRIGGER stopped_answer_store_rejected
        BEFORE UPDATE OF payload ON messages
        WHEN NEW.id IN ('$a', '$b')
          AND json_extract(NEW.payload, '\$.done') = 1
        BEGIN SELECT RAISE(ABORT, 'stopped answer rejected'); END
      ''');
      Future<void> lift() => db.customStatement(
        'DROP TRIGGER IF EXISTS stopped_answer_store_rejected',
      );
      addTearDown(lift);
      return lift;
    }

    test('both answers keep running once the chat is created and remapped, '
        'each bound to its own task, and a queue waits for the last', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison(account: _admin);

      // One real create and one fanout request, under a new server id.
      check(client.createChatCalls).equals(1);
      check(api.requests).length.equals(1);
      check(serverId.startsWith('local:')).isFalse();

      // Neither answer was settled while the server still runs its task: each
      // is still its own message, in its own column, bound to its own task.
      check(
        container
            .read(chatMessagesProvider)
            .where((message) => message.role == 'assistant')
            .map((message) => message.id),
      ).deepEquals([a, b]);
      check(answer(container, a).modelSlot).equals(0);
      check(answer(container, b).modelSlot).equals(1);
      check(answer(container, a).metadata?['taskId']).equals('task-0');
      check(answer(container, b).metadata?['taskId']).equals('task-1');
      for (final id in [a, b]) {
        check(answer(container, id).isStreaming).isTrue();
        check(answer(container, id).error).isNull();
        final payload =
            jsonDecode((await db.messagesDao.getMessage(serverId, id))!.payload)
                as Map<String, dynamic>;
        check(payload['error']).isNull();
        check(payload['done']).not((it) => it.equals(true));
      }

      // Events reach only their own answer.
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      check(answer(container, a).content).equals('A so far');
      check(answer(container, b).content).equals('B so far');

      // Drafts wait behind the whole comparison, not behind its first answer.
      final queue = container.read(chatDraftQueueProvider.notifier);
      check(queue.enqueue('first')).isNotNull();
      check(queue.enqueue('second')).isNotNull();

      // Stopping one answer stops its task alone and leaves its sibling live.
      await container.read(stopComparisonAnswerProvider)(a);
      check(api.stoppedTasks).deepEquals(['task-0']);
      check(answer(container, a).isStreaming).isFalse();
      check(answer(container, a).content).equals('A so far');
      check(answer(container, b).isStreaming).isTrue();
      await Future<void>.delayed(Duration.zero);
      check(container.read(chatDraftQueueProvider).single.drafts).length
          .equals(2);
      check(api.requests).length.equals(1);

      // The last answer ends the turn, and the drafts go out once, together.
      socket.deliver(b, 'chat:completion', {'content': 'B final', 'done': true});
      await until(() => api.requests.length == 2);
      await until(() => container.read(chatDraftQueueProvider).isEmpty);
      check((await userTurns(serverId)).map((row) => row.content)).deepEquals([
        'compare these',
        'first\n\nsecond',
      ]);
      await Future<void>.delayed(Duration.zero);
      check(api.requests).length.equals(2);

      // The comparison itself was never sent again.
      check(client.createChatCalls).equals(1);
      socket.deliver(
        api.requests.last.responseMessageId!,
        'chat:completion',
        {'content': 'next', 'done': true},
      );
    });

    test('stopping the whole turn stops every task and releases the queue '
        'once', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      final queue = container.read(chatDraftQueueProvider.notifier);
      check(queue.enqueue('first')).isNotNull();
      check(queue.enqueue('second')).isNotNull();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});

      container.read(stopGenerationProvider)();
      await until(() => api.requests.length == 2);
      await until(() => container.read(chatDraftQueueProvider).isEmpty);

      // One chat-wide stop covers the task of each answer, whichever is running.
      check(api.stoppedChats.toSet()).deepEquals({serverId});
      check(answer(container, a).content).equals('A so far');
      for (final id in [a, b]) {
        check(answer(container, id).isStreaming).isFalse();
      }
      check((await userTurns(serverId)).map((row) => row.content)).deepEquals([
        'compare these',
        'first\n\nsecond',
      ]);
      await Future<void>.delayed(Duration.zero);
      check(api.requests).length.equals(2);
      socket.deliver(
        api.requests.last.responseMessageId!,
        'chat:completion',
        {'content': 'next', 'done': true},
      );
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content == 'next'),
      );
      await Future<void>.delayed(Duration.zero);

      // Both answers are stored as finished with the text they had, although
      // the next turn has since moved the transcript on: neither is left for a
      // pull or a reopen to read as the running checkpoint the server kept.
      final bText = answer(container, b).content;
      await expectStoppedAnswer(
        serverId,
        id: a,
        content: 'A so far',
        slot: 0,
        taskId: 'task-0',
      );
      await expectStoppedAnswer(
        serverId,
        id: b,
        content: bText,
        slot: 1,
        taskId: 'task-1',
      );
      final group = await reopened(serverId, {a, b});
      check(group.shown.isStreaming).isFalse();
      check(group.shown.metadata?[kMessageUnfinishedAnswersMetadataKey])
          .isNull();
      check(group.contents).deepEquals({a: 'A so far', b: bText});
    });

    // The same Send now, once with the store taking the stopped answers and once
    // with it rejecting them: the server's tasks are stopped either way, and
    // only a stop whose answers are stored goes on to admit the chosen draft.
    for (final storeRejects in [false, true]) {
        test(
          storeRejects
              ? 'Send now does not admit when the stopped answers cannot be '
                    'stored, and keeps both drafts'
              : 'Send now stops a comparison, stores its answers as finished, '
                    'and admits only the chosen draft once they are stored',
          () async {
            final (:api, :socket, :client, :container, :serverId, :a, :b) =
                await startComparison();
            final queue = container.read(chatDraftQueueProvider.notifier);
            queue.enqueue('first');
            final second = queue.enqueue('second')!;
            socket.deliver(a, 'chat:completion', {'content': 'A so far'});
            socket.deliver(b, 'chat:completion', {'content': 'B so far'});
            if (storeRejects) await rejectStoppedAnswers(a, b);

            // Another writer holds the chat, so the stopped answers cannot be
            // stored yet: nothing may be admitted, and neither answer is finished.
            final writer = Completer<void>();
            unawaited(
              container
                  .read(chatLocksProvider)
                  .runExclusive(serverId, () => writer.future),
            );
            final sending = queue.sendNow(second.id);
            await until(() => api.stoppedChats.isNotEmpty);
            await Future<void>.delayed(const Duration(milliseconds: 20));
            check(api.requests).length.equals(1);
            check(container.read(chatDraftQueueProvider).single.drafts).length
                .equals(2);
            for (final id in [a, b]) {
              check((await storedAnswer(serverId, id))['done']).not(
                (it) => it.equals(true),
              );
            }

            writer.complete();
            if (storeRejects) {
              check(await sending).equals(ChatDraftSendNowOutcome.stopFailed);
              await Future<void>.delayed(const Duration(milliseconds: 50));
              // Nothing was admitted and both drafts wait for a retry.
              check(api.requests).length.equals(1);
              check(
                (await userTurns(serverId)).map((row) => row.content),
              ).deepEquals(['compare these']);
              final waiting = container.read(chatDraftQueueProvider).single;
              check(waiting.drafts.map((d) => d.text)).deepEquals([
                'first',
                'second',
              ]);
              check(waiting.admissionFailed).isTrue();
              for (final id in [a, b]) {
                check((await storedAnswer(serverId, id))['done']).not(
                  (it) => it.equals(true),
                );
              }
              return;
            }
            check(await sending).equals(ChatDraftSendNowOutcome.admitted);
            await until(() => api.requests.length == 2);

            // Exactly one request, for the chosen draft; the other stays queued.
            await Future<void>.delayed(Duration.zero);
            check(api.requests).length.equals(2);
            check(api.stoppedChats.toSet()).deepEquals({serverId});
            check(
              (await userTurns(serverId)).map((row) => row.content),
            ).deepEquals(['compare these', 'second']);
            check(
              container
                  .read(chatDraftQueueProvider)
                  .single
                  .drafts
                  .map((d) => d.text),
            ).deepEquals(['first']);

            await expectStoppedAnswer(
              serverId,
              id: a,
              content: 'A so far',
              slot: 0,
              taskId: 'task-0',
            );
            await expectStoppedAnswer(
              serverId,
              id: b,
              content: 'B so far',
              slot: 1,
              taskId: 'task-1',
            );
            final group = await reopened(serverId, {a, b});
            check(group.shown.isStreaming).isFalse();
            check(group.shown.metadata?[kMessageUnfinishedAnswersMetadataKey])
                .isNull();
            check(group.contents).deepEquals({a: 'A so far', b: 'B so far'});
          },
        );
    }

    /// Send now stops a comparison with two drafts queued while the store
    /// rejects the stopped answers: the server's tasks are stopped, nothing is
    /// admitted and both drafts wait, with the answers still stored as running.
    Future<
      ({
        _FanOutApi api,
        _GroupSocket socket,
        FakeSyncApiClient client,
        ProviderContainer container,
        String serverId,
        String a,
        String b,
        ChatDraftQueueController queue,
        QueuedChatDraft second,
        Future<void> Function() lift,
      })
    >
    stopRejectedByStore({bool rotatableSignIn = false}) async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison(rotatableSignIn: rotatableSignIn);
      final queue = container.read(chatDraftQueueProvider.notifier);
      queue.enqueue('first');
      final second = queue.enqueue('second')!;
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      final lift = await rejectStoppedAnswers(a, b);
      check(await queue.sendNow(second.id)).equals(
        ChatDraftSendNowOutcome.stopFailed,
      );
      check(api.requests).length.equals(1);
      check(container.read(chatDraftQueueProvider).single.drafts).length
          .equals(2);
      for (final id in [a, b]) {
        check((await storedAnswer(serverId, id))['done']).not(
          (it) => it.equals(true),
        );
      }
      return (
        api: api,
        socket: socket,
        client: client,
        container: container,
        serverId: serverId,
        a: a,
        b: b,
        queue: queue,
        second: second,
        lift: lift,
      );
    }

    // A stop whose answers could not be stored owes them to the next queued
    // admission, however it is retried: that admission stores them first and
    // only then sends, and a retry the store still rejects sends nothing.
    for (final combined in [false, true]) {
      test(
        combined
            ? 'a combined retry after a rejected store stores the stopped '
                  'answers before it admits both drafts'
            : 'a Send now retry after a rejected store stores the stopped '
                  'answers before it admits the chosen draft',
        () async {
          final (
            :api,
            :socket,
            :client,
            :container,
            :serverId,
            :a,
            :b,
            :queue,
            :second,
            :lift,
          ) = await stopRejectedByStore();
          Future<ChatDraftSendNowOutcome?> retry() async {
            if (!combined) return queue.sendNow(second.id);
            queue.retryAdmission();
            return null;
          }

          // The store still rejects them: nothing is admitted and nothing is
          // lost from the queue.
          final refused = await retry();
          if (combined) {
            await until(
              () => container.read(chatDraftQueueProvider).single.admissionFailed,
            );
          } else {
            check(refused).equals(ChatDraftSendNowOutcome.admissionFailed);
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          check(api.requests).length.equals(1);
          check((await userTurns(serverId)).map((row) => row.content))
              .deepEquals(['compare these']);
          final waiting = container.read(chatDraftQueueProvider).single;
          check(waiting.drafts.map((d) => d.text)).deepEquals([
            'first',
            'second',
          ]);
          check(waiting.admissionFailed).isTrue();
          check(waiting.phase).equals(ChatDraftQueuePhase.idle);
          check(waiting.frozenDraftIds).isEmpty();
          for (final id in [a, b]) {
            check((await storedAnswer(serverId, id))['done']).not(
              (it) => it.equals(true),
            );
          }

          // Once the store takes them, the retry stores them and sends exactly
          // one next turn.
          await lift();
          final admitted = await retry();
          if (!combined) {
            check(admitted).equals(ChatDraftSendNowOutcome.admitted);
          }
          await until(() => api.requests.length == 2);
          await until(
            () => container
                .read(chatDraftQueueProvider)
                .every((held) => held.frozenDraftIds.isEmpty),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          check(api.requests).length.equals(2);
          check((await userTurns(serverId)).map((row) => row.content))
              .deepEquals([
                'compare these',
                combined ? 'first\n\nsecond' : 'second',
              ]);
          final remaining = container.read(chatDraftQueueProvider);
          if (combined) {
            check(remaining).isEmpty();
          } else {
            check(remaining.single.drafts.map((d) => d.text)).deepEquals([
              'first',
            ]);
          }

          // The answers keep the text they were stopped with, in the store, on
          // the server's copy and after a pull of it.
          await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          await expectStoppedAnswer(
            serverId,
            id: a,
            content: 'A so far',
            slot: 0,
            taskId: 'task-0',
          );
          await expectStoppedAnswer(
            serverId,
            id: b,
            content: 'B so far',
            slot: 1,
            taskId: 'task-1',
          );
          final group = await reopened(serverId, {a, b});
          check(group.shown.isStreaming).isFalse();
          check(group.contents).deepEquals({a: 'A so far', b: 'B so far'});
        },
      );
    }

    // The retry waits for the store, so the conversation or account it was
    // asked under can be gone when the write ends. The write is the old
    // owner's and lands in the old store; the old drafts are not sent for the
    // new owner and the new screen is not touched.
    for (final signIn in [false, true]) {
      test(
        signIn
            ? 'a new sign-in while a retry stores the stopped answers admits '
                  'nothing and leaves the drafts queued'
            : 'opening another chat while a retry stores the stopped answers '
                  'admits nothing and leaves the screen to that chat',
        () async {
          final (
            :api,
            :socket,
            :client,
            :container,
            :serverId,
            :a,
            :b,
            :queue,
            :second,
            :lift,
          ) = await stopRejectedByStore(rotatableSignIn: true);
          await lift();
          // Another writer holds the chat, so the retry waits for the store.
          final writer = Completer<void>();
          unawaited(
            container
                .read(chatLocksProvider)
                .runExclusive(serverId, () => writer.future),
          );
          final retrying = queue.sendNow(second.id);
          await until(
            () =>
                container.read(chatDraftQueueProvider).single.phase ==
                ChatDraftQueuePhase.admitting,
          );
          final other = [_user('other-user', 'hello')];
          if (signIn) {
            container.read(_signInEpochProvider.notifier).rotate();
          } else {
            container
                .read(activeConversationProvider.notifier)
                .set(
                  _conversation('other-chat', other, ChatStorageKind.openWebUi),
                );
          }
          writer.complete();
          check(await retrying).equals(ChatDraftSendNowOutcome.changed);
          await Future<void>.delayed(const Duration(milliseconds: 50));

          // Nothing was sent and the old drafts wait for their own owner.
          check(api.requests).length.equals(1);
          check((await userTurns(serverId)).map((row) => row.content))
              .deepEquals(['compare these']);
          final waiting = container.read(chatDraftQueueProvider).single;
          check(waiting.drafts.map((d) => d.text)).deepEquals([
            'first',
            'second',
          ]);
          check(waiting.phase).equals(ChatDraftQueuePhase.idle);
          check(waiting.frozenDraftIds).isEmpty();
          // Still as the failed stop left it: waiting for the user's retry.
          check(waiting.admissionFailed).isTrue();
          // The answers were stored into the store they were stopped under.
          await expectStoppedAnswer(
            serverId,
            id: a,
            content: 'A so far',
            slot: 0,
            taskId: 'task-0',
          );
          await expectStoppedAnswer(
            serverId,
            id: b,
            content: 'B so far',
            slot: 1,
            taskId: 'task-1',
          );
          if (!signIn) {
            // What is on screen is the chat the user opened, with no row of
            // the old chat's turn and no row stored for it.
            check(container.read(activeConversationProvider)!.id).equals(
              'other-chat',
            );
            check(
              container.read(chatMessagesProvider).map((message) => message.id),
            ).deepEquals(['other-user']);
            check(await db.messagesDao.getForChat('other-chat')).isEmpty();
          }
        },
      );
    }

    test('stopping the whole turn with nothing queued stores both answers as '
        'finished and leaves the shown answer shown', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      check((await db.chatsDao.getChat(serverId))!.currentMessageId).equals(a);
      // A field this build does not model, as a newer server may have sent it.
      final stored = (await db.messagesDao.getMessage(serverId, b))!;
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: stored.id,
          chatId: serverId,
          parentId: stored.parentId,
          role: stored.role,
          content: stored.content,
          model: stored.model,
          createdAt: stored.createdAt,
          orderIndex: stored.orderIndex,
          payload: <String, dynamic>{
            ...jsonDecode(stored.payload) as Map<String, dynamic>,
            'futureField': {'kept': true},
          },
        ),
      );

      container.read(stopGenerationProvider)();
      await until(() => api.stoppedChats.isNotEmpty);
      await until(() => !container.read(isChatStreamingProvider));
      // The write happens under the chat lock, after the screen has settled.
      for (var i = 0; i < 200; i++) {
        if ((await storedAnswer(serverId, a))['done'] == true &&
            (await storedAnswer(serverId, b))['done'] == true) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      await expectStoppedAnswer(
        serverId,
        id: a,
        content: 'A so far',
        slot: 0,
        taskId: 'task-0',
      );
      await expectStoppedAnswer(
        serverId,
        id: b,
        content: 'B so far',
        slot: 1,
        taskId: 'task-1',
      );
      check((await storedAnswer(serverId, b))['futureField'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'kept': true});
      // Settling the sibling did not move the branch to it, and nothing else
      // in the chat was touched.
      check((await db.chatsDao.getChat(serverId))!.currentMessageId).equals(a);
      check((await db.messagesDao.getForChat(serverId)).map((row) => row.id))
          .unorderedEquals([(await userTurns(serverId)).single.id, a, b]);
      check(api.requests).length.equals(1);
      // The server's own copy still holds the running checkpoint it kept. The
      // update op carries the finished state to it, and a pull of it does not
      // bring the stopped answers back to life.
      Map<String, dynamic> serverAnswer(String id) =>
          (((client.server.getChatById(serverId)!['chat']
                      as Map<String, dynamic>)['history']
                  as Map<String, dynamic>)['messages']
              as Map<String, dynamic>)[id] as Map<String, dynamic>;
      for (var i = 0; i < 200; i++) {
        if (serverAnswer(a)['done'] == true && serverAnswer(b)['done'] == true) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      for (final id in [a, b]) {
        check(serverAnswer(id)['done']).equals(true);
        check(serverAnswer(id)['isStreaming']).not((it) => it.equals(true));
      }
      await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      for (final entry in {a: ('A so far', 0, 'task-0'), b: ('B so far', 1, 'task-1')}
          .entries) {
        await expectStoppedAnswer(
          serverId,
          id: entry.key,
          content: entry.value.$1,
          slot: entry.value.$2,
          taskId: entry.value.$3,
        );
      }
      final group = await reopened(serverId, {a, b});
      check(group.shown.id).equals(a);
      check(group.shown.isStreaming).isFalse();
      check(group.shown.metadata?[kMessageUnfinishedAnswersMetadataKey])
          .isNull();
      check(group.contents).deepEquals({a: 'A so far', b: 'B so far'});
    });

    test('a whole-turn Stop the server never takes keeps the stopped answers '
        'here, queues nothing over its copy, and its finished answers replace '
        'them on a later pull', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      // As when conduitd has cut its client at shutdown, or the server cannot
      // be reached: the stop never reaches the server, which runs on.
      api.stopFailure = StateError('client closed');
      final server = client.server;

      check(await container.read(stopGenerationSettledProvider)()).isFalse();

      Future<void> expectStoppedHere() async {
        for (final (id, content, slot) in [
          (a, 'A so far', 0),
          (b, 'B so far', 1),
        ]) {
          await expectStoppedAnswer(
            serverId,
            id: id,
            content: content,
            slot: slot,
            taskId: 'task-$slot',
          );
        }
      }

      await expectStoppedHere();
      // Its chat's update asks the stop again only once the chat runs no
      // task: until then it carries the server's own copies.
      final queued = (await db.outboxDao.activeForChat(serverId))
          .singleWhere((op) => op.kind == OutboxKind.updateChat.name);
      final engine = container.read(syncEngineProvider.notifier);
      await engine.drainNow();
      // The drain the Stop's write asked for may still hold the op: wait
      // until it has been tried.
      final ops =
          await (db.select(
            db.outboxOps,
          )..where((op) => op.chatId.equals(serverId))).watch().firstWhere(
            (ops) => ops.every(
              (op) =>
                  op.kind != OutboxKind.updateChat.name ||
                  (op.status != OutboxStatus.inFlight && op.lastError != null),
            ),
          );
      // Still owed: deferred, with no attempt spent.
      final owed = ops.singleWhere(
        (op) => op.kind == OutboxKind.updateChat.name,
      );
      check(owed.seq).equals(queued.seq);
      check(owed.status).equals(OutboxStatus.pending);
      check(owed.attempts).equals(queued.attempts);
      check(owed.lastError).isNotNull().contains('unfinished answers owed');
      Map<String, dynamic> serverAnswer(String id) =>
          ((server.getChatById(serverId)!['chat'] as Map)['history']
                  as Map)['messages'][id]
              as Map<String, dynamic>;
      check(server.chatStops).isEmpty();
      for (final id in [a, b]) {
        check(
          serverAnswer(id)['content'],
          because: 'nothing may carry the stopped answers over the server\'s',
        ).equals('');
      }

      // The server's copy is still the one saved as the answers' tasks
      // started, unfinished and empty: the stopped answers stay.
      await engine.pullChatNow(serverId);
      await expectStoppedHere();

      // The server finishes the answers it was never told to stop.
      final chat =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final messages =
          (chat['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      for (final (id, content) in [(a, 'A in full'), (b, 'B in full')]) {
        messages[id] = <String, dynamic>{
          ...messages[id] as Map<String, dynamic>,
          'content': content,
          'done': true,
        };
      }
      server
        ..endTask(serverId, 'task-0')
        ..endTask(serverId, 'task-1')
        ..tick()
        ..saveFromTask(serverId, chat);
      await engine.pullChatNow(serverId);

      for (final (id, content) in [(a, 'A in full'), (b, 'B in full')]) {
        final stored = await storedAnswer(serverId, id);
        check(stored['content']).equals(content);
        check(stored['done']).equals(true);
      }
    });

    /// Holds every push of a chat at the server until the test ends.
    void holdPushes(FakeSyncApiClient client) {
      final pushed = Completer<void>();
      client.updateChatGate = pushed.future;
      addTearDown(() {
        if (!pushed.isCompleted) pushed.complete();
      });
    }

    Future<bool> dirty(String chatId, String id) async =>
        (await db.messagesDao.getMessage(chatId, id))!.dirty;

    // Macroscope 4651764894, Qodo 1, CodeRabbit 4651804332.
    test('a Stop whose answers were stored in part before the server took it '
        'sends each of them once it does', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      // The store takes the first answer, and refuses the second.
      final lift = await rejectStoppedAnswers(b, b);
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      await lift();
      final stored = container
          .read(chatMessagesProvider.notifier)
          .settlePendingStoppedAnswers(
            chatId: serverId,
            database: db,
            api: api,
            authSessionEpoch: container.read(openWebUiAuthSessionEpochProvider),
          );
      check(stored).isNotNull();
      check(await stored!).isTrue();

      api
        ..stopFailure = null
        // The server is back, and its copy of the chat can be read.
        ..serverChat = client.server.getChatById(serverId);
      holdPushes(client);
      check(await container.read(stopOpenWebUiMainResponseProvider)()).isTrue();

      for (final id in [a, b]) {
        check(
          await dirty(serverId, id),
          because: '$id goes to the server',
        ).isTrue();
      }
    });

    // Macroscope 4651764896, Greptile 4651769232, Pullfrog 4651773028.
    test('a Stop the server takes late leaves alone a finished answer a pull '
        'brought since, though its text is the same', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      // The server finishes both with the text already shown here, and with
      // what this device never had.
      final server = client.server;
      final chat =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final messages =
          (chat['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      for (final (id, content) in [(a, 'A so far'), (b, 'B so far')]) {
        messages[id] = <String, dynamic>{
          ...messages[id] as Map<String, dynamic>,
          'content': content,
          'done': true,
          'usage': <String, dynamic>{'output_tokens': 3},
        };
      }
      server
        ..endTask(serverId, 'task-0')
        ..endTask(serverId, 'task-1')
        ..tick()
        ..saveFromTask(serverId, chat);
      await container.read(syncEngineProvider.notifier).pullChatNow(serverId);

      api
        ..stopFailure = null
        // The server is back, and its copy of the chat can be read.
        ..serverChat = client.server.getChatById(serverId);
      holdPushes(client);
      check(await container.read(stopOpenWebUiMainResponseProvider)()).isTrue();

      for (final id in [a, b]) {
        check(
          await dirty(serverId, id),
          because: 'the finished answers are the server\'s, not this stop\'s',
        ).isFalse();
        check((await storedAnswer(serverId, id))['usage'])
            .isA<Map<String, dynamic>>()
            .deepEquals({'output_tokens': 3});
      }
    });

    // CodeRabbit 4651804328.
    test('a Stop the server takes stores the answers a failed write left, '
        'itself', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      final lift = await rejectStoppedAnswers(a, b);
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      await lift();

      api
        ..stopFailure = null
        // The server is back, and its copy of the chat can be read.
        ..serverChat = client.server.getChatById(serverId);
      holdPushes(client);
      final cancellation = container
          .read(chatMessagesProvider.notifier)
          .settlePendingCancellation(
            chatId: serverId,
            database: db,
            api: api,
            authSessionEpoch: container.read(openWebUiAuthSessionEpochProvider),
          );
      check(cancellation).isNotNull();
      check(await cancellation!).isTrue();

      for (final id in [a, b]) {
        check((await storedAnswer(serverId, id))['done']).equals(true);
        check(await dirty(serverId, id)).isTrue();
      }
    });

    // Qodo 3.
    test('a later Stop in the chat leaves alone the answers of an earlier one '
        'the server never took', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      check(await container.read(stopGenerationSettledProvider)()).isFalse();

      // The server finishes the answers it was never told to stop, and the
      // connection comes back: the update the Stop left goes out first.
      final server = client.server;
      final chat =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final messages =
          (chat['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      for (final (id, content) in [
        (a, 'A in full, shelf by shelf'),
        (b, 'B in full, shelf by shelf'),
      ]) {
        messages[id] = <String, dynamic>{
          ...messages[id] as Map<String, dynamic>,
          'content': content,
          'done': true,
        };
      }
      server
        ..endTask(serverId, 'task-0')
        ..endTask(serverId, 'task-1')
        ..tick()
        ..saveFromTask(serverId, chat);
      await container.read(syncEngineProvider.notifier).drainNow();
      await (db.select(db.outboxOps)..where((op) => op.chatId.equals(serverId)))
          .watch()
          .firstWhere((ops) => ops.isEmpty);

      api.stopFailure = null;
      final next = await durableCompareSend(
        container,
        'compare again',
        null,
        models: const [duplicate, duplicate],
      );
      final a2 = next.first.assistantMessageId;
      final b2 = next.last.assistantMessageId;
      socket.deliver(a2, 'chat:completion', {'content': 'A again'});
      socket.deliver(b2, 'chat:completion', {'content': 'B again'});
      holdPushes(client);
      check(await container.read(stopGenerationSettledProvider)()).isTrue();

      for (final id in [a, b]) {
        check(
          await dirty(serverId, id),
          because: 'its stop was never taken',
        ).isFalse();
      }
      for (final id in [a2, b2]) {
        check(await dirty(serverId, id)).isTrue();
      }
    });

    // CodeRabbit 4651804336.
    test('a rename after a Stop the server never took carries none of the '
        'stopped text', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      final pushed = Completer<Map<String, dynamic>>();
      client.onUpdateChat = (id, blob) {
        if (id == serverId && !pushed.isCompleted) pushed.complete(blob);
      };

      await db.chatsDao.updateEnvelopeWithOutbox(
        serverId,
        title: const Value('Shelves'),
        enqueue: true,
      );
      unawaited(container.read(syncEngineProvider.notifier).drainOutbox());
      final blob = await pushed.future;

      final messages = client.server.savedOver(serverId, blob);
      for (final id in [a, b]) {
        final message = messages[id] as Map<String, dynamic>;
        check(message['content']).equals('');
        check(message['done']).not((it) => it.equals(true));
      }
    });

    // Greptile 4651926087, Pullfrog 4651927631.
    test('a rename after a Stop the server never took keeps the answers the '
        'server finished since', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      // The server finishes the answers it was never told to stop, and no
      // pull has read them yet.
      final server = client.server;
      final chat =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final serverMessages =
          (chat['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      for (final (id, content) in [(a, 'A in full'), (b, 'B in full')]) {
        serverMessages[id] = <String, dynamic>{
          ...serverMessages[id] as Map<String, dynamic>,
          'content': content,
          'done': true,
        };
      }
      server
        ..endTask(serverId, 'task-0')
        ..endTask(serverId, 'task-1')
        ..tick()
        ..saveFromTask(serverId, chat);
      final pushed = Completer<Map<String, dynamic>>();
      client.onUpdateChat = (id, blob) {
        if (id == serverId && !pushed.isCompleted) pushed.complete(blob);
      };

      await db.chatsDao.updateEnvelopeWithOutbox(
        serverId,
        title: const Value('Shelves'),
        enqueue: true,
      );
      unawaited(container.read(syncEngineProvider.notifier).drainOutbox());
      final blob = await pushed.future;

      final messages = client.server.savedOver(serverId, blob);
      for (final (id, content) in [(a, 'A in full'), (b, 'B in full')]) {
        final message = messages[id] as Map<String, dynamic>;
        check(message['content']).equals(content);
        check(message['done']).equals(true);
        // Taken here too, where nothing marks it as stopped any more.
        final stored = await storedAnswer(serverId, id);
        check(stored['content']).equals(content);
        check((stored['metadata'] as Map<String, dynamic>?)?['stoppedHere'])
            .isNull();
      }
    });

    // Macroscope 4652075225.
    test('a push that takes the server\'s finished answer keeps a follow-up '
        'sent here under it', () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison();
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      api.stopFailure = StateError('client closed');
      check(await container.read(stopGenerationSettledProvider)()).isFalse();
      api.stopFailure = null;
      // A follow-up sent here, under the shown answer.
      await durableCompareSend(
        container,
        'and the bottom shelf?',
        null,
        models: const [duplicate, duplicate],
      );
      final followUp = (await userTurns(serverId)).last;
      final shown = followUp.parentId!;
      check([a, b]).contains(shown);
      // The server finishes the stopped answer, with the edges it had when
      // its task started.
      final server = client.server;
      final chat =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final serverMessages =
          (chat['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      serverMessages[shown] = <String, dynamic>{
        ...serverMessages[shown] as Map<String, dynamic>,
        'content': 'In full, shelf by shelf',
        'done': true,
        'childrenIds': <String>[],
      };
      server
        ..endTask(serverId, shown == a ? 'task-0' : 'task-1')
        ..tick()
        ..saveFromTask(serverId, chat);
      final pushed = Completer<Map<String, dynamic>>();
      client.onUpdateChat = (id, blob) {
        if (id == serverId && !pushed.isCompleted) pushed.complete(blob);
      };

      await db.chatsDao.updateEnvelopeWithOutbox(
        serverId,
        title: const Value('Shelves'),
        enqueue: true,
      );
      unawaited(container.read(syncEngineProvider.notifier).drainOutbox());
      final blob = await pushed.future;

      final messages = client.server.savedOver(serverId, blob);
      final answer = messages[shown] as Map<String, dynamic>;
      check(answer['content']).equals('In full, shelf by shelf');
      check(answer['childrenIds'] as List).contains(followUp.id);
      check((messages[followUp.id] as Map<String, dynamic>)['parentId'])
          .equals(shown);
      final stored = await storedAnswer(serverId, shown);
      check(stored['content']).equals('In full, shelf by shelf');
      check(stored['childrenIds'] as List).contains(followUp.id);
    });

    test('an administrator stopping one answer has it stored as finished at '
        'once, and it stays so when its sibling and the next turn complete',
        () async {
      final (:api, :socket, :client, :container, :serverId, :a, :b) =
          await startComparison(account: _admin);
      final queue = container.read(chatDraftQueueProvider.notifier);
      queue.enqueue('first');
      socket.deliver(a, 'chat:completion', {'content': 'A so far'});
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});

      // The answer that is not shown is stopped; the shown one keeps running.
      check(await container.read(stopComparisonAnswerProvider)(b)).equals(
        ComparisonAnswerStop.stopped,
      );
      check(api.stoppedTasks).deepEquals(['task-1']);
      await expectStoppedAnswer(
        serverId,
        id: b,
        content: 'B so far',
        slot: 1,
        taskId: 'task-1',
      );
      check((await storedAnswer(serverId, a))['done']).not(
        (it) => it.equals(true),
      );
      // Stopping it did not move the chat's shown answer, and a pull of the
      // server's copy, which still holds the checkpoint it kept, leaves the
      // stopped answer finished.
      check((await db.chatsDao.getChat(serverId))!.currentMessageId).equals(a);
      await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      await expectStoppedAnswer(
        serverId,
        id: b,
        content: 'B so far',
        slot: 1,
        taskId: 'task-1',
      );
      check((await db.chatsDao.getChat(serverId))!.currentMessageId).equals(a);

      // The sibling finishes, which sends the queued draft once.
      socket.deliver(a, 'chat:completion', {'content': 'A final', 'done': true});
      await until(() => api.requests.length == 2);
      await until(() => container.read(chatDraftQueueProvider).isEmpty);
      socket.deliver(
        api.requests.last.responseMessageId!,
        'chat:completion',
        {'content': 'next', 'done': true},
      );
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content == 'next'),
      );
      await Future<void>.delayed(Duration.zero);

      await expectStoppedAnswer(
        serverId,
        id: b,
        content: 'B so far',
        slot: 1,
        taskId: 'task-1',
      );
      // The sibling's own completion belongs to the server's copy; the stopped
      // answer is not reported as running because of it, and keeps its text.
      final group = await reopened(serverId, {a, b});
      final unfinished =
          group.shown.metadata?[kMessageUnfinishedAnswersMetadataKey];
      check(unfinished is List ? unfinished : const <Object?>[]).not(
        (it) => it.contains(b),
      );
      check(group.contents[b]).equals('B so far');
    });

    test('leaving while the chat is created neither sends the group again nor '
        'fails tasks the server still runs, and the new screen is untouched',
        () async {
      final (:api, :socket, :client, :container) = await openDraft();
      api.activeTaskIds = const ['task-0', 'task-1'];
      final releaseCreate = Completer<void>();
      client.createChatGate = releaseCreate.future;

      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => client.createChatStarts.isNotEmpty);
      final localId = container.read(activeConversationProvider)!.id;
      final ids = [
        for (final row in await db.messagesDao.getForChat(localId))
          if (row.role == 'assistant') row.id,
      ];

      // The user opens another chat while the first one is still being created.
      final other = [_user('other-user', 'hello')];
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('other-chat', other, ChatStorageKind.openWebUi));
      releaseCreate.complete();
      await sending;
      await until(() => api.requests.isNotEmpty);
      await Future<void>.delayed(Duration.zero);

      // The accepted group is sent once and its answers are left as the server
      // has them: running, not failed because a short wait found nothing yet.
      check(api.requests).length.equals(1);
      check(api.stoppedTasks).isEmpty();
      // The rows moved to the chat's server id when it was created.
      final serverId = (await db.select(db.chats).get()).single.id;
      check(serverId).not((it) => it.equals(localId));
      check(ids).length.equals(2);
      for (final id in ids) {
        final row = await db.messagesDao.getMessage(serverId, id);
        final payload = jsonDecode(row!.payload) as Map<String, dynamic>;
        check(payload['error']).isNull();
        check(payload['done']).not((it) => it.equals(true));
      }

      // What the user is looking at is the chat they opened.
      check(container.read(activeConversationProvider)!.id).equals('other-chat');
      check(
        container.read(chatMessagesProvider).map((message) => message.id),
      ).deepEquals(['other-user']);
    });

    test('another person\'s answer in a shared comparison stays running '
        'when this account runs no task', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('mixed-chat', [
              _user('mixed-u', 'compare these'),
              ChatMessage(
                id: 'mine',
                role: 'assistant',
                content: 'mine so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                metadata: const <String, dynamic>{
                  kMessageModelIdxMetadataKey: 0,
                  kMessageAuthorIdMetadataKey: 'me',
                  kMessageUnfinishedAnswersMetadataKey: ['mine', 'theirs'],
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {
                    'mine': 'me',
                    'theirs': 'someone-else',
                  },
                },
              ),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(
        container
            .read(chatMessagesProvider)
            .last
            .metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isA<List>().deepEquals(['theirs']);
    });

    test('an unfinished answer whose author is not named is the chat '
        'owner\'s, whoever wrote the answer shown', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('owned-chat', [
              _user('owned-u', 'compare these'),
              ChatMessage(
                id: 'mine',
                role: 'assistant',
                content: 'mine so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                metadata: const <String, dynamic>{
                  kMessageModelIdxMetadataKey: 0,
                  kMessageAuthorIdMetadataKey: 'me',
                  kMessageUnfinishedAnswersMetadataKey: ['mine', 'owners'],
                  // The server named no author for the owner's answer.
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {'mine': 'me'},
                },
              ),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'owner'),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(
        container
            .read(chatMessagesProvider)
            .last
            .metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isA<List>().deepEquals(['owners']);
    });

    test('answers cut off before a later prompt are finished once the chat '
        'runs no task', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('later-chat', [
              _user('later-u0', 'compare these'),
              ChatMessage(
                id: 'cut-a',
                role: 'assistant',
                content: 'A so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                metadata: const <String, dynamic>{
                  kMessageModelIdxMetadataKey: 0,
                  kMessageUnfinishedAnswersMetadataKey: ['cut-a', 'cut-b'],
                },
              ),
              _user('later-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'cut-a');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    test('the composer offers Stop though the newest running reply is '
        'another person\'s', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      ChatMessage running(String id, String author) => ChatMessage(
        id: id,
        role: 'assistant',
        content: 'writing',
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
        model: duplicate.id,
        isStreaming: true,
        metadata: <String, dynamic>{kMessageAuthorIdMetadataKey: author},
      );
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('newest-chat', [
              _user('newest-u', 'hello'),
              running('mine-older', 'me'),
              running('theirs-newer', 'someone-else'),
            ], ChatStorageKind.openWebUi),
          );

      check(container.read(isChatStreamingProvider)).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isTrue();
    });

    test('the composer offers Stop when this account\'s answer runs among '
        'a shared comparison that shows another person\'s', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('shared-compare', [
              _user('shared-cu', 'compare these'),
              ChatMessage(
                id: 'theirs',
                role: 'assistant',
                content: 'theirs so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                isStreaming: true,
                metadata: const <String, dynamic>{
                  kMessageModelIdxMetadataKey: 0,
                  kMessageAuthorIdMetadataKey: 'someone-else',
                  kMessageUnfinishedAnswersMetadataKey: ['theirs', 'mine'],
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {
                    'theirs': 'someone-else',
                    'mine': 'me',
                  },
                },
              ),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else'),
          );

      check(container.read(isChatStreamingProvider)).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isTrue();
    });

    test('Stop for this account\'s answer among a shared comparison\'s '
        'versions leaves the other person\'s shown answer running', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      // This account's answer runs under its task until Stop, so only the
      // stop can finish it.
      api.activeTaskIds = const ['mine-task'];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('shared-stop', [
              _user('shared-su', 'compare these'),
              ChatMessage(
                id: 'theirs',
                role: 'assistant',
                content: 'theirs so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                isStreaming: true,
                metadata: const <String, dynamic>{
                  'transport': 'taskSocket',
                  'taskId': 'their-task',
                  kMessageModelIdxMetadataKey: 0,
                  kMessageAuthorIdMetadataKey: 'someone-else',
                  kMessageUnfinishedAnswersMetadataKey: ['theirs', 'mine'],
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {
                    'theirs': 'someone-else',
                    'mine': 'me',
                  },
                },
              ),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else'),
          );
      final notifier = container.read(chatMessagesProvider.notifier);
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(notifier.debugHasRemoteTaskMonitor).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isTrue();

      container.read(stopGenerationProvider)();
      await until(() => api.stoppedChats.isNotEmpty);

      // The chat's stop ends this account's tasks alone; the other person's
      // task is not asked to stop, and their answer runs on, still followed.
      check(api.stoppedChats.toSet()).deepEquals({'shared-stop'});
      check(api.stoppedTasks).isEmpty();
      final shown = container.read(chatMessagesProvider).last;
      check(shown.id).equals('theirs');
      check(shown.isStreaming).isTrue();
      check(shown.content).equals('theirs so far');
      check(notifier.debugHasRemoteTaskMonitor).isTrue();
      // This account's answer among its versions is finished here, so Stop
      // is no longer offered while theirs runs.
      check(
        shown.metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isA<List>().deepEquals(['theirs']);
      check(container.read(isChatStreamingProvider)).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isFalse();

      // This account's task is gone now. The next poll finds its list empty,
      // which says nothing of the other person's reply: the server's copy,
      // which still lists it as not done, keeps it running.
      Conversation serverCopy({required bool running}) => _conversation(
        'shared-stop',
        [
          _user('shared-su', 'compare these'),
          ChatMessage(
            id: 'theirs',
            role: 'assistant',
            content: running ? 'theirs, more' : 'theirs, all of it',
            timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
            model: duplicate.id,
            metadata: <String, dynamic>{
              kMessageModelIdxMetadataKey: 0,
              kMessageAuthorIdMetadataKey: 'someone-else',
              if (running) kMessageUnfinishedAnswersMetadataKey: ['theirs'],
            },
          ),
        ],
        ChatStorageKind.openWebUi,
      ).copyWith(userId: 'someone-else');
      api.activeTaskIds = const [];
      api.serverCopy = serverCopy(running: true);
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      var tail = container.read(chatMessagesProvider).last;
      check(tail.id).equals('theirs');
      check(tail.isStreaming).isTrue();
      check(tail.content).equals('theirs, more');
      check(notifier.debugHasRemoteTaskMonitor).isTrue();

      // Once the server's copy says it is done, it is finished here too.
      api.serverCopy = serverCopy(running: false);
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('theirs, all of it');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('a shared chat reopened while another person\'s web reply runs '
        'shows it running, and follows it to its end', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      // No task of this account's runs; the other person's is not listed.
      api.activeTaskIds = const [];
      Conversation chat({required bool running, required String content}) =>
          _conversation('web-reply', [
            _user('web-u', 'hello'),
            // Written in the web client: `done: false` while it runs, and no
            // `isStreaming`.
            ChatMessage(
              id: 'theirs',
              role: 'assistant',
              content: content,
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              metadata: <String, dynamic>{
                kMessageAuthorIdMetadataKey: 'someone-else',
                if (running) kMessageServerUnfinishedMetadataKey: true,
              },
            ),
          ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else');
      api.serverCopy = chat(running: true, content: 'theirs, more');
      final notifier = container.read(chatMessagesProvider.notifier);

      container
          .read(activeConversationProvider.notifier)
          .set(chat(running: true, content: 'theirs so far'));
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      var tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isTrue();
      check(tail.content).equals('theirs, more');
      check(notifier.debugHasRemoteTaskMonitor).isTrue();
      // It is not this account's to stop.
      check(container.read(isOwnChatStreamingProvider)).isFalse();

      // The server's copy says it is done: it is finished here too.
      api.serverCopy = chat(running: false, content: 'theirs, all of it');
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('theirs, all of it');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('another person\'s newer reply, still running when the one '
        'followed is done, is followed in its turn', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      ChatMessage reply(
        String id,
        String content, {
        required bool running,
        required int second,
      }) => ChatMessage(
        id: id,
        role: 'assistant',
        content: content,
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, second),
        model: duplicate.id,
        metadata: <String, dynamic>{
          kMessageAuthorIdMetadataKey: 'someone-else',
          if (running) kMessageServerUnfinishedMetadataKey: true,
        },
      );
      Conversation chat(List<ChatMessage> tail) => _conversation('web-reply', [
        _user('web-u', 'hello'),
        ...tail,
      ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else');
      List<ChatMessage> askedAgain({required bool running}) => [
        reply('theirs', 'theirs, all of it', running: false, second: 1),
        ChatMessage(
          id: 'their-q2',
          role: 'user',
          content: 'and more?',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
          metadata: const <String, dynamic>{
            kMessageAuthorIdMetadataKey: 'someone-else',
          },
        ),
        reply(
          'theirs-2',
          running ? 'more' : 'more, all of it',
          running: running,
          second: 3,
        ),
      ];
      final opened = chat([
        reply('theirs', 'theirs so far', running: true, second: 1),
      ]);
      api.serverCopy = opened;
      final notifier = container.read(chatMessagesProvider.notifier);
      container.read(activeConversationProvider.notifier).set(opened);
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(container.read(chatMessagesProvider).last.isStreaming).isTrue();
      check(notifier.debugRemoteTaskMonitorMessageId).equals('theirs');

      // Theirs is done, and they asked again: the server's copy ends on a
      // newer reply of theirs, still running. It shows running, and is the
      // one followed now.
      api.serverCopy = chat(askedAgain(running: true));
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      final messages = container.read(chatMessagesProvider);
      check(
        messages.map((message) => message.id),
      ).deepEquals(['web-u', 'theirs', 'their-q2', 'theirs-2']);
      check(messages[1].isStreaming).isFalse();
      check(messages.last.isStreaming).isTrue();
      check(notifier.debugRemoteTaskMonitorMessageId).equals('theirs-2');

      // Once the copy has that one done too, it is finished here.
      api.serverCopy = chat(askedAgain(running: false));
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      final tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('more, all of it');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('a shared chat reopened on a newer running reply of another '
        'person\'s follows that reply to its end', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      ChatMessage reply(
        String id,
        String content, {
        required bool running,
        required int second,
      }) => ChatMessage(
        id: id,
        role: 'assistant',
        content: content,
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, second),
        model: duplicate.id,
        metadata: <String, dynamic>{
          kMessageAuthorIdMetadataKey: 'someone-else',
          if (running) kMessageServerUnfinishedMetadataKey: true,
        },
      );
      Conversation chat(List<ChatMessage> tail) => _conversation('web-reply', [
        _user('web-u', 'hello'),
        ...tail,
      ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else');
      List<ChatMessage> askedAgain({required bool running}) => [
        reply('theirs', 'theirs, all of it', running: false, second: 1),
        ChatMessage(
          id: 'their-q2',
          role: 'user',
          content: 'and more?',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
          metadata: const <String, dynamic>{
            kMessageAuthorIdMetadataKey: 'someone-else',
          },
        ),
        reply(
          'theirs-2',
          running ? 'more' : 'more, all of it',
          running: running,
          second: 3,
        ),
      ];
      // The chat is opened on their first reply running; by the time the
      // server is asked, it is done and they asked again.
      api.serverCopy = chat(askedAgain(running: true));
      final notifier = container.read(chatMessagesProvider.notifier);
      container
          .read(activeConversationProvider.notifier)
          .set(
            chat([reply('theirs', 'theirs so far', running: true, second: 1)]),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      var tail = container.read(chatMessagesProvider).last;
      check(tail.id).equals('theirs-2');
      check(tail.isStreaming).isTrue();

      // The copy has the newer one done: the monitor, on it, finishes it.
      api.serverCopy = chat(askedAgain(running: false));
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('more, all of it');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('another person\'s reply the server\'s copy has done stays done, '
        'though the reply shown here kept a running marker', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      Conversation chat({required bool running, List<String> followUps = const []}) =>
          _conversation('web-reply', [
            _user('web-u', 'hello'),
            ChatMessage(
              id: 'theirs',
              role: 'assistant',
              content: 'theirs, all of it',
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              followUps: followUps,
              metadata: <String, dynamic>{
                kMessageAuthorIdMetadataKey: 'someone-else',
                if (running) kMessageServerUnfinishedMetadataKey: true,
              },
            ),
          ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else');
      // Shown running, with follow-ups the server's copy does not carry yet.
      final opened = chat(running: true, followUps: const ['more?']);
      api.serverCopy = opened;
      final notifier = container.read(chatMessagesProvider.notifier);
      container.read(activeConversationProvider.notifier).set(opened);
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(container.read(chatMessagesProvider).last.isStreaming).isTrue();

      // The copy has it done. The follow-ups shown here are kept, and with
      // them the running marker the copy dropped; the copy decides.
      api.serverCopy = chat(running: false);
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      final tail = container.read(chatMessagesProvider).last;
      check(tail.followUps).deepEquals(['more?']);
      check(tail.isStreaming).isFalse();
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('another person\'s reply is done when the server\'s copy says so, '
        'though this account runs a task in the chat', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      Conversation chat({required bool running, required String content}) =>
          _conversation('web-reply', [
            _user('web-u', 'hello'),
            ChatMessage(
              id: 'theirs',
              role: 'assistant',
              content: content,
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              metadata: <String, dynamic>{
                kMessageAuthorIdMetadataKey: 'someone-else',
                if (running) kMessageServerUnfinishedMetadataKey: true,
              },
            ),
          ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else');
      final opened = chat(running: true, content: 'theirs so far');
      api.serverCopy = opened;
      final notifier = container.read(chatMessagesProvider.notifier);
      container.read(activeConversationProvider.notifier).set(opened);
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(container.read(chatMessagesProvider).last.isStreaming).isTrue();

      // A task of this account's runs in the chat now, while the server's
      // copy has their reply done: it is finished here, as the copy says.
      api.activeTaskIds = const ['my-task'];
      api.serverCopy = chat(running: false, content: 'theirs, all of it');
      notifier
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await notifier.debugSyncRemoteTaskStatus();
      final tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('theirs, all of it');
      check(container.read(isChatStreamingProvider)).isFalse();
    });

    test('another person\'s web reply that starts while the chat is open '
        'shows running until a copy of the chat says it is done', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      Conversation chat(List<ChatMessage> tail, DateTime updatedAt) =>
          _conversation('open-chat', [
            _user('open-u0', 'hello'),
            ChatMessage(
              id: 'mine',
              role: 'assistant',
              content: 'hi',
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              metadata: const <String, dynamic>{
                kMessageAuthorIdMetadataKey: 'me',
              },
            ),
            ...tail,
          ], ChatStorageKind.openWebUi).copyWith(
            userId: 'me',
            updatedAt: updatedAt,
          );
      List<ChatMessage> theirs({required bool running}) => [
        ChatMessage(
          id: 'their-q',
          role: 'user',
          content: 'and you?',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
          metadata: const <String, dynamic>{
            kMessageAuthorIdMetadataKey: 'someone-else',
          },
        ),
        ChatMessage(
          id: 'their-a',
          role: 'assistant',
          content: running ? 'well' : 'well, fine',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 3),
          model: duplicate.id,
          metadata: <String, dynamic>{
            kMessageAuthorIdMetadataKey: 'someone-else',
            if (running) kMessageServerUnfinishedMetadataKey: true,
          },
        ),
      ];
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      container
          .read(activeConversationProvider.notifier)
          .set(chat(const [], DateTime.utc(2026, 7, 13)));
      await settle();
      check(container.read(isChatStreamingProvider)).isFalse();

      // A copy with the other person's reply under way.
      container
          .read(activeConversationProvider.notifier)
          .set(chat(theirs(running: true), DateTime.utc(2026, 7, 14)));
      await settle();
      var tail = container.read(chatMessagesProvider).last;
      check(tail.id).equals('their-a');
      check(tail.isStreaming).isTrue();
      check(container.read(isOwnChatStreamingProvider)).isFalse();
      // It is followed, should no later copy come.
      check(
        container.read(chatMessagesProvider.notifier).debugHasRemoteTaskMonitor,
      ).isTrue();

      // The server's copy has it done; following it, so does the chat here.
      final done = chat(theirs(running: false), DateTime.utc(2026, 7, 15));
      api.serverCopy = done;
      container.read(activeConversationProvider.notifier).set(done);
      await settle();
      container.read(chatMessagesProvider.notifier)
        ..debugCancelRemoteTaskMonitorTimer()
        ..debugPrimeReopenedSnapshotAttempt();
      await container.read(chatMessagesProvider.notifier).debugSyncRemoteTaskStatus();
      tail = container.read(chatMessagesProvider).last;
      check(tail.isStreaming).isFalse();
      check(tail.content).equals('well, fine');
    });

    test('another person\'s web reply shows running when the chat was open '
        'before the transcript was first read', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('first-read', [
              _user('first-u', 'hello'),
              ChatMessage(
                id: 'theirs',
                role: 'assistant',
                content: 'theirs so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                metadata: const <String, dynamic>{
                  kMessageAuthorIdMetadataKey: 'someone-else',
                  kMessageServerUnfinishedMetadataKey: true,
                },
              ),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else'),
          );
      // The transcript is read afresh with the chat already open.
      container.invalidate(chatMessagesProvider);

      check(container.read(chatMessagesProvider).last.isStreaming).isTrue();
    });

    test('Stop in a shared turn stops and settles this account\'s answer, '
        'and the other person\'s at the end runs on', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      ChatMessage running(
        String id,
        String author,
        int slot, {
        Map<String, dynamic> extra = const {},
      }) => ChatMessage(
        id: id,
        role: 'assistant',
        content: '$id so far',
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
        model: duplicate.id,
        isStreaming: true,
        metadata: <String, dynamic>{
          'transport': 'taskSocket',
          'taskId': '$id-task',
          kMessageModelIdxMetadataKey: slot,
          kMessageAuthorIdMetadataKey: author,
          ...extra,
        },
      );
      api.activeTaskIds = const ['mine-task'];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('shared-turn', [
              _user('shared-tu', 'compare these'),
              running('mine', 'me', 0),
              // Shown last, with another answer of this account's among its
              // versions: Stop is offered for that one.
              running(
                'theirs',
                'someone-else',
                1,
                extra: const {
                  kMessageUnfinishedAnswersMetadataKey: ['theirs', 'mine-v'],
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {
                    'theirs': 'someone-else',
                    'mine-v': 'me',
                  },
                },
              ),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'me'),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(container.read(isOwnChatStreamingProvider)).isTrue();

      container.read(stopGenerationProvider)();
      await until(() => api.stoppedChats.isNotEmpty);

      // The transport stopped is this account's newest answer's.
      check(api.stoppedTasks).deepEquals(['mine-task']);
      final messages = container.read(chatMessagesProvider);
      final mine = messages.firstWhere((message) => message.id == 'mine');
      final theirs = messages.last;
      check(mine.isStreaming).isFalse();
      check(theirs.id).equals('theirs');
      check(theirs.isStreaming).isTrue();
      check(
        theirs.metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isA<List>().deepEquals(['theirs']);
      check(container.read(isOwnChatStreamingProvider)).isFalse();
    });

    test('answers cut off before a later prompt are finished once the reply '
        'that was running when the chat opened is done', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const ['later-reply-task'];
      Conversation chat(List<ChatMessage> tail, DateTime updatedAt) =>
          _conversation('reply-chat', [
            _user('reply-u0', 'compare these'),
            ChatMessage(
              id: 'cut-a',
              role: 'assistant',
              content: 'A so far',
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              metadata: const <String, dynamic>{
                kMessageModelIdxMetadataKey: 0,
                kMessageUnfinishedAnswersMetadataKey: ['cut-a', 'cut-b'],
              },
            ),
            _user('reply-u1', 'and then?'),
            ...tail,
          ], ChatStorageKind.openWebUi).copyWith(updatedAt: updatedAt);
      ChatMessage cut() => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'cut-a');

      container
          .read(activeConversationProvider.notifier)
          .set(chat(const [], DateTime.utc(2026, 7, 13)));
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      ChatMessage reply(String content) => ChatMessage(
        id: 'reply-a1',
        role: 'assistant',
        content: content,
        timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
        model: duplicate.id,
      );

      // The reply to the later prompt shows while its task still runs...
      container
          .read(activeConversationProvider.notifier)
          .set(chat([reply('so far')], DateTime.utc(2026, 7, 14)));
      await until(() => api.taskListRequests > 1);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      // ...then finishes, and its last copy arrives.
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(chat([reply('done')], DateTime.utc(2026, 7, 15)));
      await until(() => api.taskListRequests > 2);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    test('answers cut off before a later prompt are finished while another '
        'person\'s reply streams at the end', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      // This account's task still runs when the chat opens.
      api.activeTaskIds = const ['my-task'];
      Conversation chat(DateTime updatedAt) => _conversation('foreign-tail', [
        _user('foreign-u0', 'compare these'),
        ChatMessage(
          id: 'cut-a',
          role: 'assistant',
          content: 'A so far',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: duplicate.id,
          metadata: const <String, dynamic>{
            kMessageModelIdxMetadataKey: 0,
            kMessageAuthorIdMetadataKey: 'me',
            kMessageUnfinishedAnswersMetadataKey: ['cut-a', 'cut-b'],
            kMessageUnfinishedAnswerAuthorsMetadataKey: {
              'cut-a': 'me',
              'cut-b': 'me',
            },
          },
        ),
        _user('foreign-u1', 'and then?'),
        ChatMessage(
          id: 'their-reply',
          role: 'assistant',
          content: 'theirs so far',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 2),
          model: duplicate.id,
          isStreaming: true,
          metadata: const <String, dynamic>{
            kMessageAuthorIdMetadataKey: 'someone-else',
            // An answer of this account's another client just started among
            // its versions: the server lists its task only a moment later.
            kMessageUnfinishedAnswersMetadataKey: ['their-reply', 'mine-new'],
            kMessageUnfinishedAnswerAuthorsMetadataKey: {
              'their-reply': 'someone-else',
              'mine-new': 'me',
            },
          },
        ),
      ], ChatStorageKind.openWebUi).copyWith(updatedAt: updatedAt);
      ChatMessage cut() => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'cut-a');
      final notifier = container.read(chatMessagesProvider.notifier);

      container
          .read(activeConversationProvider.notifier)
          .set(chat(DateTime.utc(2026, 7, 13)));
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      // The monitor is held still: what is checked is the chat's next copy.
      notifier.debugCancelRemoteTaskMonitorTimer();
      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      // This account's task ends; the other person's reply still streams,
      // under a task this account's list never shows.
      api.activeTaskIds = const [];
      final asked = api.taskListRequests;
      container
          .read(activeConversationProvider.notifier)
          .set(chat(DateTime.utc(2026, 7, 14)));
      await until(() => api.taskListRequests > asked);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
      final tail = container.read(chatMessagesProvider).last;
      check(tail.id).equals('their-reply');
      check(tail.isStreaming).isTrue();
      // The streaming turn is the task monitor's: this account's new answer
      // in it is not finished by a lookup made before its task is listed.
      check(
        tail.metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isA<List>().deepEquals(['their-reply', 'mine-new']);
      check(container.read(isOwnChatStreamingProvider)).isTrue();
    });

    test('the chat\'s tasks are not asked for when only another person\'s '
        'answers show unfinished', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('theirs-chat', [
              _user('theirs-u0', 'compare these'),
              ChatMessage(
                id: 'theirs-a',
                role: 'assistant',
                content: 'theirs so far',
                timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                model: duplicate.id,
                metadata: const <String, dynamic>{
                  kMessageModelIdxMetadataKey: 0,
                  kMessageAuthorIdMetadataKey: 'someone-else',
                  kMessageUnfinishedAnswersMetadataKey: ['theirs-a', 'theirs-b'],
                  kMessageUnfinishedAnswerAuthorsMetadataKey: {
                    'theirs-a': 'someone-else',
                    'theirs-b': 'someone-else',
                  },
                },
              ),
              _user('theirs-u1', 'and then?'),
            ], ChatStorageKind.openWebUi).copyWith(userId: 'someone-else'),
          );
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(api.taskListRequests).equals(0);
    });

    ChatMessage cutAnswer(String id) => ChatMessage(
      id: id,
      role: 'assistant',
      content: 'so far',
      timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
      model: duplicate.id,
      metadata: <String, dynamic>{
        kMessageModelIdxMetadataKey: 0,
        kMessageUnfinishedAnswersMetadataKey: [id, '$id-b'],
      },
    );

    test('answers cut off are finished when the copy that first shows them '
        'arrives', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('first-chat', [
              _user('first-u0', 'compare these'),
              _user('first-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      // The next copy carries the comparison's answers, cut off.
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('first-chat', [
              _user('first-u0', 'compare these'),
              cutAnswer('first-a'),
              _user('first-u1', 'and then?'),
            ], ChatStorageKind.openWebUi).copyWith(
              updatedAt: DateTime.utc(2026, 7, 14),
            ),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'first-a');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    test('an answer that shows up while the tasks are asked for waits for '
        'the next check', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      final pending = Completer<List<String>>();
      api.holdTaskList = pending;
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('bound-chat', [
              _user('bound-u0', 'compare these'),
              cutAnswer('old-cut'),
              _user('bound-u1', 'and these?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);

      // A new comparison starts while the server is asked about the old one.
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('bound-chat', [
              _user('bound-u0', 'compare these'),
              cutAnswer('old-cut'),
              _user('bound-u1', 'and these?'),
              cutAnswer('new-run'),
              _user('bound-u2', 'and then?'),
            ], ChatStorageKind.openWebUi).copyWith(
              updatedAt: DateTime.utc(2026, 7, 14),
            ),
          );
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      api.holdTaskList = Completer<List<String>>();
      pending.complete(const []);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      ChatMessage message(String id) => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == id);
      check(
        message('old-cut').metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isNull();
      check(
        message('new-run').metadata?[kMessageUnfinishedAnswersMetadataKey],
      ).isNotNull();
      api.holdTaskList!.complete(const ['new-task']);
    });

    test('a copy that arrives while the tasks are asked for is checked once '
        'the ask fails', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      final pending = Completer<List<String>>();
      api.holdTaskList = pending;
      Conversation chat(DateTime updatedAt) => _conversation('queued-chat', [
        _user('queued-u0', 'compare these'),
        cutAnswer('queued-cut'),
        _user('queued-u1', 'and then?'),
      ], ChatStorageKind.openWebUi).copyWith(updatedAt: updatedAt);

      container
          .read(activeConversationProvider.notifier)
          .set(chat(DateTime.utc(2026, 7, 13)));
      await until(() => api.taskListRequests > 0);
      // A newer copy arrives while the server is asked.
      container
          .read(activeConversationProvider.notifier)
          .set(chat(DateTime.utc(2026, 7, 14)));
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(api.taskListRequests).equals(1);

      api
        ..holdTaskList = null
        ..activeTaskIds = const [];
      pending.completeError(StateError('offline'));
      await until(() => api.taskListRequests > 1);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'queued-cut');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    test('an earlier answer shown as streaming stops once it is finished', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('streaming-chat', [
              _user('streaming-u0', 'compare these'),
              cutAnswer('streaming-cut').copyWith(isStreaming: true),
              _user('streaming-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'streaming-cut');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
      check(cut.isStreaming).isFalse();
    });

    test('an answer whose owner turns out to be someone else while the tasks '
        'are asked for is not finished', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      final pending = Completer<List<String>>();
      api.holdTaskList = pending;
      Conversation chat({String? owner}) => _conversation('owned-later', [
        _user('owned-u0', 'compare these'),
        cutAnswer('owned-cut'),
        _user('owned-u1', 'and then?'),
      ], ChatStorageKind.openWebUi).copyWith(userId: owner);

      container.read(activeConversationProvider.notifier).set(chat());
      await until(() => api.taskListRequests > 0);
      // A copy that names the chat's owner arrives meanwhile.
      container
          .read(activeConversationProvider.notifier)
          .set(chat(owner: 'someone-else'));
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      api
        ..holdTaskList = null
        ..activeTaskIds = const [];
      pending.complete(const []);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'owned-cut');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();
    });

    test('answers cut off are finished while a listing a missed event left '
        'stands, which stays', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      // The server runs none of this account's tasks; the listing is stale.
      api.activeTaskIds = const [];
      container.read(activeChatIdsProvider.notifier).setActive('stale-chat');
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('stale-chat', [
              _user('stale-u0', 'compare these'),
              cutAnswer('stale-cut'),
              _user('stale-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'stale-cut');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
      check(container.read(activeChatIdsProvider)).contains('stale-chat');
    });

    test('answers cut off are finished once the chat stops being listed as '
        'running a task', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      api.activeTaskIds = const ['listed-task'];
      container.read(activeChatIdsProvider.notifier).setActive('listed-chat');
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('listed-chat', [
              _user('listed-u0', 'compare these'),
              cutAnswer('listed-cut'),
              _user('listed-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      ChatMessage cut() => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'listed-cut');
      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      // The task's end is told, with no new copy of the chat after it.
      api.activeTaskIds = const [];
      container.read(activeChatIdsProvider.notifier).setInactive('listed-chat');
      await until(() => api.taskListRequests > 1);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    test('a chat opened while another chat\'s tasks are asked for is asked '
        'about too', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      final pending = Completer<List<String>>();
      api.holdTaskList = pending;
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('chat-a', [
              _user('a-u0', 'compare these'),
              cutAnswer('a-cut'),
              _user('a-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 0);

      // The user opens another chat while chat A's answer is awaited.
      api
        ..holdTaskList = null
        ..activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(
            _conversation('chat-b', [
              _user('b-u0', 'compare these'),
              cutAnswer('b-cut'),
              _user('b-u1', 'and then?'),
            ], ChatStorageKind.openWebUi),
          );
      await until(() => api.taskListRequests > 1);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final cut = container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'b-cut');
      check(cut.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
      pending.complete(const []);
    });

    test('answers cut off before a later prompt are finished by a later copy '
        'of the chat once a first check failed', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: const User(
          id: 'me',
          username: 'Me',
          email: 'me@example.com',
          role: 'user',
        ),
      );
      final failing = Completer<List<String>>();
      api.holdTaskList = failing;
      Conversation chat({DateTime? updatedAt}) =>
          _conversation('retry-chat', [
            _user('retry-u0', 'compare these'),
            ChatMessage(
              id: 'cut-a',
              role: 'assistant',
              content: 'A so far',
              timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
              model: duplicate.id,
              metadata: const <String, dynamic>{
                kMessageModelIdxMetadataKey: 0,
                kMessageUnfinishedAnswersMetadataKey: ['cut-a', 'cut-b'],
              },
            ),
            _user('retry-u1', 'and then?'),
          ], ChatStorageKind.openWebUi).copyWith(
            updatedAt: updatedAt ?? DateTime.utc(2026, 7, 13),
          );
      ChatMessage cut() => container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.id == 'cut-a');

      container.read(activeConversationProvider.notifier).set(chat());
      await until(() => api.taskListRequests > 0);
      failing.completeError(StateError('offline'));
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      // The server is back; the next copy of the chat checks again.
      api
        ..holdTaskList = null
        ..activeTaskIds = const [];
      container
          .read(activeConversationProvider.notifier)
          .set(chat(updatedAt: DateTime.utc(2026, 7, 14)));
      await until(() => api.taskListRequests > 1);
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      check(cut().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
    });

    for (final author in [null, 'me', 'someone-else']) {
      test('the composer offers Stop only for a reply of this account '
          '(author: $author)', () async {
        final (:api, :socket, :client, :container) = await openDraft(
          account: const User(
            id: 'me',
            username: 'Me',
            email: 'me@example.com',
            role: 'user',
          ),
        );
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation('shared-chat', [
                _user('shared-u', 'hello'),
                ChatMessage(
                  id: 'shared-a',
                  role: 'assistant',
                  content: 'writing',
                  timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
                  model: duplicate.id,
                  isStreaming: true,
                  metadata: <String, dynamic>{
                    kMessageAuthorIdMetadataKey: ?author,
                  },
                ),
              ], ChatStorageKind.openWebUi),
            );

        check(container.read(isChatStreamingProvider)).isTrue();
        check(
          container.read(isOwnChatStreamingProvider),
        ).equals(author != 'someone-else');
      });

      test(
        author == 'someone-else'
            ? 'another person\'s unfinished answers stay running when this '
                  'account runs no task in the chat'
            : 'answers a server restart cut off are finished once the chat '
                  'runs no task (author: $author)',
        () async {
          final (:api, :socket, :client, :container) = await openDraft(
            account: const User(
              id: 'me',
              username: 'Me',
              email: 'me@example.com',
              role: 'user',
            ),
          );
          api.activeTaskIds = const [];
          // Open WebUI 0.12.5 marks each answer not done when it starts; a
          // restart left these so for good.
          final shown = ChatMessage(
            id: 'cut-a',
            role: 'assistant',
            content: 'A so far',
            timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
            model: duplicate.id,
            metadata: <String, dynamic>{
              kMessageModelIdxMetadataKey: 0,
              kMessageUnfinishedAnswersMetadataKey: const ['cut-a', 'cut-b'],
              kMessageAuthorIdMetadataKey: ?author,
              // The server named the same author for both answers.
              if (author != null)
                kMessageUnfinishedAnswerAuthorsMetadataKey: <String, String>{
                  'cut-a': author,
                  'cut-b': author,
                },
            },
          );
          container
              .read(activeConversationProvider.notifier)
              .set(
                _conversation('cut-chat', [
                  _user('cut-u', 'compare these'),
                  shown,
                ], ChatStorageKind.openWebUi),
              );
          await until(() => api.taskListRequests > 0);
          for (var i = 0; i < 5; i++) {
            await Future<void>.delayed(Duration.zero);
          }

          ChatMessage tail() => container.read(chatMessagesProvider).last;
          if (author == 'someone-else') {
            check(
              tail().metadata?[kMessageUnfinishedAnswersMetadataKey],
            ).isA<List>().deepEquals(['cut-a', 'cut-b']);
          } else {
            check(tail().metadata?[kMessageUnfinishedAnswersMetadataKey])
                .isNull();
            check(
              ChatComparisonGroup.fromMessage(
                tail(),
              ).slots.expand((slot) => slot.answers).any((a) => a.isStreaming),
            ).isFalse();

            // The server keeps them not done for good: its next copy of the
            // chat does not bring them back as running.
            container
                .read(activeConversationProvider.notifier)
                .set(
                  _conversation('cut-chat', [
                    _user('cut-u', 'compare these'),
                    shown,
                  ], ChatStorageKind.openWebUi).copyWith(
                    updatedAt: DateTime.utc(2026, 7, 14),
                  ),
                );
            await Future<void>.delayed(Duration.zero);
            check(tail().metadata?[kMessageUnfinishedAnswersMetadataKey])
                .isNull();
          }
        },
      );
    }

    test('a new sign-in while the server is asked for the chat\'s tasks leaves '
        'the old account\'s unfinished answers as they were', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        rotatableSignIn: true,
      );
      // The server's list is held at the moment recovery asks whether it lost
      // the work, and says nothing is running once it answers.
      final taskList = Completer<List<String>>();
      api.holdTaskList = taskList;
      final releaseCreate = Completer<void>();
      client.createChatGate = releaseCreate.future;

      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => client.createChatStarts.isNotEmpty);
      final localId = container.read(activeConversationProvider)!.id;
      final ids = [
        for (final row in await db.messagesDao.getForChat(localId))
          if (row.role == 'assistant') row.id,
      ];
      final other = [_user('other-user', 'hello')];
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation('other-chat', other, ChatStorageKind.openWebUi));
      releaseCreate.complete();
      await until(() => api.taskListEntered.isCompleted);

      // Another sign-in replaces the session while the answer is pending.
      container.read(_signInEpochProvider.notifier).rotate();
      taskList.complete(const []);
      await sending;
      await Future<void>.delayed(Duration.zero);

      // The work belongs to the account that sent it: no verdict is written on
      // an empty list read for a session that is gone, and nothing is resent.
      check(api.requests).length.equals(1);
      check(api.stoppedTasks).isEmpty();
      final serverId = (await db.select(db.chats).get()).single.id;
      check(ids).length.equals(2);
      for (final id in ids) {
        final row = await db.messagesDao.getMessage(serverId, id);
        final payload = jsonDecode(row!.payload) as Map<String, dynamic>;
        check(payload['error']).isNull();
        check(payload['done']).not((it) => it.equals(true));
      }
      check(container.read(activeConversationProvider)!.id).equals('other-chat');
    });

    test('answers the stored copy has already settled are shown in its form, '
        'not held as running', () async {
      final (:api, :socket, :client, :container) = await openDraft();
      final holdResponse = Completer<void>();
      api.holdResponse = holdResponse;
      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => api.requests.isNotEmpty);
      final serverId = container.read(activeConversationProvider)!.id;

      // Admitted and sent, but not yet bound: the server's copy of the chat now
      // holds both answers, as a pull would bring it.
      for (final row in await db.messagesDao.getForChat(serverId)) {
        if (row.role != 'assistant') continue;
        final text = 'landed ${row.orderIndex}';
        await db.messagesDao.upsertLocalEcho(
          MessageRowData(
            id: row.id,
            chatId: serverId,
            parentId: row.parentId,
            role: 'assistant',
            content: text,
            model: row.model,
            createdAt: row.createdAt,
            orderIndex: row.orderIndex,
            payload: <String, dynamic>{
              ...jsonDecode(row.payload) as Map<String, dynamic>,
              'content': text,
              'isStreaming': false,
              'done': true,
            },
          ),
        );
      }
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content == 'landed 1'),
      );

      final shown = container
          .read(chatMessagesProvider)
          .singleWhere((message) => message.role == 'assistant');
      check(shown.content).equals('landed 1');
      check(shown.isStreaming).isFalse();
      check(shown.versions.map((version) => version.content)).deepEquals([
        'landed 2',
      ]);

      holdResponse.complete();
      await sending;
    });

    // No one pressed Stop for the group, so its tasks are never stopped
    // through the chat: only an administrator may stop each by its id.
    for (final (label, account) in const [
      ('stopped by their ids for an administrator', _admin),
      ('left running, unasked, for a standard account', _accountA),
    ]) {
      test('a group whose answers cannot be marked accepted has its tasks '
          '$label', () async {
        final (:api, socket: _, client: _, :container) = await openDraft(
          account: account,
        );
        final holdResponse = Completer<void>();
        final requested = Completer<void>();
        api
          ..holdResponse = holdResponse
          ..onRequest = requested.complete;
        final sending = durableCompareSend(
          container,
          'compare these',
          null,
          models: const [duplicate, duplicate],
        );
        await requested.future;
        final serverId = container.read(activeConversationProvider)!.id;

        // One answer's row is gone when the server takes the request, so it
        // cannot be marked accepted. The server runs both answers' tasks.
        final rows = await db.messagesDao.getForChat(serverId);
        final gone = rows.lastWhere((row) => row.role == 'assistant');
        await (db.delete(
          db.messages,
        )..where((row) => row.id.equals(gone.id))).go();
        final refused = RequestOptions(path: '/api/tasks/stop/task-0');
        void ended(String task) => api.activeTaskIds = [
          for (final running in api.activeTaskIds)
            if (running != task) running,
        ];
        api
          ..activeTaskIds = const ['task-0', 'task-1']
          ..onTaskStopped = ended
          ..taskStopFailure = account.role == 'admin'
              ? null
              : DioException.badResponse(
                  statusCode: 401,
                  requestOptions: refused,
                  response: Response<dynamic>(
                    requestOptions: refused,
                    statusCode: 401,
                  ),
                );
        holdResponse.complete();
        // The send drains its turn, abort and all.
        await sending;

        check(api.stoppedChats).isEmpty();
        if (account.role == 'admin') {
          check(api.stoppedTasks).deepEquals(['task-0', 'task-1']);
          check(api.activeTaskIds).isEmpty();
        } else {
          check(api.stoppedTasks).isEmpty();
          check(api.activeTaskIds).deepEquals(['task-0', 'task-1']);
        }
      });
    }

    test('answers the server holds only part of before they are bound stay '
        'live, each with its own task', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: _admin,
      );
      final holdResponse = Completer<void>();
      api.holdResponse = holdResponse;
      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => api.requests.isNotEmpty);
      final serverId = container.read(activeConversationProvider)!.id;
      socket.chatId = serverId;
      final handles = api.requests.single.messageIds!;

      // Admitted and sent but not yet bound, the server has begun both answers
      // without finishing either, and a real pull brings its copy in.
      final stored = client.server.getChatById(serverId)!;
      final blob = stored['chat'] as Map<String, dynamic>;
      final messages =
          (blob['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      for (final handle in handles) {
        (messages[handle.messageId] as Map<String, dynamic>)
          ..['content'] = 'partial ${handle.messageId}'
          ..['done'] = false;
      }
      client.server.saveFromTask(serverId, blob);
      await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content.startsWith('partial ')),
      );

      holdResponse.complete();
      await sending;

      // Partial text is not a finished answer: both are still their own live
      // message, in their own column, and each took the task started for it.
      final a = handles.first.messageId;
      final b = handles.last.messageId;
      check(
        container
            .read(chatMessagesProvider)
            .where((message) => message.role == 'assistant')
            .map((message) => message.id),
      ).deepEquals([a, b]);
      for (final id in [a, b]) {
        check(answer(container, id).isStreaming).isTrue();
        check(answer(container, id).versions).isEmpty();
      }
      check(answer(container, a).modelSlot).equals(0);
      check(answer(container, b).modelSlot).equals(1);
      check(answer(container, a).metadata?['taskId']).equals('task-0');
      check(answer(container, b).metadata?['taskId']).equals('task-1');

      // Each answer takes its own events and its own Stop.
      final before = answer(container, a).content;
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      check(answer(container, a).content).equals(before);
      check(answer(container, b).content).equals('B so far');
      await container.read(stopComparisonAnswerProvider)(b);
      check(api.stoppedTasks).deepEquals(['task-1']);
      check(answer(container, a).isStreaming).isTrue();
      check(client.createChatCalls).equals(1);
      check(api.requests).length.equals(1);
    });

    test('answers the server has since finished are not kept live by the '
        'unfinished list this app saved back to it', () async {
      final (:api, :socket, :client, :container) = await openDraft();
      final holdResponse = Completer<void>();
      api.holdResponse = holdResponse;
      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => api.requests.isNotEmpty);
      final serverId = container.read(activeConversationProvider)!.id;
      socket.chatId = serverId;
      final handles = api.requests.single.messageIds!;
      final a = handles.first.messageId;
      final b = handles.last.messageId;

      final stored = client.server.getChatById(serverId)!;
      final blob = stored['chat'] as Map<String, dynamic>;
      final messages =
          (blob['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      Map<String, dynamic> serverAnswer(String id) =>
          messages[id] as Map<String, dynamic>;
      Future<void> pull() async {
        client.server.saveFromTask(serverId, blob);
        await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
      }

      // The server has begun both answers, and a real pull brings them in.
      for (final id in [a, b]) {
        serverAnswer(id)
          ..['content'] = 'partial $id'
          ..['done'] = false;
      }
      await pull();
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content.startsWith('partial ')),
      );

      // What this app writes back for the answer it shows is exactly what the
      // sync outbox would push, so it is what the server hands back later.
      final echoed =
          localEchoRowForMessage(
                serverId,
                container
                    .read(chatMessagesProvider)
                    .firstWhere((message) => message.role == 'assistant'),
              ).payload['metadata']
              as Map<String, dynamic>;
      check(echoed[kMessageUnfinishedAnswersMetadataKey]).isNotNull();

      // The server then finishes both answers and returns that metadata.
      for (final id in [a, b]) {
        serverAnswer(id)
          ..['content'] = 'final $id'
          ..['done'] = true
          ..['isStreaming'] = false;
      }
      serverAnswer(a)['metadata'] = echoed;
      await pull();
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content == 'final $a'),
      );

      // Finished answers are the ordinary version projection again: one shown
      // answer, its sibling a version, neither live and neither stoppable.
      final assistants = container
          .read(chatMessagesProvider)
          .where((message) => message.role == 'assistant')
          .toList();
      check(assistants.map((message) => message.id)).deepEquals([a]);
      final shown = assistants.single;
      check(shown.content).equals('final $a');
      check(shown.isStreaming).isFalse();
      check(shown.modelSlot).equals(0);
      check(shown.metadata?[kMessageUnfinishedAnswersMetadataKey]).isNull();
      check(shown.versions.map((version) => version.id)).deepEquals([b]);
      check(shown.versions.single.content).equals('final $b');
      check(shown.versions.single.modelIdx).equals(1);
      check(api.stoppedTasks).isEmpty();

      // The request's receipt arrives only now, after the server finished. The
      // answers it names stay finished: no spinner, no Stop, no task bound.
      holdResponse.complete();
      await sending;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final afterReceipt = container
          .read(chatMessagesProvider)
          .where((message) => message.role == 'assistant')
          .toList();
      check(afterReceipt.map((message) => message.id)).deepEquals([a]);
      final settled = afterReceipt.single;
      check(settled.isStreaming).isFalse();
      check(settled.content).equals('final $a');
      check(settled.modelSlot).equals(0);
      check(settled.metadata?['taskId']).isNull();
      check(settled.versions.map((version) => version.id)).deepEquals([b]);
      check(settled.versions.single.content).equals('final $b');
      check(settled.versions.single.modelIdx).equals(1);
      for (final id in [a, b]) {
        final payload =
            jsonDecode((await db.messagesDao.getMessage(serverId, id))!.payload)
                as Map<String, dynamic>;
        check(payload['done']).equals(true);
        check(payload['isStreaming']).not((it) => it.equals(true));
        check(payload['content']).equals('final $id');
      }
      check(api.stoppedTasks).isEmpty();
      check(api.stoppedChats).isEmpty();
      check(client.createChatCalls).equals(1);
      check(api.requests).length.equals(1);
    });

    test('a receipt that arrives after only some answers finished binds the '
        'rest, each to its own task', () async {
      final (:api, :socket, :client, :container) = await openDraft(
        account: _admin,
      );
      final holdResponse = Completer<void>();
      api.holdResponse = holdResponse;
      final sending = durableCompareSend(
        container,
        'compare these',
        null,
        models: const [duplicate, duplicate],
      );
      await until(() => api.requests.isNotEmpty);
      final serverId = container.read(activeConversationProvider)!.id;
      socket.chatId = serverId;
      final handles = api.requests.single.messageIds!;
      final a = handles.first.messageId;
      final b = handles.last.messageId;

      // The server has finished the first answer and is still on the second.
      final stored = client.server.getChatById(serverId)!;
      final blob = stored['chat'] as Map<String, dynamic>;
      final messages =
          (blob['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      (messages[a] as Map<String, dynamic>)
        ..['content'] = 'final $a'
        ..['done'] = true
        ..['isStreaming'] = false;
      (messages[b] as Map<String, dynamic>)
        ..['content'] = 'partial $b'
        ..['done'] = false;
      client.server.saveFromTask(serverId, blob);
      await container.read(syncEngineProvider.notifier).pullChatNow(serverId);
      await until(
        () => container
            .read(chatMessagesProvider)
            .any((message) => message.content == 'final $a'),
      );

      holdResponse.complete();
      await sending;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // The finished answer stays finished and unbound; the other one is live,
      // on the task the server started for its position.
      check(
        container
            .read(chatMessagesProvider)
            .where((message) => message.role == 'assistant')
            .map((message) => message.id),
      ).deepEquals([a, b]);
      check(answer(container, a).isStreaming).isFalse();
      check(answer(container, a).content).equals('final $a');
      check(answer(container, a).metadata?['taskId']).isNull();
      check(answer(container, a).error).isNull();
      check(answer(container, b).isStreaming).isTrue();
      check(answer(container, b).modelSlot).equals(1);
      check(answer(container, b).metadata?['taskId']).equals('task-1');
      final doneRow =
          jsonDecode((await db.messagesDao.getMessage(serverId, a))!.payload)
              as Map<String, dynamic>;
      check(doneRow['done']).equals(true);
      check(doneRow['isStreaming']).not((it) => it.equals(true));

      // Events and Stop reach only the answer that is still running.
      socket.deliver(b, 'chat:completion', {'content': 'B so far'});
      check(answer(container, b).content).equals('B so far');
      check(answer(container, a).content).equals('final $a');
      await container.read(stopComparisonAnswerProvider)(b);
      check(api.stoppedTasks).deepEquals(['task-1']);
      check(answer(container, a).isStreaming).isFalse();
      check(client.createChatCalls).equals(1);
      check(api.requests).length.equals(1);
    });
  });
}

/// A selection that is on regardless of what the composer would have allowed,
/// to prove the request itself refuses what the server does not support.
class _AlwaysSelected extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => true;
}

/// A loopback host that publishes a one-operation OpenAPI document and records
/// the credential each request carried.
final class _OpenApiHost {
  _OpenApiHost._(this._server, this.title) {
    _server.listen((request) {
      authorizations.add(request.headers.value('authorization'));
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode(<String, dynamic>{
            'openapi': '3.0.0',
            'info': <String, dynamic>{'title': title, 'version': '1'},
            'paths': <String, dynamic>{
              '/ping': <String, dynamic>{
                'get': <String, dynamic>{
                  'operationId': 'ping',
                  'summary': 'Ping',
                  'responses': <String, dynamic>{
                    '200': <String, dynamic>{'description': 'ok'},
                  },
                },
              },
            },
          }),
        );
      request.response.close();
    });
  }

  static Future<_OpenApiHost> start(String title) async => _OpenApiHost._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    title,
  );

  final HttpServer _server;
  final String title;
  final List<String?> authorizations = <String?>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);
}


/// One completion request as the chat providers sent it.
class _FanOutRequest {
  _FanOutRequest({
    required this.messages,
    required this.model,
    required this.responseMessageId,
    required this.messageIds,
    required this.userMessage,
    required this.chatParams,
    this.imageGeneration = false,
  });

  final List<Map<String, dynamic>> messages;
  final String model;
  final String? responseMessageId;
  final List<ChatCompletionTarget>? messageIds;
  final Map<String, dynamic>? userMessage;
  final Map<String, dynamic>? chatParams;
  final bool imageGeneration;
}

/// An API double for a server that fans one request out to several tasks (or,
/// for an old server, answers one response synchronously).
class _FanOutApi extends ApiService implements _AssistantIdSource {
  _FanOutApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'fan-out',
          name: 'Fan out',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final List<_FanOutRequest> requests = [];
  final List<String> stoppedTasks = [];

  /// Called as each completion request is sent.
  void Function()? onRequest;

  /// When set, each completion request is refused with this status and
  /// detail, read with what the request recorded about its model, as the
  /// service reads a refusal.
  ({int status, String detail})? refusal;

  /// Model lists saved with `updateConversation`, by chat id.
  final List<(String, List<String>?)> savedModels = [];

  /// While set, a model list save is answered only once this completes.
  Completer<void>? holdModelSave;

  /// How many model list saves fail, from the next one on.
  int failModelSaves = 0;

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    savedModels.add((id, models));
    await holdModelSave?.future;
    if (failModelSaves > 0) {
      failModelSaves--;
      throw StateError('offline');
    }
  }
  final List<String> stoppedChats = [];
  bool answerSynchronously = false;

  /// When set, the completion request is accepted only once this completes: the
  /// window in which the account can change under a delayed response.
  Completer<void>? holdResponse;

  /// What the merge endpoint is asked, and how it answers.
  final List<({String model, String prompt, List<String> responses})> merges =
      [];
  StreamController<OpenWebUIStreamUpdate>? mergeUpdates;

  /// Completes once the merge's stream is listened to.
  final mergeSubscribed = Completer<void>();
  bool mergeEndpointMissing = false;

  /// When set, the merge endpoint answers with its headers only once this
  /// completes, and [mergeEntered] marks the wait.
  Completer<void>? holdMergeHeaders;
  final mergeEntered = Completer<void>();

  /// When set, the merge endpoint refuses once its headers would have arrived.
  MoaCompletionFailed? mergeFailure;
  int mergeCancels = 0;

  @override
  String? get assistantMessageId => requests.lastOrNull?.responseMessageId;

  /// When set, the completion request goes to this adapter through the
  /// service's own send instead of being answered here ([sendOverWire]).
  HttpClientAdapter? _wire;

  void sendOverWire(HttpClientAdapter adapter) {
    _wire = adapter;
    dio.httpClientAdapter = adapter;
    dio.interceptors.clear();
  }

  /// Runs as an answer's send is registered ([beginSend]).
  void Function(String messageId)? onBeginSend;

  @override
  void beginSend(String messageId, {bool adopt = false}) {
    super.beginSend(messageId, adopt: adopt);
    onBeginSend?.call(messageId);
  }

  /// When set, an attached file's info is answered only once this completes,
  /// and [fileInfoEntered] marks the wait: the window in which the chat and the
  /// composer can change under a turn whose files are still being prepared.
  Completer<void>? holdFileInfo;
  final fileInfoEntered = Completer<void>();

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    if (!fileInfoEntered.isCompleted) fileInfoEntered.complete();
    await holdFileInfo?.future;
    return <String, dynamic>{
      'meta': <String, dynamic>{'content_type': 'text/plain'},
    };
  }

  /// When set, the account's settings are answered only once this completes,
  /// and [settingsEntered] marks the wait: the window in which a draft can move
  /// on while its admission is still being prepared.
  Completer<void>? holdSettings;
  final settingsEntered = Completer<void>();

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async {
    final hold = holdSettings;
    if (hold != null) {
      if (!settingsEntered.isCompleted) settingsEntered.complete();
      await hold.future;
    }
    return const <String, dynamic>{};
  }

  /// The tasks the server reports as still running for a chat.
  List<String> activeTaskIds = const [];
  int taskListRequests = 0;

  /// When set, the task list is answered only once this completes, and
  /// [taskListEntered] marks the wait: the window in which the account can
  /// change under a recovery that is deciding whether the server lost its work.
  Completer<List<String>>? holdTaskList;
  final taskListEntered = Completer<void>();

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    taskListRequests++;
    final hold = holdTaskList;
    if (hold == null) return activeTaskIds;
    if (!taskListEntered.isCompleted) taskListEntered.complete();
    return hold.future;
  }

  @override
  Future<void> stopTaskRaw(String taskId, {ApiAuthSnapshot? authSnapshot}) =>
      stopTask(taskId);

  @override
  Future<void> stopTask(String taskId) async {
    stoppedTasks.add(taskId);
    await holdStop?.future;
    final failure = taskStopFailure ?? stopFailure;
    if (failure != null) throw failure;
    onTaskStopped?.call(taskId);
  }

  /// When set, the server refuses a task stop by its id with this, and takes
  /// the chat's stop: Open WebUI stops a single task only for an
  /// administrator.
  Object? taskStopFailure;

  /// Run as a stop is taken, so the server the sync client reads stops the
  /// same tasks.
  void Function(String chatId)? onChatStopped;
  void Function(String taskId)? onTaskStopped;

  /// When set, a task stop is acknowledged only once this completes.
  Completer<void>? holdStop;

  /// When set, the server refuses every task stop with this.
  Object? stopFailure;

  @override
  Future<void> stopTasksByChat(String chatId) async {
    stoppedChats.add(chatId);
    final failure = stopFailure;
    if (failure != null) throw failure;
    onChatStopped?.call(chatId);
  }

  // A Stop asked again goes by the raw routes, bound to its session.
  @override
  Future<void> stopChatTasksRaw(
    String chatId, {
    ApiAuthSnapshot? authSnapshot,
  }) => stopTasksByChat(chatId);

  @override
  Future<List<String>> getChatTaskIdsRaw(
    String chatId, {
    ApiAuthSnapshot? authSnapshot,
  }) => getTaskIdsByChat(chatId);

  @override
  Future<MoaCompletion> generateMoaCompletion({
    required String model,
    required String prompt,
    required List<String> responses,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    merges.add((model: model, prompt: prompt, responses: responses));
    if (mergeEndpointMissing) throw const MoaCompletionUnavailable(404);
    if (!mergeEntered.isCompleted) mergeEntered.complete();
    await holdMergeHeaders?.future;
    final failure = mergeFailure;
    if (failure != null) throw failure;
    final updates = StreamController<OpenWebUIStreamUpdate>(
      onListen: () {
        if (!mergeSubscribed.isCompleted) mergeSubscribed.complete();
      },
    );
    mergeUpdates = updates;
    return MoaCompletion(
      updates: updates.stream,
      cancel: () async {
        mergeCancels++;
        if (!updates.isClosed) {
          unawaited(updates.close());
        }
      },
    );
  }

  /// The chat as the server has it, when a test sets one; offline otherwise.
  Conversation? serverCopy;

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => serverCopy ?? (throw StateError('offline'));

  /// The server's stored chat, every branch of it, once it can be read.
  Map<String, dynamic>? serverChat;

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => serverChat ?? (throw StateError('offline'));

  @override
  Future<ChatCompletionSession> sendMessageSession({
    required List<Map<String, dynamic>> messages,
    required String model,
    String? conversationId,
    String? folderId,
    String? terminalId,
    List<String>? toolIds,
    List<String>? filterIds,
    List<String>? skillIds,
    bool enableWebSearch = false,
    bool enableImageGeneration = false,
    bool enableCodeInterpreter = false,
    bool isVoiceMode = false,
    Map<String, dynamic>? modelItem,
    String? sessionIdOverride,
    List<Map<String, dynamic>>? toolServers,
    Map<String, dynamic> Function()? backgroundTasks,
    String? responseMessageId,
    Map<String, dynamic>? userSettings,
    Map<String, dynamic>? globalParams,
    Map<String, dynamic>? chatParams,
    String? parentId,
    String? reasoningEffort,
    Map<String, dynamic>? userMessage,
    Map<String, dynamic>? variables,
    List<Map<String, dynamic>>? files,
    List<ChatCompletionTarget>? messageIds,
    bool viaTether = false,
    String? regenerationMessageId,
    bool continueAnswer = false,
    bool queueIfRunning = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    requests.add(
      _FanOutRequest(
        messages: [
          for (final message in messages) Map<String, dynamic>.of(message),
        ],
        model: model,
        responseMessageId: responseMessageId,
        messageIds: messageIds,
        userMessage: userMessage == null
            ? null
            : Map<String, dynamic>.of(userMessage),
        chatParams: chatParams == null
            ? null
            : Map<String, dynamic>.of(chatParams),
        imageGeneration: enableImageGeneration,
      ),
    );
    onRequest?.call();
    if (refusal case (:final status, :final detail)) {
      throw ChatCompletionHttpException(status, detail, viaTether: viaTether);
    }
    if (_wire != null) {
      return super.sendMessageSession(
        messages: messages,
        model: model,
        conversationId: conversationId,
        terminalId: terminalId,
        toolIds: toolIds,
        filterIds: filterIds,
        skillIds: skillIds,
        enableWebSearch: enableWebSearch,
        enableImageGeneration: enableImageGeneration,
        enableCodeInterpreter: enableCodeInterpreter,
        isVoiceMode: isVoiceMode,
        modelItem: modelItem,
        sessionIdOverride: sessionIdOverride,
        toolServers: toolServers,
        backgroundTasks: backgroundTasks,
        responseMessageId: responseMessageId,
        userSettings: userSettings,
        globalParams: globalParams,
        chatParams: chatParams,
        parentId: parentId,
        reasoningEffort: reasoningEffort,
        userMessage: userMessage,
        variables: variables,
        files: files,
        messageIds: messageIds,
        viaTether: viaTether,
        authSnapshot: authSnapshot,
      );
    }
    await holdResponse?.future;
    if (answerSynchronously) {
      return ChatCompletionSession.jsonCompletion(
        messageId: responseMessageId!,
        conversationId: conversationId,
        jsonPayload: const <String, dynamic>{
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'message': <String, dynamic>{'content': 'one answer'},
            },
          ],
        },
      );
    }
    final count = messageIds?.length ?? 1;
    final taskIds = [for (var i = 0; i < count; i++) 'task-$i'];
    return ChatCompletionSession.taskSocket(
      messageId: responseMessageId!,
      sessionId: sessionIdOverride,
      conversationId: conversationId,
      taskId: taskIds.first,
      taskIds: taskIds,
    );
  }
}

/// A connected socket that hands every event to every handler of its chat, as
/// the real service does for handlers registered by conversation: it is the
/// streams themselves that must tell the answers of one chat apart.
class _GroupSocket extends SocketService {
  _GroupSocket({required this.chatId, bool connected = true})
    : _connected = connected,
      super(
        serverConfig: const ServerConfig(
          id: 'fan-out',
          name: 'Fan out',
          url: 'https://example.com',
        ),
      );

  /// The chat the events are for. A draft's chat is given its server id while
  /// the answers run, so a test moves this with it.
  String chatId;
  final bool _connected;
  final List<({String? chatId, String? messageId, SocketChatEventHandler handler})>
  handlers = [];

  @override
  bool get isConnected => _connected;

  @override
  String? get sessionId => _connected ? 'socket-a' : null;

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => _connected;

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
    final entry = (
      chatId: conversationId,
      messageId: messageId,
      handler: handler,
    );
    handlers.add(entry);
    return SocketEventSubscription(() => handlers.remove(entry));
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) => SocketEventSubscription(() {});

  void deliver(String messageId, String type, Map<String, dynamic> payload) {
    final event = <String, dynamic>{
      'chat_id': chatId,
      'message_id': messageId,
      'session_id': 'socket-a',
      'data': <String, dynamic>{'type': type, 'data': payload},
    };
    for (final entry in List.of(handlers)) {
      if (entry.chatId == chatId || entry.messageId == messageId) {
        entry.handler(event, null);
      }
    }
  }
}

/// A sync engine that never lands a pull and never drains, so what the chat
/// providers wrote stays exactly as admitted.
class _QuietSyncEngine extends _PersistingSyncEngine {
  _QuietSyncEngine(super.db, super.api) : super(landResponse: false);

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

/// An engine whose next [failPulls] reads of a chat fail, as an unreachable
/// server's would, and whose next [emptyPulls] after those read nothing, as
/// an engine not ready yet does; later reads return the chat.
class _FailingPullEngine extends _QuietSyncEngine {
  _FailingPullEngine(super.db, super.api);

  int failPulls = 0;
  int emptyPulls = 0;

  @override
  Future<Conversation?> pullChatNow(String requestedChatId) async {
    pulls += 1;
    if (failPulls > 0) {
      failPulls--;
      throw StateError('offline');
    }
    if (emptyPulls > 0) {
      emptyPulls--;
      return null;
    }
    return Conversation(
      id: requestedChatId,
      title: 'A',
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
      messages: const [],
    );
  }
}

/// An engine whose outbox drain fails, as an unreachable server or a closed
/// database would after a turn was already committed.
class _ThrowingDrainEngine extends _QuietSyncEngine {
  _ThrowingDrainEngine(super.db, super.api);

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    throw StateError('drain failed');
  }
}

/// The history of a rebuilt blob after a two-answer comparison: one user
/// message that names both answers, and each answer in its own column.
void _expectComparisonHistory(
  Map<String, dynamic> blob,
  List<ChatSendPlaceholderHandle> handles,
) {
  final ids = [for (final handle in handles) handle.assistantMessageId];
  final history = blob['history'] as Map<String, dynamic>;
  check(history['currentId']).equals(ids.first);
  final messages = history['messages'] as Map<String, dynamic>;
  final user = messages[handles.first.userMessageId] as Map<String, dynamic>;
  check(user['childrenIds']).isA<List<Object?>>().deepEquals(ids);
  check(user['models']).isA<List<Object?>>().deepEquals([
    'model-1',
    'model-1',
  ]);
  for (var index = 0; index < ids.length; index++) {
    final answer = messages[ids[index]] as Map<String, dynamic>;
    check(answer['parentId']).equals(handles.first.userMessageId);
    check(answer['modelIdx']).equals(index);
  }
}

/// The models the server lists, without asking one.
class _ListedModels extends Models {
  _ListedModels(this.listed);

  final List<Model> listed;

  @override
  Future<List<Model>> build() async => listed;

  /// The server lists [models] from now on.
  void offer(List<Model> models) => state = AsyncData<List<Model>>(models);
}

class _FixedEfforts extends LocalReasoningEfforts {
  _FixedEfforts(this.efforts);

  final Map<String, String> efforts;

  @override
  Map<String, String> build() => efforts;
}

/// An engine whose pull lands only the listed answers, as a server that has
/// finished some answers of a comparison and not others.
class _PartialLandingEngine extends _QuietSyncEngine {
  _PartialLandingEngine(super.db, super.api);

  List<String> landedIds = const [];

  /// The error the server saved on the answers it lands, if any.
  ChatMessageError? savedError;

  @override
  Future<Conversation?> pullChatNow(String requestedChatId) async {
    for (final id in landedIds) {
      final row = (await db.messagesDao.getMessage(requestedChatId, id))!;
      final content = savedError == null ? 'landed' : '';
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: id,
          chatId: requestedChatId,
          parentId: row.parentId,
          role: 'assistant',
          content: content,
          model: row.model,
          createdAt: row.createdAt,
          orderIndex: row.orderIndex,
          payload: <String, dynamic>{
            ...jsonDecode(row.payload) as Map<String, dynamic>,
            'content': content,
            'isStreaming': false,
            'done': true,
            if (savedError case final error?)
              'error': <String, dynamic>{'content': error.content},
          },
        ),
      );
    }
    return Conversation(
      id: requestedChatId,
      title: 'A',
      createdAt: DateTime.utc(2026, 7, 13),
      updatedAt: DateTime.utc(2026, 7, 13),
      messages: const [],
    );
  }
}

/// Counts how often auth is built, so a send that reloads it shows.
class _CountingAuthStateManager extends AuthStateManager {
  _CountingAuthStateManager(this.onBuild);

  final void Function() onBuild;

  @override
  Future<AuthState> build() async {
    onBuild();
    return const AuthState(status: AuthStatus.authenticated);
  }
}

/// The answers among [ids] that the transcript shows streaming at any of its
/// changes, from when this is made until [close]: a Stop's answers that
/// stream again only for a moment are caught, not only a final state.
final class _Streamed {
  _Streamed(ProviderContainer container, Iterable<String> ids) {
    final watched = ids.toSet();
    _subscription = container.listen<List<ChatMessage>>(
      chatMessagesProvider,
      (_, next) {
        for (final message in next) {
          if (watched.contains(message.id) && message.isStreaming) {
            this.ids.add(message.id);
          }
        }
      },
    );
  }

  final Set<String> ids = <String>{};
  late final ProviderSubscription<List<ChatMessage>> _subscription;

  void close() => _subscription.close();
}

/// Times out every request while waiting for its answer, as Dio does when a
/// server holds a completion past the time the request may wait.
final class _ReplyHeldPastItsWait implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async => throw DioException.receiveTimeout(
    timeout: options.receiveTimeout ?? Duration.zero,
    requestOptions: options,
  );

  @override
  void close({bool force = false}) {}
}
