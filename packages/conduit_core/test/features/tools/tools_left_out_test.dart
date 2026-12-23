import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_notices.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ferry = 'server:mcp:ferry';

/// A turn waiting in the outbox of chat-1 while another chat is open.
void main() {
  late AppDatabase db;
  late _Api api;
  late ProviderContainer container;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _Api();
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(true),
        activeConversationProvider.overrideWith(_Open.new),
        toolsListProvider.overrideWith(_Tools.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(toolsListProvider.future);
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'chat-1',
            title: 'Ferries',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
  });

  /// Sends a turn of chat-1; whether the server took it.
  Future<bool> send(String answer) async {
    for (final (id, role, order) in [
      ('q-$answer', 'user', 0),
      (answer, 'assistant', 1),
    ]) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: 'chat-1',
              role: role,
              content: role == 'user' ? 'When is the next ferry?' : '',
              createdAt: 1,
              orderIndex: order,
              parentId: Value(role == 'user' ? null : 'q-$answer'),
              payload: jsonEncode({'id': id, 'role': role, 'content': ''}),
            ),
          );
    }
    final runner = container.read(
      Provider<RequestCompletionRunner>(ChatRequestCompletionRunner.new),
    );
    final taken = api.taken = Completer<void>();
    final run = runner.run(
      chatId: 'chat-1',
      payload: RequestCompletionPayload(
        assistantMessageId: answer,
        model: 'model-1',
        toolIds: const [_ferry, 'plain'],
      ).toJson(),
    );
    // Waiting for the answer to land is not looked at here.
    await Future.any([
      taken.future,
      run.then<void>((_) {}, onError: (Object _) {}),
    ]);
    await pumpEventQueue();
    return taken.isCompleted;
  }

  void open(String id) =>
      (container.read(activeConversationProvider.notifier) as _Open).show(id);
  List<String> said() => container.read(openChatToolSignInNoticesProvider);

  test('the chat a message went from says which tool it went without: once '
      'the server took it, once, and only there', () async {
    api.refuses = true;
    check(await send('a1')).isFalse();
    check(container.read(toolSignInNoticesProvider)).isEmpty();

    api.refuses = false;
    check(await send('a2')).isTrue();
    check(api.toolIds).isNotNull().deepEquals(['plain']);
    check(said()).isEmpty();

    open('chat-1');
    check(said()).deepEquals(['Ferry desk']);
    container.read(toolSignInNoticesProvider.notifier).said();
    check(said()).isEmpty();

    open('chat-2');
    check(await send('a3')).isTrue();
    open('chat-1');
    check(said()).isEmpty();
  });

  _Tools tools() => container.read(toolsListProvider.notifier) as _Tools;

  test('a tool signed in to elsewhere since goes with the message: the server '
      'is asked before one is left out', () async {
    tools().signedInElsewhere = true;
    check(await send('a1')).isTrue();
    check(api.toolIds).isNotNull().deepEquals([_ferry, 'plain']);
    check(container.read(toolSignInNoticesProvider)).isEmpty();
    check(tools().reads).equals(1);

    // Signed in to all of them, nothing is asked.
    check(await send('a2')).isTrue();
    check(tools().reads).equals(1);
  });

  test(
    'a message sent before the tools are listed waits for the list',
    () async {
      final listed = Completer<List<Tool>>();
      tools().listed = listed.future;
      container.invalidate(toolsListProvider);
      api.settingsRead = () => listed.complete(_Tools.signedOut);
      check(await send('a1')).isTrue();
      check(api.toolIds).isNotNull().deepEquals(['plain']);
    },
  );

  test('a chat of its own does not take what another one\'s model wants', () {
    container.read(toolsLeftOffProvider.notifier).set(_Tools.signedOut);
    final scope = ChatSessionScope.open(container);
    addTearDown(scope.dispose);
    check(scope.container.read(toolsLeftOffProvider)).isEmpty();
  });
}

final class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat('chat-2');

  void show(String id) => state = _chat(id);

  static Conversation _chat(String id) => Conversation(
    id: id,
    title: id,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
}

final class _Tools extends ToolsList {
  static const signedOut = [
    Tool(id: _ferry, name: 'Ferry desk', needsSignIn: true),
    Tool(id: 'plain', name: 'Plain'),
  ];

  Future<List<Tool>> listed = Future.value(signedOut);
  bool signedInElsewhere = false;
  int reads = 0;

  @override
  Future<List<Tool>> build() => listed;

  @override
  Future<void> refresh() async {
    reads++;
    state = AsyncData([
      for (final tool in signedOut)
        tool.copyWith(needsSignIn: tool.needsSignIn && !signedInElsewhere),
    ]);
  }
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://chat.example',
        ),
        workerManager: WorkerManager(),
      );

  bool refuses = false;
  void Function()? settingsRead;
  Completer<void> taken = Completer<void>();
  List<String>? toolIds;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    settingsRead?.call();
    return const {};
  }

  @override
  Future<ChatCompletionSession> sendMessageSession({
    required List<Map<String, dynamic>> messages,
    required String model,
    String? conversationId,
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
    if (refuses) throw StateError('unreachable');
    taken.complete();
    this.toolIds = toolIds;
    return ChatCompletionSession.jsonCompletion(
      messageId: responseMessageId!,
      conversationId: conversationId,
      jsonPayload: const {
        'choices': [
          {
            'message': {'content': 'At ten.'},
          },
        ],
      },
    );
  }
}
