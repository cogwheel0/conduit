import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:dio/dio.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:conduit_core/conduit_core.dart';

import '../../../support/openwebui_session_tokens.dart';

part 'hermes_session_provenance_fakes.dart';

part 'support/hermes_session_read_back_tests.dart';

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _FixedHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
    sessionKey: 'memory',
  );

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _RecordingHermesApi extends HermesApiService {
  _RecordingHermesApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  var createSessionCalls = 0;
  final List<String?> sessionIds = <String?>[];
  final List<String?> previousResponseIds = <String?>[];
  final List<List<Map<String, dynamic>>?> conversationHistories =
      <List<Map<String, dynamic>>?>[];

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'fresh-session-${++createSessionCalls}';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    sessionIds.add(sessionId);
    previousResponseIds.add(previousResponseId);
    conversationHistories.add(conversationHistory);
    return 'run-${sessionIds.length}';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream<HermesRunEvent>.value(const HermesRunDone());
}

/// A REST copy whose first attachment starts a Responses chain: Hermes
/// answers it in a new session holding only that turn.
final class _ChainingHermesApi extends HermesApiService {
  final List<String?> previousResponseIds = [];
  final List<String> deletedSessions = [];

  /// When set, reading the copy's own turns fails.
  bool failReads = false;

  /// The copy's own turns, when not the default two.
  List<Map<String, dynamic>>? ownTurns;

  _ChainingHermesApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    previousResponseIds.add(previousResponseId);
    return HermesResponseStream(
      events: Stream<HermesRunEvent>.value(const HermesRunDone()),
      sessionId: 'chain-2',
    );
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async => failReads
      ? throw StateError('unreachable')
      : id == 'copy-1'
      ? ownTurns ??
            const [
              {'id': 'own-1', 'role': 'user', 'content': 'Which shelf?'},
              {'id': 'own-2', 'role': 'assistant', 'content': 'The top one.'},
            ]
      : const [];

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    deletedSessions.add(id);
  }
}

/// Sends nothing.
final class _IdleSync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

/// Hands each chat deleted on the server to [onDelete].
final class _DeletingApi extends ApiService {
  _DeletingApi(this.onDelete)
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://owui.example',
        ),
        workerManager: WorkerManager(),
      );

  final void Function(String id) onDelete;

  @override
  Future<void> deleteConversation(String id) async => onDelete(id);
}

ChatMessage _assistant(
  String id, {
  String content = '',
  bool streaming = false,
  Map<String, dynamic>? metadata,
}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: content,
  timestamp: DateTime.utc(2026, 7, 14),
  isStreaming: streaming,
  metadata: metadata,
);

Conversation _openWebUiConversation(
  String id,
  List<ChatMessage> messages, {
  Map<String, dynamic> metadata = const <String, dynamic>{},
}) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Server chat',
    createdAt: DateTime.utc(2026, 7, 14),
    updatedAt: DateTime.utc(2026, 7, 14),
    messages: messages,
    metadata: metadata,
  ),
  ChatStorageKind.openWebUi,
);

ProviderContainer _container(
  _RecordingHermesApi service, {
  ApiService? api,
  AppDatabase? stored,
  List<Override> overrides = const [],
}) => ProviderContainer(
  overrides: [
    ...overrides,
    openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
    appDatabaseProvider.overrideWith((ref) {
      if (stored != null) return stored;
      final database = AppDatabase(NativeDatabase.memory());
      ref.onDispose(() => unawaited(database.close()));
      return database;
    }),
    apiServiceProvider.overrideWithValue(api),
    socketServiceProvider.overrideWithValue(null),
    hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
    hermesApiServiceProvider.overrideWithValue(service),
  ],
);

String _connectionIdentity(ProviderContainer container) =>
    HermesLocalDocumentTrustStore.connectionIdentity(
      endpointIdentity: HermesConfigController.connectionEndpoint(
        'https://hermes.example',
      )!,
      principalId: container
          .read(hermesConfigProvider.notifier)
          .documentTrustPrincipalId(),
    );

Future<void> _dispatch(
  ProviderContainer container, {
  required Conversation conversation,
  required ChatMessage history,
  String placeholderId = 'placeholder',
}) async {
  final placeholder = _assistant(
    placeholderId,
    streaming: true,
    metadata: const <String, dynamic>{'transport': kHermesTransport},
  );
  final active = conversation.copyWith(messages: <ChatMessage>[placeholder]);
  container.read(activeConversationProvider.notifier).set(active);
  container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
    placeholder,
  ]);
  await dispatchHermesRunFromChatForTest(
    container,
    assistantMessageId: placeholder.id,
    assistantSeed: placeholder,
    input: 'continue',
    existingMessages: <ChatMessage>[history],
  );
}

void main() {
  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  ProviderContainer copyContainer(
    _ChainingHermesApi service,
    HermesCopiedHistoryStore copiedHistory,
  ) {
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesCopiedHistoryStoreProvider.overrideWithValue(copiedHistory),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// A copy with its earlier messages saved, open in the chat, and a turn
  /// that moves it to a new Responses chain; answers its placeholder.
  /// [earlier] is a reply already in the chat, which the turn chains from.
  Future<ChatMessage> runCopyTurn(
    _ChainingHermesApi service,
    HermesCopiedHistoryStore copiedHistory,
    ProviderContainer container, {
    ChatMessage? earlier,
    Future<void> Function()? beforeTurn,
  }) async {
    await copiedHistory.save(
      connectionIdentity: _connectionIdentity(container),
      sessionId: 'copy-1',
      messages: const [
        {'id': 'earlier-1', 'role': 'user', 'content': 'Sort the books.'},
      ],
    );
    final placeholder = _assistant(
      'placeholder',
      streaming: true,
      metadata: const <String, dynamic>{'transport': kHermesTransport},
    );
    final shown = <ChatMessage>[?earlier, placeholder];
    container
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_copy-1',
              title: 'Copy',
              createdAt: DateTime.utc(2026, 7, 14),
              updatedAt: DateTime.utc(2026, 7, 14),
              messages: shown,
              metadata: const <String, dynamic>{
                'backend': 'hermes',
                'hermesSessionId': 'copy-1',
              },
            ),
          ),
        );
    container.read(chatMessagesProvider.notifier).setMessages(shown);
    await beforeTurn?.call();
    await dispatchHermesRunFromChatForTest(
      container,
      assistantMessageId: placeholder.id,
      assistantSeed: placeholder,
      input: 'Here is the shelf photo.',
      existingMessages: <ChatMessage>[?earlier],
      responseInput: HermesChatInput.text('Here is the shelf photo.'),
      // A first turn replays no history; a later one chains from [earlier].
      responseHistory: earlier == null ? const <Map<String, dynamic>>[] : null,
    );
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    return container.read(chatMessagesProvider).last;
  }

  test('a copy moved to a Responses chain keeps earlier messages', () async {
    final service = _ChainingHermesApi();
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final copiedHistory = HermesCopiedHistoryStore(database);
    final container = copyContainer(service, copiedHistory);

    await runCopyTurn(service, copiedHistory, container);

    final carried = await copiedHistory.load(
      connectionIdentity: _connectionIdentity(container),
      sessionId: 'chain-2',
    );
    check(
      carried?.map((message) => message['content']).toList(),
    ).isNotNull().deepEquals([
      'Sort the books.',
      'Which shelf?',
      'The top one.',
    ]);
  });

  // When the copy's own turns could not be read, nothing was carried, and
  // the new session lost the earlier messages too.
  test('a copy whose own turns cannot be read still carries the earlier '
      'ones', () async {
    final service = _ChainingHermesApi()..failReads = true;
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final copiedHistory = HermesCopiedHistoryStore(database);
    final container = copyContainer(service, copiedHistory);

    await runCopyTurn(service, copiedHistory, container);

    final carried = await copiedHistory.load(
      connectionIdentity: _connectionIdentity(container),
      sessionId: 'chain-2',
    );
    check(
      carried?.map((message) => message['content']).toList(),
    ).isNotNull().deepEquals(['Sort the books.']);
  });

  // A carry that could not be saved was only logged: the chat moved to the
  // new session, which reopened without the copy's earlier messages.
  test('a copy whose earlier messages cannot follow it stays where they are',
      () async {
    final service = _ChainingHermesApi();
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final copiedHistory = HermesCopiedHistoryStore(database);
    final container = copyContainer(service, copiedHistory);

    final reply = await runCopyTurn(
      service,
      copiedHistory,
      container,
      // Saving them for the new session is the step that fails.
      beforeTurn: () => database.customStatement(
        'CREATE TRIGGER refuse_new_copy BEFORE INSERT ON app_cache '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      ),
    );

    check(reply.error).isNotNull();
    check(service.deletedSessions).deepEquals(['chain-2']);
    check(
      container.read(activeConversationProvider)?.metadata['hermesSessionId'],
    ).equals('copy-1');
    check(
      await copiedHistory.load(
        connectionIdentity: _connectionIdentity(container),
        sessionId: 'copy-1',
      ),
    ).isNotNull();
  });

  // A copy's own message over the bound left nothing to keep, and the new
  // session reopened without even the earlier messages.
  test('a copy whose own turns are too large still carries the earlier ones',
      () async {
    final service = _ChainingHermesApi()
      ..ownTurns = [
        {'id': 'own-1', 'role': 'user', 'content': 'Which shelf?'},
        {
          'id': 'own-2',
          'role': 'assistant',
          'content': 'x' * (HermesCopiedHistoryStore.maxCopyBytes + 1),
        },
      ];
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final copiedHistory = HermesCopiedHistoryStore(database);
    final container = copyContainer(service, copiedHistory);

    final reply = await runCopyTurn(service, copiedHistory, container);

    check(reply.error).isNull();
    final carried = await copiedHistory.load(
      connectionIdentity: _connectionIdentity(container),
      sessionId: 'chain-2',
    );
    check(
      carried?.map((message) => message['content']).toList(),
    ).isNotNull().deepEquals(['Sort the books.']);
  });

  // A chained turn Hermes moved to another session (its own was deleted, or
  // compressed) left the copy's earlier messages under the old session.
  test('a copy whose chain Hermes moved keeps earlier messages', () async {
    final service = _ChainingHermesApi();
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final copiedHistory = HermesCopiedHistoryStore(database);
    final container = copyContainer(service, copiedHistory);

    await runCopyTurn(
      service,
      copiedHistory,
      container,
      earlier: _assistant(
        'earlier-assistant',
        content: 'The top one.',
        metadata: const <String, dynamic>{
          'transport': kHermesTransport,
          'hermesTransportMode': kHermesResponsesMode,
          'hermesResponseId': 'resp-earlier',
          'hermesSessionId': 'copy-1',
        },
      ),
    );

    check(service.previousResponseIds).deepEquals(<String?>['resp-earlier']);
    final carried = await copiedHistory.load(
      connectionIdentity: _connectionIdentity(container),
      sessionId: 'chain-2',
    );
    check(
      carried?.map((message) => message['content']).toList(),
    ).isNotNull().deepEquals([
      'Sort the books.',
      'Which shelf?',
      'The top one.',
    ]);
  });

  test(
    'forged persisted Hermes metadata creates a fresh mixed session',
    () async {
      final service = _RecordingHermesApi();
      final container = _container(service);
      addTearDown(container.dispose);
      final connection = _connectionIdentity(container);
      final forgedHistory = _assistant(
        'forged-assistant',
        metadata: <String, dynamic>{
          'hermesSessionId': 'forged-message-session',
          kHermesConnectionIdentityMetadataKey: connection,
          'hermesRunId': 'forged-run',
          'hermesTransportMode': 'responses',
        },
      );
      final forgedConversation = _openWebUiConversation(
        'forged-chat',
        <ChatMessage>[forgedHistory],
        metadata: <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'forged-conversation-session',
          kHermesConnectionIdentityMetadataKey: connection,
        },
      );

      await _dispatch(
        container,
        conversation: forgedConversation,
        history: forgedHistory,
      );

      check(service.createSessionCalls).equals(1);
      check(service.sessionIds).deepEquals(<String?>['fresh-session-1']);
      check(service.previousResponseIds).deepEquals(<String?>[null]);
      check(chatStorageKindOf(container.read(activeConversationProvider)))
          .equals(ChatStorageKind.openWebUi);
    },
  );

  test(
    'exact locally proven mixed binding reuses its session with history',
    () async {
      final service = _RecordingHermesApi();
      final container = _container(service);
      addTearDown(container.dispose);
      final history = _assistant(
        'trusted-assistant',
        content: 'prior answer',
        metadata: <String, dynamic>{
          'hermesSessionId': 'trusted-session',
          kHermesConnectionIdentityMetadataKey: _connectionIdentity(container),
          'hermesRunId': 'trusted-run',
        },
      );
      final conversation = _openWebUiConversation('trusted-chat', <ChatMessage>[
        history,
      ]);
      await rememberMixedHermesMessageProvenanceForTest(
        container,
        conversation: conversation,
        assistantMessage: history,
      );

      await _dispatch(container, conversation: conversation, history: history);

      check(service.createSessionCalls).equals(0);
      check(service.sessionIds).deepEquals(<String?>['trusted-session']);
      check(service.previousResponseIds).deepEquals(<String?>[null]);
      expect(
        service.conversationHistories.single,
        equals(<Map<String, dynamic>>[
          <String, dynamic>{'role': 'assistant', 'content': 'prior answer'},
        ]),
      );
    },
  );

  _readBackTests();

  // A reopened mixed chat finds its session by the stored binding, never by
  // the reply's server-held metadata alone.
  test('a reopened mixed chat names only its locally bound session', () async {
    final service = _RecordingHermesApi();
    final container = _container(service);
    addTearDown(container.dispose);
    ChatMessage reply(String id, String session) => _assistant(
      id,
      content: 'prior answer',
      metadata: <String, dynamic>{
        'hermesSessionId': session,
        kHermesConnectionIdentityMetadataKey: _connectionIdentity(container),
        'hermesRunId': 'run-$id',
      },
    );
    final trusted = reply('trusted-assistant', 'trusted-session');
    final conversation = _openWebUiConversation('trusted-chat', <ChatMessage>[
      trusted,
    ]);
    await rememberMixedHermesMessageProvenanceForTest(
      container,
      conversation: conversation,
      assistantMessage: trusted,
    );
    container.read(activeConversationProvider.notifier).set(conversation);
    container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
      trusted,
    ]);

    check(
      container.read(hermesTrustedMixedSessionProvider),
    ).equals('trusted-session');

    container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
      _readBack(trusted),
    ]);
    check(
      container.read(hermesTrustedMixedSessionProvider),
    ).equals('trusted-session');

    // A reply the server wrote, naming another session.
    final forged = reply('forged-assistant', 'forged-session');
    for (final forgery in [forged, _readBack(forged)]) {
      container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
        trusted,
        forgery,
      ]);
      check(container.read(hermesTrustedMixedSessionProvider)).isNull();
    }
  });

  test('deleting a mixed chat forgets its bound session before the server '
      'delete', () async {
    final deletes = <String>[];
    late final ProviderContainer container;
    String? trustedSession() {
      container.invalidate(hermesTrustedMixedSessionProvider);
      return container.read(hermesTrustedMixedSessionProvider);
    }

    container = _container(
      _RecordingHermesApi(),
      api: _DeletingApi(
        (id) => deletes.add('$id, trusted ${trustedSession()}'),
      ),
    );
    addTearDown(container.dispose);
    final bound = _assistant(
      'bound-assistant',
      content: 'prior answer',
      metadata: <String, dynamic>{
        'hermesSessionId': 'bound-session',
        kHermesConnectionIdentityMetadataKey: _connectionIdentity(container),
        'hermesRunId': 'bound-run',
      },
    );
    final conversation = _openWebUiConversation('bound-chat', <ChatMessage>[
      bound,
    ]);
    await rememberMixedHermesMessageProvenanceForTest(
      container,
      conversation: conversation,
      assistantMessage: bound,
    );
    container.read(activeConversationProvider.notifier).set(conversation);
    container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
      bound,
    ]);
    check(trustedSession()).equals('bound-session');

    // Named by id alone, as the Mac asks for it.
    await deleteConversation(container, 'bound-chat');

    check(deletes).deepEquals(<String>['bound-chat, trusted null']);
  });

  test('deleting a mixed chat revokes its proofs under every key its owner '
      'kept them, and no other server\'s', () async {
    final token = sessionToken(user: 'user-a', session: 'session-a');
    final marker = openWebUiAccountOwnerMarker(
      token: token,
      userId: 'user-a',
    )!;
    await const PreferencesOpenWebUiAccountOwnerMarkerStore().write(
      'server-a',
      marker,
    );
    String owner(String server, String user, String key) =>
        HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
          serverId: server,
          userId: user,
          tokenFingerprint: key,
        );
    final bySession = owner('server-a', 'user-a', marker.sessionFingerprint!);
    // A build before Open WebUI 0.14.2's renewed sessions kept it here.
    final byToken = owner('server-a', 'user-a', marker.tokenFingerprint);
    final otherServer = owner('server-b', 'user-b', 'server-b-digest');
    Future<void> remember(String identity, String chat) =>
        HermesMixedSessionBindingTrustStore.remember(
          storageAccountIdentity: identity,
          conversationId: chat,
          assistantMessageId: 'reply-1',
          sessionId: 'hermes-session-1',
          connectionIdentity: 'connection-1',
        );
    bool trusted(String identity, String chat) =>
        HermesMixedSessionBindingTrustStore.trusts(
          storageAccountIdentity: identity,
          conversationId: chat,
          assistantMessageId: 'reply-1',
          sessionId: 'hermes-session-1',
          connectionIdentity: 'connection-1',
        );
    await remember(byToken, 'shared-chat');
    await remember(bySession, 'shared-chat');
    await remember(otherServer, 'shared-chat');
    await remember(bySession, 'kept-chat');
    final databases = DatabaseManager(
      openDatabase: (_) => AppDatabase(NativeDatabase.memory()),
    );
    addTearDown(databases.closeAll);
    final database = databases.openForServerId('server-a');
    await database.chatsDao.upsertEnvelopeStub(
      id: 'shared-chat',
      title: 'Tides',
      createdAt: 1,
      updatedAt: 1,
    );
    final container = _container(
      _RecordingHermesApi(),
      api: _DeletingApi((_) {}),
      stored: database,
      overrides: [
        databaseManagerProvider.overrideWithValue(databases),
        syncEngineProvider.overrideWith(_IdleSync.new),
        authTokenProvider3.overrideWithValue(token),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-a',
            username: 'user-a',
            email: 'user-a@example.test',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await deleteConversation(container, 'shared-chat');
    check((await database.chatsDao.getChat('shared-chat'))!.deleted).isTrue();
    // What is kept on the device, as a build before reads it.
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();

    check(trusted(bySession, 'shared-chat')).isFalse();
    check(trusted(byToken, 'shared-chat')).isFalse();
    check(trusted(otherServer, 'shared-chat')).isTrue();
    check(trusted(bySession, 'kept-chat')).isTrue();
  });

  test('copied proven metadata is not reusable in another OWUI chat', () async {
    final service = _RecordingHermesApi();
    final container = _container(service);
    addTearDown(container.dispose);
    final copied = _assistant(
      'copied-assistant',
      metadata: <String, dynamic>{
        'hermesSessionId': 'copied-session',
        kHermesConnectionIdentityMetadataKey: _connectionIdentity(container),
        'hermesRunId': 'copied-run',
      },
    );
    final source = _openWebUiConversation('source-chat', <ChatMessage>[copied]);
    await rememberMixedHermesMessageProvenanceForTest(
      container,
      conversation: source,
      assistantMessage: copied,
    );
    final destination = _openWebUiConversation(
      'destination-chat',
      <ChatMessage>[copied],
    );

    await _dispatch(container, conversation: destination, history: copied);

    check(service.createSessionCalls).equals(1);
    check(service.sessionIds).deepEquals(<String?>['fresh-session-1']);
    check(service.previousResponseIds).deepEquals(<String?>[null]);
  });

  group('mixed chat bound to another saved connection', () {
    const otherId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
    const otherPrincipal = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
    final otherIdentity = HermesLocalDocumentTrustStore.connectionIdentity(
      endpointIdentity: HermesConfigController.connectionEndpoint(
        'https://other.example',
      )!,
      principalId: otherPrincipal,
    );

    Future<
      ({
        ProviderContainer container,
        _SwitchableHermesConfig config,
        List<String> asked,
        _RecordingHermesApi service,
      })
    >
    bind({
      required bool accept,
      required String connectionIdentity,
      bool activeAnswers = true,
      bool otherAnswers = false,
      Future<bool> Function()? prompt,
      String? goneModel,
      ApiService? api,
    }) async {
      final asked = <String>[];
      late _SwitchableHermesConfig config;
      final service = _RecordingHermesApi();
      final container = ProviderContainer(
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWith((ref) {
            final database = AppDatabase(NativeDatabase.memory());
            ref.onDispose(() => unawaited(database.close()));
            return database;
          }),
          apiServiceProvider.overrideWithValue(api),
          if (api != null) isAuthenticatedProvider2.overrideWithValue(true),
          socketServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(
            () => config = _SwitchableHermesConfig(
              HermesConnectionProfile(
                id: otherId,
                name: 'Other agent',
                baseUrl: 'https://other.example',
                documentTrustPrincipalId: otherPrincipal,
              ),
            ),
          ),
          hermesConnectionSwitchPromptProvider.overrideWithValue((
            name, {
            required removed,
            required withoutHistory,
            required chatId,
          }) async {
            asked.add(name);
            return prompt == null ? accept : prompt();
          }),
          // Switched to the other saved connection, that one answers when
          // [otherAnswers]; until then, the active one when [activeAnswers].
          hermesApiServiceProvider.overrideWith(
            (ref) => (ref.watch(_switchedProvider) ? otherAnswers : activeAnswers)
                ? service
                : null,
          ),
          if (goneModel == null)
            selectedModelProvider.overrideWith(_SelectedHermesModel.new)
          else ...[
            modelsProvider.overrideWith(_NoModels.new),
            hermesDesktopModelsProvider.overrideWith((ref) async => const []),
            // What the active connection offers.
            defaultModelProvider.overrideWith(
              (ref) async => hermesSyntheticModel(),
            ),
          ],
          reviewerModeProvider.overrideWithValue(false),
          webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
          codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
        ],
      );
      container.read(hermesConfigProvider);
      config.onSwitch ??= () =>
          container.read(_switchedProvider.notifier).state = true;
      final history = _assistant(
        'bound-assistant',
        metadata: <String, dynamic>{
          'hermesSessionId': 'other-session',
          kHermesConnectionIdentityMetadataKey: connectionIdentity,
          'hermesRunId': 'other-run',
        },
      );
      final conversation = _openWebUiConversation('bound-chat', <ChatMessage>[
        history,
      ]).copyWith(model: goneModel);
      await rememberMixedHermesMessageProvenanceForTest(
        container,
        conversation: conversation,
        assistantMessage: history,
      );
      container.read(activeConversationProvider.notifier).set(conversation);
      container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
        history,
      ]);
      return (
        container: container,
        config: config,
        asked: asked,
        service: service,
      );
    }

    // A caller that checks what the send takes ([durableSend]'s
    // onContextTaken) sees the tray as it is once the offer is answered,
    // and refusing there writes nothing.
    test('a send takes the context as it stands after the offer', () async {
      final asking = Completer<void>();
      final answer = Completer<bool>();
      final bound = await bind(
        accept: false,
        connectionIdentity: otherIdentity,
        prompt: () {
          asking.complete();
          return answer.future;
        },
      );
      addTearDown(bound.container.dispose);
      final before = bound.container.read(chatMessagesProvider);
      List<String>? taken;

      final sending = durableSend(
        bound.container,
        'for the bound chat',
        null,
        onContextTaken: (context) {
          taken = [for (final attachment in context) attachment.id];
          throw StateError('refused by the caller');
        },
      );
      // Attached while the offer waits for an answer.
      await asking.future;
      bound.container
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-late', displayName: 'Late notes');
      answer.complete(false);

      await check(sending).throws<StateError>();
      check(taken).isNotNull().deepEquals(<String>['note-late']);
      check(bound.container.read(chatMessagesProvider)).deepEquals(before);
      check(bound.service.sessionIds).isEmpty();
    });

    test('offers to switch, and switches when accepted', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
      );
      addTearDown(bound.container.dispose);

      await offerHermesConnectionSwitchForMixedChatForTest(bound.container);

      check(bound.asked).deepEquals(<String>['Other agent']);
      check(bound.config.switchedTo).deepEquals(<String>[otherId]);
    });

    // The switch is offered in a chat the account's server keeps, the earlier
    // messages are asked about in one it has not been sent: never both.
    test('a temporary chat asks only about its earlier messages', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
        api: _DeletingApi((_) {}),
      );
      final container = bound.container;
      addTearDown(container.dispose);
      final pick = container.read(selectedModelProvider.notifier);
      final hermes = container.read(selectedModelProvider);
      Future<void> prepared([EarlierMessagesYes? yes]) async =>
          prepareChatTurnBackend(container, agreed: yes);
      final open = container.read(activeConversationProvider.notifier);
      // The same Hermes answer of the other connection is in it.
      open.set(
        container
            .read(activeConversationProvider)!
            .copyWith(id: 'local:mixed', metadata: const {'backend': 'direct'}),
      );
      await check(prepared()).throws<EarlierMessagesNotSent>();
      check(bound.asked).isEmpty();
      pick.set(const Model(id: 'harbor', name: 'Harbor'));
      late final EarlierMessages earlier;
      await check(prepared()).throws<EarlierMessagesNotSent>(
        (it) => it.has((e) => earlier = e.earlier, 'earlier').isNotNull(),
      );
      // Agreed to, with the Hermes model picked again since.
      pick.set(hermes);
      await prepared(EarlierMessagesYes(earlier));
      check([...bound.asked, ...bound.config.switchedTo]).isEmpty();
    });

    test('does not send into a chat opened during the switch', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
      );
      addTearDown(bound.container.dispose);
      bound.config.onSwitch = () => bound.container
          .read(activeConversationProvider.notifier)
          .set(_openWebUiConversation('opened-chat', const <ChatMessage>[]));

      await check(
        sendMessageWithContainer(bound.container, 'for the bound chat', null),
      ).throws<StateError>();

      check(bound.config.switchedTo).deepEquals(<String>[otherId]);
      check(
        bound.container.read(activeConversationProvider)?.id,
      ).equals('opened-chat');
      check(
        bound.container.read(chatMessagesProvider).map((m) => m.content),
      ).not((it) => it.contains('for the bound chat'));
      check(bound.service.sessionIds).isEmpty();
    });

    test('does not send as another account that has a chat of the same id '
        'open by the time the switch is answered', () async {
      late ProviderContainer container;
      final bound = await bind(
        accept: false,
        connectionIdentity: otherIdentity,
        prompt: () async {
          final chat = container.read(activeConversationProvider);
          container.invalidate(appDatabaseProvider);
          container.read(activeConversationProvider.notifier).set(null);
          container.read(activeConversationProvider.notifier).set(chat);
          return false;
        },
      );
      container = bound.container;
      addTearDown(container.dispose);

      await check(
        sendMessageWithContainer(container, 'for the bound chat', null),
      ).throws<ChatSendNotSent>();

      check(bound.asked).deepEquals(<String>['Other agent']);
      check(bound.service.sessionIds).isEmpty();
    });

    // The saved connection that owns the chat's session may answer where the
    // active one cannot: the switch is offered before the send is refused.
    test('a send is offered the switch though the active connection cannot '
        'answer', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
        activeAnswers: false,
      );
      addTearDown(bound.container.dispose);

      try {
        await durableSend(bound.container, 'for the bound chat', null);
      } on Object {
        // What the send meets after the switch is not this test's question.
      }

      check(bound.asked).deepEquals(<String>['Other agent']);
      check(bound.config.switchedTo).deepEquals(<String>[otherId]);
    });

    for (final late in [false, true]) {
      test('a switch accepted does not happen once the turn is no longer '
          'wanted${late ? ', though only while it waits its turn' : ''}',
          () async {
        var wanted = true;
        final bound = await bind(
          accept: true,
          connectionIdentity: otherIdentity,
          activeAnswers: false,
          prompt: () async {
            wanted = late;
            return true;
          },
        );
        addTearDown(bound.container.dispose);
        bound.config.beforeSwitch = () => wanted = false;

        await check(
          prepareChatTurnBackend(bound.container, wanted: () => wanted)!,
        ).throws<ChatSendNotSent>();

        check(bound.asked).deepEquals(<String>['Other agent']);
        check(bound.config.switchedTo).isEmpty();
      });
    }

    test('a switch that fails sends nothing', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
      );
      addTearDown(bound.container.dispose);
      bound.config.failsToSwitch = true;
      final before = bound.container.read(chatMessagesProvider);

      await check(
        durableSend(bound.container, 'for the bound chat', null),
      ).throws<ChatSendNotSent>();

      check(bound.service.sessionIds).isEmpty();
      check(bound.container.read(chatMessagesProvider)).deepEquals(before);
    });

    for (final (what, accept) in [
      ('address', true),
      ('address', false),
      ('name', true),
    ]) {
      test('a connection whose $what is edited while it is offered is '
          '${what == 'name' ? 'asked about again' : 'not the one agreed to'}, '
          '${accept ? 'a yes' : 'a no'}', () async {
        late _SwitchableHermesConfig config;
        var answers = 0;
        final bound = await bind(
          accept: accept,
          connectionIdentity: otherIdentity,
          prompt: () async {
            if (answers++ == 0) {
              config.other = config.other.copyWith(
                name: what == 'name' ? 'Renamed agent' : null,
                baseUrl: what == 'address' ? 'https://moved.example' : null,
              );
            }
            return accept;
          },
        );
        config = bound.config;
        addTearDown(bound.container.dispose);

        final sending = durableSend(
          bound.container,
          'for the bound chat',
          null,
        );
        if (what == 'name') {
          await sending.then<void>((_) {}, onError: (Object _) {});
          check(bound.asked).deepEquals(['Other agent', 'Renamed agent']);
          check(bound.config.switchedTo).deepEquals([otherId]);
        } else if (accept) {
          await check(sending).throws<ChatSendNotSent>();
          check(bound.config.switchedTo).isEmpty();
          check(bound.service.sessionIds).isEmpty();
        } else {
          await sending.then<void>((_) {}, onError: (Object _) {});
          check(bound.asked).deepEquals(['Other agent']);
          check(bound.config.switchedTo).isEmpty();
        }
      });
    }

    test('a send is offered the switch once, though the active connection has '
        'not the chat\'s model', () async {
      final bound = await bind(
        accept: false,
        connectionIdentity: otherIdentity,
        goneModel: hermesDesktopModel(
          modelId: 'there',
          name: 'There',
          provider: 'p',
        ).id,
      );
      addTearDown(bound.container.dispose);

      await check(
        durableSend(bound.container, 'for the bound chat', null),
      ).throws<ChatBackendNotReadyException>();

      check(bound.asked).deepEquals(<String>['Other agent']);
    });

    // Declined, the send stays on the active connection: one that cannot
    // answer refuses it before anything is written.
    test('a declined switch on a connection that cannot answer writes '
        'nothing', () async {
      final bound = await bind(
        accept: false,
        connectionIdentity: otherIdentity,
        activeAnswers: false,
      );
      addTearDown(bound.container.dispose);
      final before = bound.container.read(chatMessagesProvider);

      await check(
        durableSend(bound.container, 'for the bound chat', null),
      ).throws<ChatBackendNotReadyException>();

      check(bound.asked).deepEquals(<String>['Other agent']);
      check(bound.config.switchedTo).isEmpty();
      check(bound.container.read(chatMessagesProvider)).deepEquals(before);
    });

    // A regenerate in an Open WebUI chat runs through that chat, whatever
    // the composer holds: it is offered no Hermes connection, and is asked
    // of the chat's server.
    test('a regenerate is asked of the chat\'s own server', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
        activeAnswers: false,
      );
      addTearDown(bound.container.dispose);
      final shown = [
        ChatMessage(
          id: 'bound-question',
          role: 'user',
          content: 'Count the herons',
          timestamp: DateTime.utc(2026, 11, 2),
        ),
        ...bound.container.read(chatMessagesProvider),
      ];
      bound.container.read(chatMessagesProvider.notifier).setMessages(shown);

      await check(
        regenerateHistoricalMessageById(bound.container, 'bound-assistant'),
      ).throws<ChatBackendNotReadyException>(
        (it) => it
            .has((error) => error.reason, 'reason')
            .equals(ChatBackendNotReady.openWebUiSignedOut),
      );
      check(bound.asked).isEmpty();
      check(bound.container.read(chatMessagesProvider)).deepEquals(shown);
    });

    // An edit resends through the same offer, before the transcript is cut.
    group('an edit', () {
      final question = ChatMessage(
        id: 'bound-question',
        role: 'user',
        content: 'Count the herons',
        timestamp: DateTime.utc(2026, 11, 2),
      );

      test('is offered the switch and, accepted, resends on that connection',
          () async {
        final bound = await bind(
          accept: true,
          connectionIdentity: otherIdentity,
          activeAnswers: false,
          otherAnswers: true,
        );
        addTearDown(bound.container.dispose);
        final shown = bound.container.read(chatMessagesProvider);
        bound.container.read(chatMessagesProvider.notifier).setMessages([
          question,
          ...shown,
        ]);

        // No store keeps this chat, so the page is as it was once the resend
        // has failed: what it showed meanwhile says that it was sent.
        final sent = <String>{};
        bound.container.listen(
          chatMessagesProvider,
          (_, messages) => sent.addAll(messages.map((m) => m.content)),
        );
        try {
          await resendEditedUserMessage(
            bound.container,
            messageId: 'bound-question',
            newText: 'Count the egrets',
          );
        } on Object {
          // What the run meets after the resend is not this test's question.
        }

        check(bound.asked).deepEquals(<String>['Other agent']);
        check(bound.config.switchedTo).deepEquals(<String>[otherId]);
        check(sent).contains('Count the egrets');
      });

      test('unchanged, is offered nothing and does nothing', () async {
        final bound = await bind(
          accept: true,
          connectionIdentity: otherIdentity,
          activeAnswers: false,
        );
        addTearDown(bound.container.dispose);
        final shown = [question, ...bound.container.read(chatMessagesProvider)];
        bound.container.read(chatMessagesProvider.notifier).setMessages(shown);

        check(
          await resendEditedUserMessage(
            bound.container,
            messageId: 'bound-question',
            newText: question.content,
          ),
        ).isFalse();
        check(bound.asked).isEmpty();
        check(bound.container.read(chatMessagesProvider)).deepEquals(shown);
      });

      test('declined on a connection that cannot answer, leaves the '
          'transcript as it was', () async {
        final bound = await bind(
          accept: false,
          connectionIdentity: otherIdentity,
          activeAnswers: false,
        );
        addTearDown(bound.container.dispose);
        final shown = [question, ...bound.container.read(chatMessagesProvider)];
        bound.container.read(chatMessagesProvider.notifier).setMessages(shown);

        await check(
          resendEditedUserMessage(
            bound.container,
            messageId: 'bound-question',
            newText: 'Count the egrets',
          ),
        ).throws<ChatBackendNotReadyException>();

        check(bound.asked).deepEquals(<String>['Other agent']);
        check(bound.container.read(chatMessagesProvider)).deepEquals(shown);
      });
    });

    test('keeps the active connection when declined', () async {
      final bound = await bind(
        accept: false,
        connectionIdentity: otherIdentity,
      );
      addTearDown(bound.container.dispose);

      await offerHermesConnectionSwitchForMixedChatForTest(bound.container);

      check(bound.asked).deepEquals(<String>['Other agent']);
      check(bound.config.switchedTo).isEmpty();
    });

    test('a gone model\'s place is taken by the chat\'s own session, not the '
        'open chat\'s', () async {
      final bound = await bind(
        accept: true,
        connectionIdentity: otherIdentity,
        goneModel: '${kHermesModelIdPrefix}retired',
      );
      final container = bound.container;
      addTearDown(container.dispose);
      await container.read(defaultModelProvider.future);
      await container.read(hermesDesktopModelsProvider.future);
      await container.read(modelsProvider.future);
      final elsewhere = container.read(activeConversationProvider)!;
      final here = _openWebUiConversation(
        'plain-chat',
        const [],
      ).copyWith(model: '${kHermesModelIdPrefix}retired');
      Future<ChatModel> modelOf(Conversation chat) async {
        while (true) {
          final model = chatModelOf(
            container.read,
            chat,
            known: null,
            selected: null,
          );
          if (model is! FindingModel) return model;
          await model.find();
        }
      }

      // The open chat's session is on another gateway; the other chat has
      // none, and takes what this gateway offers.
      check(await modelOf(elsewhere)).isA<NoModel>();
      check(await modelOf(here))
          .isA<UsesModel>()
          .has((it) => it.model?.id, 'model')
          .equals(hermesSyntheticModel().id);

      // Not open, the first keeps to its own gateway all the same.
      container.read(activeConversationProvider.notifier).set(here);
      container.read(chatMessagesProvider.notifier).setMessages(const []);
      check(await modelOf(elsewhere)).isA<NoModel>();

      // Nor does a chat of another store that shares its id speak for it.
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              _openWebUiConversation(elsewhere.id, const []),
              ChatStorageKind.directLocal,
            ),
          );
      container.read(chatMessagesProvider.notifier).setMessages(const []);
      check(await modelOf(elsewhere)).isA<NoModel>();
    });

    test('does not ask for an unknown or already active connection', () async {
      final unknown = await bind(
        accept: true,
        connectionIdentity: 'not-a-saved-connection',
      );
      addTearDown(unknown.container.dispose);
      await offerHermesConnectionSwitchForMixedChatForTest(unknown.container);
      check(unknown.asked).isEmpty();

      final active = await bind(
        accept: true,
        connectionIdentity: HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: HermesConfigController.connectionEndpoint(
            'https://hermes.example',
          )!,
          principalId: _SwitchableHermesConfig.activePrincipal,
        ),
      );
      addTearDown(active.container.dispose);
      await offerHermesConnectionSwitchForMixedChatForTest(active.container);
      check(active.asked).isEmpty();
      check(active.config.switchedTo).isEmpty();
    });
  });
}

/// The active connection is the fixed `https://hermes.example` one; [other]
/// is a second saved connection reachable through [connectionForIdentity].
/// Whether the test's Hermes switched connection.
final _switchedProvider = NotifierProvider<_Switched, bool>(_Switched.new);

final class _Switched extends Notifier<bool> {
  @override
  bool build() => false;

  @override
  set state(bool value) => super.state = value;
}

final class _SwitchableHermesConfig extends _FixedHermesConfig {
  _SwitchableHermesConfig(this.other);

  static const activePrincipal = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';

  HermesConnectionProfile other;
  final List<String> switchedTo = <String>[];
  void Function()? onSwitch;
  bool failsToSwitch = false;

  @override
  String documentTrustPrincipalId() => activePrincipal;

  @override
  List<HermesConnectionProfile> get connections => [
    const HermesConnectionProfile(
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      name: 'Active agent',
      baseUrl: 'https://hermes.example',
      documentTrustPrincipalId: activePrincipal,
    ),
    other,
  ];

  @override
  HermesConnectionProfile? connectionForIdentity(String connectionIdentity) =>
      HermesConfigController.connectionIdentityFor(other) == connectionIdentity
      ? other
      : null;

  /// Runs while the switch waits for its turn.
  void Function()? beforeSwitch;

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async {
    beforeSwitch?.call();
    if (!(wanted?.call() ?? true)) return;
    if (failsToSwitch) throw StateError('the keychain is locked');
    switchedTo.add(connectionId);
    state = state.copyWith(connectionId: connectionId);
    onSwitch?.call();
  }
}
