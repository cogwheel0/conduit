part of 'chat_providers.dart';

typedef _HermesOpenWebUiBackendContext = ({
  AppDatabase? database,
  Object? api,
  Object authSessionEpoch,
});

final _hermesOpenWebUiBackendContextProvider =
    Provider<_HermesOpenWebUiBackendContext>((ref) {
      return (
        database: ref.watch(appDatabaseProvider),
        api: ref.watch(apiServiceProvider),
        authSessionEpoch: ref.watch(openWebUiAuthSessionEpochProvider),
      );
    });

ProviderSubscription<_HermesOpenWebUiBackendContext>
_listenForHermesOpenWebUiBackendChanges(
  dynamic ref,
  void Function(
    _HermesOpenWebUiBackendContext? previous,
    _HermesOpenWebUiBackendContext next,
  )
  listener,
) {
  if (_isWidgetRef(ref)) {
    return ref.listenManual<_HermesOpenWebUiBackendContext>(
      _hermesOpenWebUiBackendContextProvider,
      listener,
      fireImmediately: true,
    );
  }
  if (ref is Ref) {
    return ref.listen<_HermesOpenWebUiBackendContext>(
      _hermesOpenWebUiBackendContextProvider,
      listener,
      fireImmediately: true,
    );
  }
  if (ref is ProviderContainer) {
    return ref.listen<_HermesOpenWebUiBackendContext>(
      _hermesOpenWebUiBackendContextProvider,
      listener,
      fireImmediately: true,
    );
  }
  throw StateError('Unsupported provider reader for Hermes streaming.');
}

const _hermesPendingRunOwnerPrefix = 'conduit-hermes-pending://';

class _HermesConversationOwner {
  _HermesConversationOwner._({
    required String? conversationId,
    required String scopedConversationId,
    required Conversation? conversationSnapshot,
    required ChatMutationOwnerToken mutationOwner,
    required HermesRunBackendIdentity? backendIdentity,
  }) : _conversationId = conversationId,
       _scopedConversationId = scopedConversationId,
       _conversationSnapshot = conversationSnapshot,
       _mutationOwner = mutationOwner,
       _backendIdentity = backendIdentity;

  factory _HermesConversationOwner.capture(
    dynamic ref,
    Conversation? conversation,
  ) => _HermesConversationOwner.fromMutationOwner(
    conversation,
    captureChatMutationOwner(ref, conversation),
  );

  factory _HermesConversationOwner.fromMutationOwner(
    Conversation? conversation,
    ChatMutationOwnerToken mutationOwner,
  ) {
    if (conversation != null) {
      return _HermesConversationOwner._(
        conversationId: conversation.id,
        scopedConversationId: chatMutationOwnerScopeForConversation(
          conversation,
        ),
        conversationSnapshot: conversation,
        mutationOwner: mutationOwner,
        backendIdentity: _hermesBackendIdentityForMutation(mutationOwner),
      );
    }
    return _HermesConversationOwner._(
      conversationId: null,
      scopedConversationId: '$_hermesPendingRunOwnerPrefix${const Uuid().v4()}',
      conversationSnapshot: null,
      mutationOwner: mutationOwner,
      backendIdentity: null,
    );
  }

  String? _conversationId;
  String _scopedConversationId;
  Conversation? _conversationSnapshot;
  final ChatMutationOwnerToken _mutationOwner;
  final HermesRunBackendIdentity? _backendIdentity;

  String get scopedConversationId => _scopedConversationId;
  String? get notifierConversationId =>
      _conversationId == null ? null : _scopedConversationId;
  bool get usesOpenWebUiBackend => _backendIdentity != null;

  HermesRunKey runKey(String assistantMessageId) => hermesRunKey(
    ownerConversationId: _scopedConversationId,
    assistantMessageId: assistantMessageId,
    backendIdentity: _backendIdentity,
  );

  bool canFollowOpenWebUiRemap(dynamic ref, {required String fromId}) =>
      _backendIdentity != null &&
      _conversationId == fromId &&
      ChatStorageIdentity.parse(_scopedConversationId).storage ==
          ChatStorageKind.openWebUi &&
      backendContextIsCurrent(ref);

  HermesRunKey openWebUiRunKey(
    String conversationId,
    String assistantMessageId,
  ) => hermesRunKey(
    ownerConversationId: openWebUiChatMutationOwnerScope(conversationId),
    assistantMessageId: assistantMessageId,
    backendIdentity: _backendIdentity,
  );

  void bindOpenWebUiRemap(String conversationId) {
    _conversationId = conversationId;
    _scopedConversationId = openWebUiChatMutationOwnerScope(conversationId);
    _moveAnswering();
    final snapshot = _conversationSnapshot;
    if (snapshot != null) {
      _conversationSnapshot = snapshot.copyWith(id: conversationId);
    }
  }

  bool isActive(dynamic ref) {
    if (_backendIdentity != null) {
      return chatMutationTokenStillActive(ref, _mutationOwner);
    }
    final active = ref.read(activeConversationProvider) as Conversation?;
    if (_conversationId == null) return active == null;
    return active != null &&
        chatMutationOwnerScopeForConversation(active) == _scopedConversationId;
  }

  bool backendContextIsCurrent(dynamic ref) {
    final backendIdentity = _backendIdentity;
    if (backendIdentity == null) return true;
    return identical(_readAppDatabaseOrNull(ref), backendIdentity.database) &&
        identical(_readApiServiceOrNull(ref), backendIdentity.api) &&
        identical(
          _readOpenWebUiAuthSessionEpoch(ref),
          backendIdentity.authSessionEpoch,
        );
  }

  void bind(Conversation conversation) {
    _conversationId = conversation.id;
    _scopedConversationId = chatMutationOwnerScopeForConversation(conversation);
    _conversationSnapshot = conversation;
    _moveAnswering();
  }

  /// The places among the chats answering here of the turns running for
  /// this owner's chat.
  final Set<AnsweringHereHold> _answering = <AnsweringHereHold>{};

  void _moveAnswering() {
    for (final hold in _answering) {
      hold.moveTo(_scopedConversationId);
    }
  }
}

Future<String?> _resolveDurableHermesChatOwner(
  AppDatabase database,
  String candidateChatId,
) {
  return database.transaction(() async {
    final candidate = await database.chatsDao.getChat(candidateChatId);
    if (candidate != null) return candidate.deleted ? null : candidateChatId;

    final target = await database.syncMetaDao.getChatRemapTarget(
      candidateChatId,
    );
    if (target == null || target.isEmpty || target == candidateChatId) {
      return null;
    }
    final destination = await database.chatsDao.getChat(target);
    return destination == null || destination.deleted ? null : target;
  });
}

Future<void> _settleCommittedHermesTurnStart({
  required AppDatabase database,
  required ChatLocks locks,
  required String recordedChatId,
  required ChatMessage assistantMessage,
  required int updatedAt,
  String? failureContent,
}) async {
  final settled = assistantMessage.copyWith(
    isStreaming: false,
    error: failureContent == null
        ? assistantMessage.error
        : ChatMessageError(content: failureContent),
  );
  await persistWithResolvedDirectConversationOwner(
    locks: locks,
    recordedChatId: recordedChatId,
    resolveCurrentId: (candidate) => resolveDurableChatMessageOwner(
      database,
      recordedChatId: candidate,
      messageId: assistantMessage.id,
      expectedRole: 'assistant',
    ),
    persist: (currentId) => database.chatsDao.appendMessagesWithUpdateOp(
      chatId: currentId,
      messages: <MessageRowData>[
        _directMessageRow(
          chatId: currentId,
          message: settled,
          parentId: settled.metadata?['parentId']?.toString(),
          childrenIds: message_tree
              .chatMessageChildrenIds(settled)
              .toList(growable: false),
          orderIndex: 0,
          assistantTransport: kHermesTransport,
        ),
      ],
      currentMessageId: settled.id,
      updatedAt: updatedAt,
      enqueueUpdate: true,
      enqueueCompletion: false,
    ),
  );
}

typedef _HermesCommittedTurnStart = ({
  DatabaseLifetimeLease? databaseLease,
  Future<void> Function(ChatMessage assistantMessage) settle,
});

MessageRowData _hermesMessageRowForChat(MessageRowData row, String chatId) =>
    MessageRowData(
      id: row.id,
      chatId: chatId,
      parentId: row.parentId,
      role: row.role,
      content: row.content,
      model: row.model,
      createdAt: row.createdAt,
      orderIndex: row.orderIndex,
      payload: row.payload,
    );

/// Commits the optimistic mixed-backend turn before Hermes can receive it.
///
/// The captured database/auth owner and its lifetime lease remain attached to
/// the subsequent dispatch. A server-id remap is followed only when its
/// source-to-destination proof and destination chat are durable in that same
/// database; raw ids or the newly active backend are never consulted.
Future<_HermesCommittedTurnStart?> _persistHermesOpenWebUiTurnStart(
  dynamic ref, {
  required _HermesConversationOwner owner,
  required ChatMessage userMessage,
  required ChatMessage assistantMessage,
  required List<ChatMessage> allMessages,
  required ChatSendPlaceholderHandle sendHandle,
}) async {
  if (!owner.usesOpenWebUiBackend) return null;
  final database = owner._mutationOwner.openWebUiDatabase;
  final recordedChatId = owner._conversationId;
  if (database == null || recordedChatId == null || recordedChatId.isEmpty) {
    throw StateError('The OpenWebUI chat database is unavailable.');
  }
  if (!owner.backendContextIsCurrent(ref)) {
    throw StateError('The OpenWebUI backend changed before Hermes dispatch.');
  }

  final manager = ref.read(databaseManagerProvider) as DatabaseManager;
  final lease = manager.tryAcquireLease(database);
  if (manager.serverIdForDatabase(database) != null && lease == null) {
    throw StateError('The OpenWebUI chat database is closing.');
  }

  final locks = ref.read(chatLocksProvider) as ChatLocks;
  final now = ref.read(syncClockProvider).nowEpochSeconds();
  String? committedChatId;
  try {
    final parentId = userMessage.metadata?['parentId']?.toString();
    final parentMessage = parentId == null
        ? null
        : allMessages.where((message) => message.id == parentId).firstOrNull;
    final parentTransport = parentMessage?.metadata?['transport'];
    final parentRow = parentMessage == null
        ? null
        : _directMessageRow(
            chatId: recordedChatId,
            message: parentMessage,
            parentId: message_tree.chatMessageParentId(parentMessage),
            childrenIds: message_tree
                .chatMessageChildrenIds(parentMessage)
                .toList(growable: false),
            orderIndex: 0,
            // Updating an existing OpenWebUI parent link must not relabel that
            // earlier assistant as Hermes (or as a direct connection).
            assistantTransport: parentTransport is String
                ? parentTransport
                : null,
          );
    final userRow = _directMessageRow(
      chatId: recordedChatId,
      message: userMessage,
      parentId: parentId,
      childrenIds: <String>[assistantMessage.id],
      orderIndex: 0,
      assistantTransport: null,
    );
    final assistantRow = _directMessageRow(
      chatId: recordedChatId,
      message: assistantMessage,
      parentId: userMessage.id,
      childrenIds: const <String>[],
      orderIndex: 1,
      assistantTransport: kHermesTransport,
    );
    final resolvedChatId = await persistWithResolvedDirectConversationOwner(
      locks: locks,
      recordedChatId: recordedChatId,
      resolveCurrentId: (candidate) async {
        if (!owner.backendContextIsCurrent(ref)) return null;
        final resolved = await _resolveDurableHermesChatOwner(
          database,
          candidate,
        );
        return owner.backendContextIsCurrent(ref) ? resolved : null;
      },
      persist: (currentId) async {
        if (!owner.backendContextIsCurrent(ref)) {
          throw StateError(
            'The OpenWebUI backend changed before Hermes persistence.',
          );
        }
        List<MessageRowData> rowsFor(String chatId) => <MessageRowData>[
          if (parentRow != null) _hermesMessageRowForChat(parentRow, chatId),
          _hermesMessageRowForChat(userRow, chatId),
          _hermesMessageRowForChat(assistantRow, chatId),
        ];
        await database.chatsDao.appendMessagesWithUpdateOp(
          chatId: currentId,
          messages: rowsFor(currentId),
          currentMessageId: assistantMessage.id,
          updatedAt: now,
          enqueueUpdate: true,
          enqueueCompletion: false,
        );
        committedChatId = currentId;
        ref.read(hermesTurnStartPostCommitHookProvider)?.call();
        if (!owner.backendContextIsCurrent(ref)) {
          throw StateError(
            'The OpenWebUI backend changed during Hermes persistence.',
          );
        }
      },
    );
    if (resolvedChatId != recordedChatId) {
      owner.bindOpenWebUiRemap(resolvedChatId);
      sendHandle._bindOwnerScope(owner.scopedConversationId);
    }
    return (
      databaseLease: lease,
      settle: (settledAssistant) => _settleCommittedHermesTurnStart(
        database: database,
        locks: locks,
        recordedChatId: resolvedChatId,
        assistantMessage: settledAssistant,
        updatedAt: now,
      ),
    );
  } catch (_) {
    final committedOwner = committedChatId;
    if (committedOwner != null) {
      try {
        await _settleCommittedHermesTurnStart(
          database: database,
          locks: locks,
          recordedChatId: committedOwner,
          assistantMessage: assistantMessage,
          updatedAt: now,
          failureContent:
              'Hermes did not start because the OpenWebUI backend changed.',
        );
      } catch (_) {
        DebugLogger.error(
          'turn-start-failure-settlement-failed',
          scope: 'hermes/transport',
        );
      }
    }
    await lease?.release();
    rethrow;
  }
}

HermesRunBackendIdentity? _hermesBackendIdentityForMutation(
  ChatMutationOwnerToken owner,
) => owner.usesOpenWebUiContext
    ? HermesRunBackendIdentity.openWebUi(
        database: owner.openWebUiDatabase,
        api: owner.openWebUiApi,
        authSessionEpoch: owner.openWebUiAuthSessionEpoch,
      )
    : null;

/// Exact run address for a Hermes segment rendered inside [conversation].
/// OpenWebUI chats add their selected server/database identity so equal chat
/// and message ids on another configured server cannot expose or stop the run.
HermesRunKey hermesRunKeyForConversation(
  dynamic ref, {
  required Conversation conversation,
  required String assistantMessageId,
}) {
  final owner = captureChatMutationOwner(ref, conversation);
  return hermesRunKey(
    ownerConversationId: chatMutationOwnerScopeForConversation(conversation),
    assistantMessageId: assistantMessageId,
    backendIdentity: _hermesBackendIdentityForMutation(owner),
  );
}

typedef _HermesMixedSessionProvenance = ({
  String storageAccountIdentity,
  String conversationId,
});

_HermesMixedSessionProvenance? _captureHermesMixedSessionProvenance(
  dynamic ref, {
  required _HermesConversationOwner owner,
  required DatabaseManager databaseManager,
}) {
  final database = owner._mutationOwner.openWebUiDatabase;
  final conversationId = owner._conversationId;
  final authSessionEpoch = owner._mutationOwner.openWebUiAuthSessionEpoch;
  if (database == null ||
      conversationId == null ||
      conversationId.isEmpty ||
      authSessionEpoch == null) {
    return null;
  }

  final serverId = databaseManager.serverIdForDatabase(database);
  if (serverId == null) {
    return (
      storageAccountIdentity:
          HermesMixedSessionBindingTrustStore.runtimeStorageAccountIdentity(
            database: database,
            authSessionEpoch: authSessionEpoch,
          ),
      conversationId: conversationId,
    );
  }
  if (serverId.isEmpty) return null;

  try {
    final marker = ref
        .read(openWebUiAccountOwnerMarkerStoreProvider)
        .read(serverId);
    final token = ref.read(authTokenProvider3) as String?;
    final userId = ref.read(currentUserProvider2)?.id as String?;
    if (marker == null ||
        token == null ||
        userId == null ||
        !openWebUiAccountOwnerMarkerMatches(
          marker: marker,
          token: token,
          userId: userId,
        )) {
      return null;
    }
    return (
      storageAccountIdentity:
          HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
            serverId: serverId,
            userId: marker.userId,
            tokenFingerprint: marker.tokenFingerprint,
          ),
      conversationId: conversationId,
    );
  } catch (_) {
    return null;
  }
}

bool _mixedHermesMessageHasLocalProvenance(
  ChatMessage message,
  _HermesMixedSessionProvenance provenance,
) {
  if (message.role != 'assistant') return false;
  final sessionId = validateHermesOpaqueIdentifier(
    message.metadata?['hermesSessionId'],
  );
  final connectionIdentity =
      message.metadata?[kHermesConnectionIdentityMetadataKey];
  if (sessionId == null ||
      connectionIdentity is! String ||
      connectionIdentity.isEmpty) {
    return false;
  }
  final responseId = message.metadata?['hermesResponseId'];
  final runId = message.metadata?['hermesRunId'];
  final transportMode = message.metadata?['hermesTransportMode'];
  return HermesMixedSessionBindingTrustStore.trusts(
    storageAccountIdentity: provenance.storageAccountIdentity,
    conversationId: provenance.conversationId,
    assistantMessageId: message.id,
    sessionId: sessionId,
    connectionIdentity: connectionIdentity,
    responseId: responseId is String ? responseId : null,
    runId: runId is String ? runId : null,
    transportMode: transportMode is String ? transportMode : null,
  );
}

Future<void> _rememberMixedHermesMessageProvenance(
  ChatMessage message,
  _HermesMixedSessionProvenance? provenance,
) async {
  if (provenance == null || message.role != 'assistant') return;
  final sessionId = validateHermesOpaqueIdentifier(
    message.metadata?['hermesSessionId'],
  );
  final connectionIdentity =
      message.metadata?[kHermesConnectionIdentityMetadataKey];
  if (sessionId == null ||
      connectionIdentity is! String ||
      connectionIdentity.isEmpty) {
    return;
  }
  final responseId = message.metadata?['hermesResponseId'];
  final runId = message.metadata?['hermesRunId'];
  final transportMode = message.metadata?['hermesTransportMode'];
  await HermesMixedSessionBindingTrustStore.remember(
    storageAccountIdentity: provenance.storageAccountIdentity,
    conversationId: provenance.conversationId,
    assistantMessageId: message.id,
    sessionId: sessionId,
    connectionIdentity: connectionIdentity,
    responseId: responseId is String ? responseId : null,
    runId: runId is String ? runId : null,
    transportMode: transportMode is String ? transportMode : null,
  );
}

@visibleForTesting
Future<void> rememberMixedHermesMessageProvenanceForTest(
  dynamic ref, {
  required Conversation conversation,
  required ChatMessage assistantMessage,
}) async {
  final owner = _HermesConversationOwner.capture(ref, conversation);
  if (!owner.usesOpenWebUiBackend) {
    throw StateError('Mixed Hermes provenance requires OpenWebUI storage.');
  }
  final manager = ref.read(databaseManagerProvider) as DatabaseManager;
  final provenance = _captureHermesMixedSessionProvenance(
    ref,
    owner: owner,
    databaseManager: manager,
  );
  if (provenance == null) {
    throw StateError('The OpenWebUI storage/account owner is unavailable.');
  }
  await _rememberMixedHermesMessageProvenance(assistantMessage, provenance);
}

Future<void> forgetMixedHermesConversationProvenance(
  dynamic ref, {
  required Conversation conversation,
}) async {
  final owner = _HermesConversationOwner.capture(ref, conversation);
  if (!owner.usesOpenWebUiBackend) return;
  final manager = ref.read(databaseManagerProvider) as DatabaseManager;
  final provenance = _captureHermesMixedSessionProvenance(
    ref,
    owner: owner,
    databaseManager: manager,
  );
  if (provenance == null) {
    throw StateError('The OpenWebUI storage/account owner is unavailable.');
  }
  await HermesMixedSessionBindingTrustStore.forgetConversation(
    storageAccountIdentity: provenance.storageAccountIdentity,
    conversationId: provenance.conversationId,
  );
}

/// The Hermes session the open OpenWebUI chat's latest reply ran in, when
/// this app bound the chat there (its stored binding, not the reply's
/// server-held metadata alone) on the connection in use; null otherwise.
/// A reopened mixed chat has no runtime binding, and still has its plan.
final hermesTrustedMixedSessionProvider = Provider.autoDispose<String?>(
  _hermesTrustedMixedSession,
);

String? _hermesTrustedMixedSession(Ref ref) {
  final conversation = ref.watch(activeConversationProvider);
  if (conversation == null || isNativeHermesConversation(conversation)) {
    return null;
  }
  final latest = ref.watch(
    chatMessagesProvider.select((messages) {
      ChatMessage? reply;
      for (final message in messages.reversed) {
        if (message.role == 'assistant') {
          reply = message;
          break;
        }
      }
      return reply;
    }),
  );
  final sessionId = validateHermesOpaqueIdentifier(
    latest?.metadata?['hermesSessionId'],
  );
  final identity = latest?.metadata?[kHermesConnectionIdentityMetadataKey];
  // Checked before the account-owner providers below are read at all.
  if (latest == null ||
      sessionId == null ||
      identity is! String ||
      identity.isEmpty) {
    return null;
  }
  final config = ref.watch(hermesConfigProvider);
  final controller = ref.read(hermesConfigProvider.notifier);
  final endpoint = HermesConfigController.connectionEndpoint(config.baseUrl);
  if (endpoint == null ||
      identity !=
          HermesLocalDocumentTrustStore.connectionIdentity(
            endpointIdentity: endpoint,
            principalId: controller.documentTrustPrincipalId(),
          )) {
    return null;
  }
  try {
    final owner = _HermesConversationOwner.capture(ref, conversation);
    if (!owner.usesOpenWebUiBackend) return null;
    final provenance = _captureHermesMixedSessionProvenance(
      ref,
      owner: owner,
      databaseManager: ref.read(databaseManagerProvider),
    );
    return provenance != null &&
            _mixedHermesMessageHasLocalProvenance(latest, provenance)
        ? sessionId
        : null;
  } catch (_) {
    return null;
  }
}

/// The inactive saved connection that owns the active mixed chat's last
/// trusted Hermes session, or null.
///
/// A mixed Open WebUI chat reuses its Hermes session only while the session's
/// connection identity matches the active connection (see
/// [reusableHermesSessionId]); otherwise the next turn starts a new session.
/// When that identity belongs to another saved connection, switching to it
/// lets the chat continue its session instead.
HermesConnectionProfile? _hermesConnectionOwningMixedChatSession(dynamic ref) {
  final controller =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  // Nothing to switch to with a single saved connection. Checked first so an
  // ordinary send never builds the account-owner providers below early.
  if (controller.connections.length < 2) return null;
  final conversation = ref.read(activeConversationProvider) as Conversation?;
  if (conversation == null || isNativeHermesConversation(conversation)) {
    return null;
  }
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  // Metadata is server-controlled, so it only nominates candidates; the
  // locally stored binding below decides.
  final nominatesAnotherConnection = messages.any((message) {
    final identity = message.metadata?[kHermesConnectionIdentityMetadataKey];
    if (message.role != 'assistant' || identity is! String) return false;
    final profile = controller.connectionForIdentity(identity);
    return profile != null && profile.id != config.connectionId;
  });
  if (!nominatesAnotherConnection) return null;
  final owner = _HermesConversationOwner.capture(ref, conversation);
  if (!owner.usesOpenWebUiBackend) return null;
  final provenance = _captureHermesMixedSessionProvenance(
    ref,
    owner: owner,
    databaseManager: ref.read(databaseManagerProvider) as DatabaseManager,
  );
  final candidate = _lastHermesSessionBinding(
    messages,
    provenance,
  ).connectionIdentity;
  if (candidate == null) return null;
  final endpoint = HermesConfigController.connectionEndpoint(config.baseUrl);
  final current = endpoint == null
      ? null
      : HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: endpoint,
          principalId: controller.documentTrustPrincipalId(),
        );
  if (candidate == current) return null;
  final target = controller.connectionForIdentity(candidate);
  return target == null || target.id == config.connectionId ? null : target;
}

/// Whether a send on [model] will be offered a switch of connection
/// ([_offerHermesConnectionSwitchForMixedChat]): it answers on the one the
/// offer ends on, not on the active one.
bool _hermesConnectionSwitchOffered(dynamic ref, Model? model) {
  if (model == null || !isHermesModel(model)) return false;
  try {
    return _hermesConnectionOwningMixedChatSession(ref) != null;
  } catch (_) {
    return false;
  }
}

/// What a send or an edit keeps to before it writes or cuts anything. Where
/// the mixed chat's switch offer applies
/// ([_offerHermesConnectionSwitchForMixedChat]) it runs first; then the model
/// that will answer, on the connection the offer ended on, is asked
/// ([requireChatBackendReady]). Throws [ChatBackendNotReadyException] for a
/// backend that cannot take the turn, and [StateError] when the chat, an
/// account or the model changed while it waited.
///
/// Null when nothing had to be waited for, so the caller goes on in the same
/// turn of the event loop.
Future<void>? prepareChatTurnBackend(dynamic ref) {
  if (!_hermesConnectionSwitchOffered(
    ref,
    ref.read(selectedModelProvider) as Model?,
  )) {
    return _requireAnsweringBackendReady(ref);
  }
  return () async {
    final chat = captureChatMutationOwner(
      ref,
      ref.read(activeConversationProvider) as Conversation?,
    );
    await _offerHermesConnectionSwitchForMixedChat(ref);
    // The user may have opened another chat while the prompt or the switch
    // ran; this turn belongs to the chat it was asked for.
    if (!chatMutationTokenStillActive(ref, chat)) {
      throw ChatSendNotSent(
        'The conversation changed while preparing the message.',
      );
    }
    final ready = _requireAnsweringBackendReady(ref);
    if (ready != null) await ready;
  }();
}

Future<void>? _requireAnsweringBackendReady(dynamic ref) {
  final answering = ref.read(selectedModelProvider) as Model?;
  final owner = captureChatSendOwner(ref);
  final ready = requireChatBackendReady(
    ref,
    answering,
    conversation: ref.read(activeConversationProvider) as Conversation?,
  );
  if (ready == null) return null;
  return ready.then((_) {
    if (!chatSendOwnerIsCurrent(ref, owner) ||
        !identical(ref.read(selectedModelProvider), answering)) {
      throw ChatSendNotSent(
        'The conversation changed while preparing the message.',
      );
    }
  });
}

/// Before a Hermes send, offers to switch to the saved connection that owns
/// the mixed chat's session. Declining, an unknown connection, or a failed
/// switch leave the send to start a new session on the active connection.
///
/// Must run before the send registers its run: switching cancels every live
/// Hermes run. Completes synchronously when there is nothing to offer.
FutureOr<void> _offerHermesConnectionSwitchForMixedChat(dynamic ref) {
  final HermesConnectionProfile? target;
  try {
    target = _hermesConnectionOwningMixedChatSession(ref);
  } catch (_) {
    // Provenance lookup needs the OpenWebUI account owner; without it the
    // session could not be reused anyway.
    return null;
  }
  if (target == null) return null;
  return _promptHermesConnectionSwitch(ref, target);
}

@visibleForTesting
Future<void> offerHermesConnectionSwitchForMixedChatForTest(
  dynamic ref,
) async => _offerHermesConnectionSwitchForMixedChat(ref);

Future<void> _promptHermesConnectionSwitch(
  dynamic ref,
  HermesConnectionProfile target,
) async {
  final conversationId =
      (ref.read(activeConversationProvider) as Conversation?)?.id;
  final prompt =
      ref.read(hermesConnectionSwitchPromptProvider)
          as HermesConnectionSwitchPrompt;
  bool accepted;
  try {
    accepted = await prompt(target.name);
  } catch (_) {
    accepted = false;
  }
  if (!accepted ||
      (ref.read(activeConversationProvider) as Conversation?)?.id !=
          conversationId) {
    return;
  }
  try {
    await (ref.read(hermesConfigProvider.notifier) as HermesConfigController)
        .setActiveConnection(target.id);
  } catch (error) {
    DebugLogger.warning(
      'mixed-chat-connection-switch-failed',
      scope: 'hermes/connections',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

String? _lastHermesMetadataId(
  Iterable<ChatMessage> messages,
  String key, {
  required bool allowNativeHermesMetadata,
  _HermesMixedSessionProvenance? mixedProvenance,
}) {
  for (final message in messages.toList(growable: false).reversed) {
    if (message.role != 'assistant') continue;
    final value = message.metadata?[key];
    final validated = validateHermesOpaqueIdentifier(value);
    if (validated == null) continue;
    if (allowNativeHermesMetadata ||
        (mixedProvenance != null &&
            _mixedHermesMessageHasLocalProvenance(message, mixedProvenance))) {
      return validated;
    }
  }
  return null;
}

({String? sessionId, String? connectionIdentity}) _lastHermesSessionBinding(
  Iterable<ChatMessage> messages,
  _HermesMixedSessionProvenance? provenance,
) {
  if (provenance == null) {
    return (sessionId: null, connectionIdentity: null);
  }
  for (final message in messages.toList(growable: false).reversed) {
    if (message.role != 'assistant') continue;
    final sessionId = validateHermesOpaqueIdentifier(
      message.metadata?['hermesSessionId'],
    );
    if (sessionId == null) continue;
    final connectionIdentity =
        message.metadata?[kHermesConnectionIdentityMetadataKey];
    if (!_mixedHermesMessageHasLocalProvenance(message, provenance)) continue;
    return (
      sessionId: sessionId,
      connectionIdentity:
          connectionIdentity is String && connectionIdentity.isNotEmpty
          ? connectionIdentity
          : null,
    );
  }
  return (sessionId: null, connectionIdentity: null);
}

@visibleForTesting
String? reusableHermesSessionId({
  required Object? candidateSessionId,
  required Object? candidateConnectionIdentity,
  required String? currentConnectionIdentity,
  Iterable<String> sensitiveValues = const <String>[],
}) {
  if (currentConnectionIdentity == null ||
      candidateConnectionIdentity != currentConnectionIdentity) {
    return null;
  }
  return validateHermesOpaqueIdentifier(
    candidateSessionId,
    sensitiveValues: sensitiveValues,
  );
}

String? _hermesMessageTransportId(ChatMessage message) {
  for (final key in const <String>['hermesResponseId', 'hermesRunId']) {
    final value = message.metadata?[key];
    if (value is String && value.isNotEmpty) return '$key:$value';
  }
  return null;
}

bool _hermesProjectionStatusEquivalent(
  ChatStatusUpdate previous,
  ChatStatusUpdate next,
) =>
    previous.action == next.action &&
    previous.description == next.description &&
    previous.done == next.done &&
    previous.hidden == next.hidden &&
    previous.count == next.count &&
    previous.query == next.query &&
    listEquals(previous.queries, next.queries) &&
    listEquals(previous.urls, next.urls) &&
    listEquals(previous.items, next.items);

ChatMessage _appendHermesProjectionStatus(
  ChatMessage current,
  ChatStatusUpdate update,
) {
  final withTimestamp = update.occurredAt == null
      ? update.copyWith(occurredAt: DateTime.now())
      : update;
  final history = [...current.statusHistory];
  final action = withTimestamp.action;
  if (action == 'reasoning') {
    final index = history.lastIndexWhere((status) => status.action == action);
    if (index >= 0) {
      if (_hermesProjectionStatusEquivalent(history[index], withTimestamp)) {
        return current;
      }
      history[index] = withTimestamp;
      return current.copyWith(statusHistory: history);
    }
  }
  final isHermesTool = action?.startsWith('hermes_tool_') ?? false;
  if (isHermesTool) {
    final index = history.lastIndexWhere(
      (status) => status.action == action && status.done != true,
    );
    if (index >= 0) {
      if (_hermesProjectionStatusEquivalent(history[index], withTimestamp)) {
        return current;
      }
      history[index] = withTimestamp;
      return current.copyWith(statusHistory: history);
    }
  }
  if (history.isNotEmpty) {
    final last = history.last;
    if (_hermesProjectionStatusEquivalent(last, withTimestamp)) return current;
    final sameAction = last.action != null && last.action == action;
    final sameDescription =
        (withTimestamp.description?.isNotEmpty ?? false) &&
        withTimestamp.description == last.description;
    if (sameAction && sameDescription && !isHermesTool) {
      history[history.length - 1] = withTimestamp;
      return current.copyWith(statusHistory: history);
    }
  }
  history.add(withTimestamp);
  return current.copyWith(statusHistory: history);
}

typedef HermesApprovalProjectionStateUpdater =
    ({bool found, bool changed, HermesRunKey? key}) Function({
      required String expectedState,
      required String nextState,
    });

/// Captures a ref-independent compare-and-set closure for one approval.
///
/// The widget can be disposed while its HTTP decision is in flight. Capturing
/// the store and exact cancel-token generation before that await lets the
/// owner projection settle without reading a disposed WidgetRef.
HermesApprovalProjectionStateUpdater
captureHermesApprovalProjectionStateUpdater(
  dynamic ref, {
  required CancelToken cancelToken,
  required String messageId,
  required String runId,
  required String approvalId,
}) {
  _HermesRunProjectionStore? store;
  try {
    store = ref.read(_hermesRunProjectionStoreProvider);
  } catch (_) {}
  return ({required String expectedState, required String nextState}) {
    final capturedStore = store;
    if (capturedStore == null) {
      return (found: false, changed: false, key: null);
    }
    try {
      return capturedStore.updateApprovalForGeneration(
        cancelToken: cancelToken,
        messageId: messageId,
        runId: runId,
        approvalId: approvalId,
        expectedState: expectedState,
        nextState: nextState,
      );
    } catch (_) {
      // A narrow unit container can dispose its store while the card's async
      // callback unwinds. The visible fallback remains generation-guarded.
      return (found: false, changed: false, key: null);
    }
  };
}

Iterable<String> _hermesIdentifierSensitiveValues(
  HermesBackendService service,
) => service.config.sensitiveValues;

String? _validatedHermesHistoryMessageId(
  Object? value,
  HermesBackendService service,
) => validateHermesOpaqueIdentifier(
  value,
  sensitiveValues: _hermesIdentifierSensitiveValues(service),
  // Collection IDs can be short and may incidentally contain a short test or
  // user credential. Exact credential values remain forbidden.
  rejectShortSensitiveSubstrings: false,
);

Future<void> _rememberCommittedHermesLocalDocumentPrompt({
  required HermesBackendService service,
  required String connectionIdentity,
  required String sessionId,
  required String promptText,
  required List<String> documentEnvelopes,
  required Set<String> baselineMessageIds,
  required CancelToken cancelToken,
}) async {
  try {
    final rawMessages = service is HermesDesktopApiService
        ? (await service.getSessionMessagesPage(
            sessionId,
            cancelToken: cancelToken,
          )).messages
        : await service.getSessionMessages(
            sessionId,
            cancelToken: cancelToken,
          );
    if (cancelToken.isCancelled) return;
    for (final raw in rawMessages.reversed) {
      final roleValue = raw['role'] ?? raw['author'];
      if (!_isHermesUserHistoryRole(roleValue)) {
        continue;
      }
      final messageId = _validatedHermesHistoryMessageId(raw['id'], service);
      if (messageId == null) continue;
      if (baselineMessageIds.contains(messageId)) continue;
      if (hermesMessageTextContent(raw['content'] ?? raw['text']) !=
          promptText) {
        continue;
      }
      if (cancelToken.isCancelled) return;
      await HermesLocalDocumentTrustStore.remember(
        connectionIdentity: connectionIdentity,
        sessionId: sessionId,
        messageId: messageId,
        promptText: promptText,
        documentEnvelopes: documentEnvelopes,
      );
      return;
    }
  } catch (_) {
    // The chat turn is already committed. Provenance persistence is a local
    // display enhancement and must not turn a successful response into an
    // apparent send failure.
    DebugLogger.warning(
      'local-document-trust-persist-failed',
      scope: 'hermes/sessions',
    );
  }
}

/// Binds a server-side Hermes session without converting an existing
/// OpenWebUI conversation into a Hermes conversation. A fresh Hermes chat (or
/// a branch of an already-Hermes chat) gets the local session-backed shell used
/// by the Hermes history browser.
void _bindHermesSessionToConversation(
  dynamic ref, {
  required _HermesConversationOwner owner,
  required HermesRunRegistry registry,
  required _HermesRunProjectionStore projectionStore,
  required _HermesRunProjection projection,
  required CancelToken cancelToken,
  required String assistantMessageId,
  required String sessionId,
  required String? connectionIdentity,
  required String input,
  required List<ChatMessage> ownerMessages,
  ChatSendPlaceholderHandle? sendHandle,
}) {
  final normalizedSessionId = validateHermesOpaqueIdentifier(sessionId);
  if (normalizedSessionId == null) return;

  final currentRunKey = owner.runKey(assistantMessageId);
  if (!registry.owns(currentRunKey, cancelToken: cancelToken) ||
      !projectionStore.isCurrent(projection)) {
    return;
  }

  final ownerIsActive = owner.isActive(ref);
  projectionStore.update(projection, (message) {
    final metadata = Map<String, dynamic>.from(message.metadata ?? const {});
    metadata['hermesSessionId'] = normalizedSessionId;
    if (connectionIdentity == null) {
      metadata.remove(kHermesConnectionIdentityMetadataKey);
    } else {
      metadata[kHermesConnectionIdentityMetadataKey] = connectionIdentity;
    }
    return message.copyWith(metadata: metadata);
  });
  if (ownerIsActive) {
    ref.read(hermesActiveSessionProvider.notifier).set(normalizedSessionId);
    final notifier =
        ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
    notifier.updateMessageById(assistantMessageId, (message) {
      final metadata = Map<String, dynamic>.from(message.metadata ?? const {});
      metadata['hermesSessionId'] = normalizedSessionId;
      if (connectionIdentity == null) {
        metadata.remove(kHermesConnectionIdentityMetadataKey);
      } else {
        metadata[kHermesConnectionIdentityMetadataKey] = connectionIdentity;
      }
      return message.copyWith(metadata: metadata);
    });
  }
  final ownedConversation = owner._conversationSnapshot;
  if (ownedConversation != null &&
      !isNativeHermesConversation(ownedConversation)) {
    // A Hermes turn inside an OpenWebUI chat remains owned by that chat. The
    // message metadata above is enough to recover this Hermes segment later.
    return;
  }

  final nextConversationId =
      '$kHermesSessionConversationIdPrefix$normalizedSessionId';
  final now = DateTime.now();
  final selectedModel = ref.read(selectedModelProvider) as Model?;
  final messages = List<ChatMessage>.unmodifiable(<ChatMessage>[
    for (final message in ownerMessages)
      if (message.id == assistantMessageId) projection.message else message,
    if (!ownerMessages.any((message) => message.id == assistantMessageId))
      projection.message,
  ]);
  final Conversation nextConversation;
  if (ownedConversation == null) {
    nextConversation = markNativeHermesConversation(
      Conversation(
        id: nextConversationId,
        title: _deriveHermesSessionTitle(input, ownerMessages),
        createdAt: now,
        updatedAt: now,
        model: selectedModel?.id,
        messages: messages,
        metadata: <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': normalizedSessionId,
          kHermesConnectionIdentityMetadataKey: ?connectionIdentity,
        },
      ),
    );
  } else {
    nextConversation = markNativeHermesConversation(
      ownedConversation.copyWith(
        id: nextConversationId,
        updatedAt: now,
        model: selectedModel?.id ?? ownedConversation.model,
        messages: messages,
        metadata: <String, dynamic>{
          ...ownedConversation.metadata,
          'backend': 'hermes',
          'hermesSessionId': normalizedSessionId,
          kHermesConnectionIdentityMetadataKey: ?connectionIdentity,
        },
      ),
    );
  }
  final nextRunKey = hermesRunKey(
    ownerConversationId: chatMutationOwnerScopeForConversation(
      nextConversation,
    ),
    assistantMessageId: assistantMessageId,
    backendIdentity: null,
  );
  if (!registry.rebind(currentRunKey, nextRunKey, cancelToken: cancelToken)) {
    return;
  }
  projectionStore.rebind(projection, nextRunKey);
  if (ownerIsActive &&
      ownedConversation != null &&
      ownedConversation.id != nextConversationId) {
    ref
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(
          fromId: ownedConversation.id,
          toId: nextConversationId,
          namespace: ActiveConversationRemapNamespace.hermes,
        );
  }
  owner.bind(nextConversation);
  sendHandle?._bindConversation(nextConversation);
  if (ownerIsActive) {
    ref.read(activeConversationProvider.notifier).set(nextConversation);
  }
}

Future<void> _dispatchHermesRunFromChat(
  dynamic ref, {
  required String assistantMessageId,
  required ChatMessage assistantSeed,
  required String input,
  required List<ChatMessage> existingMessages,
  bool forceNewSession = false,
  String? previousResponseIdOverride,
  HermesChatInput? responseInput,
  List<Map<String, dynamic>>? responseHistory,
  String? localDocumentPromptText,
  List<String> localDocumentEnvelopes = const <String>[],
  required String? reasoningEffort,
  ChatSendPlaceholderHandle? sendHandle,
  _HermesConversationOwner? capturedOwner,
  DatabaseLifetimeLease? databaseLease,
  CancelToken? preRegisteredCancelToken,
  Duration lateSessionCleanupDeadline = _hermesLateSessionCleanupDeadline,
  String? voiceContext,

  /// Runs once the turn passed its preflight (a new session made, its
  /// history read) and goes to its run.
  void Function()? onRunStarting,

  /// Cuts a Desktop session's transcript before this user row first (an
  /// edit or a regenerate sent into the session it replaces), if the session
  /// still ends at [truncateSeenThroughRowId], as it did when it was chosen.
  int? truncateBeforeRowId,
  int? truncateSeenThroughRowId,

  /// The turn replays a prompt the session already stores (a regenerate or
  /// an edit): one kept off a model switch stays the session's.
  bool replaysStoredPrompt = false,
}) async {
  final releaseGeneration = holdLocalChatGeneration(ref);
  AnsweringHereHold? answering;
  _HermesConversationOwner? answeringOwner;
  try {
    // Capture both ownership and session continuity before the first await. A
    // keychain write can rebuild providers while the user navigates; the turn
    // must never re-read the newly active Hermes chat and send this input there.
    final originConversation =
        capturedOwner?._conversationSnapshot ??
        ref.read(activeConversationProvider) as Conversation?;
    final owner =
        capturedOwner ??
        _HermesConversationOwner.capture(ref, originConversation);
    // An Open WebUI chat's Hermes answer shows on its row; a Hermes
    // session's own chat is listed in the Hermes tab, not here.
    if (owner.usesOpenWebUiBackend) {
      answering = holdAnsweringChat(ref, owner.scopedConversationId);
      answeringOwner = owner.._answering.add(answering);
    }
    var ownedDatabaseLease = databaseLease;
    var allowCapturedDatabasePersistence = false;
    if (owner.usesOpenWebUiBackend && ownedDatabaseLease == null) {
      final database = owner._mutationOwner.openWebUiDatabase;
      if (database == null) {
        throw StateError('The OpenWebUI chat database is unavailable.');
      }
      final manager = ref.read(databaseManagerProvider) as DatabaseManager;
      ownedDatabaseLease = manager.tryAcquireLease(database);
      if (manager.serverIdForDatabase(database) != null &&
          ownedDatabaseLease == null) {
        throw StateError('The OpenWebUI chat database is closing.');
      }
      allowCapturedDatabasePersistence =
          ownedDatabaseLease != null ||
          manager.serverIdForDatabase(database) == null;
    } else if (owner.usesOpenWebUiBackend) {
      allowCapturedDatabasePersistence = true;
    }
    try {
      await _dispatchOwnedHermesRunFromChat(
        ref,
        assistantMessageId: assistantMessageId,
        assistantSeed: assistantSeed,
        input: input,
        existingMessages: existingMessages,
        forceNewSession: forceNewSession,
        previousResponseIdOverride: previousResponseIdOverride,
        responseInput: responseInput,
        responseHistory: responseHistory,
        localDocumentPromptText: localDocumentPromptText,
        localDocumentEnvelopes: localDocumentEnvelopes,
        reasoningEffort: reasoningEffort,
        sendHandle: sendHandle,
        originConversation: originConversation,
        owner: owner,
        preRegisteredCancelToken: preRegisteredCancelToken,
        allowCapturedDatabasePersistence: allowCapturedDatabasePersistence,
        lateSessionCleanupDeadline: lateSessionCleanupDeadline,
        voiceContext: voiceContext,
        onRunStarting: onRunStarting,
        truncateBeforeRowId: truncateBeforeRowId,
        truncateSeenThroughRowId: truncateSeenThroughRowId,
        replaysStoredPrompt: replaysStoredPrompt,
      );
    } finally {
      await ownedDatabaseLease?.release();
    }
  } finally {
    if (answering != null) {
      answeringOwner?._answering.remove(answering);
      answering.release();
    }
    releaseGeneration();
  }
}

Future<void> _dispatchOwnedHermesRunFromChat(
  dynamic ref, {
  required String assistantMessageId,
  required ChatMessage assistantSeed,
  required String input,
  required List<ChatMessage> existingMessages,
  required bool forceNewSession,
  required String? previousResponseIdOverride,
  required HermesChatInput? responseInput,
  required List<Map<String, dynamic>>? responseHistory,
  required String? localDocumentPromptText,
  required List<String> localDocumentEnvelopes,
  required String? reasoningEffort,
  required ChatSendPlaceholderHandle? sendHandle,
  required Conversation? originConversation,
  required _HermesConversationOwner owner,
  required CancelToken? preRegisteredCancelToken,
  required bool allowCapturedDatabasePersistence,
  required Duration lateSessionCleanupDeadline,
  required String? voiceContext,
  required void Function()? onRunStarting,
  required int? truncateBeforeRowId,
  required int? truncateSeenThroughRowId,
  required bool replaysStoredPrompt,
}) async {
  final ChatMessagesNotifier notifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  final projectionStore = ref.read(_hermesRunProjectionStoreProvider);
  final DatabaseManager? persistenceDatabaseManager = owner.usesOpenWebUiBackend
      ? ref.read(databaseManagerProvider) as DatabaseManager
      : null;
  final persistenceDatabase = owner._mutationOwner.openWebUiDatabase;
  final persistenceContext = owner.usesOpenWebUiBackend
      ? _HermesProjectionPersistenceContext(
          databaseManager: persistenceDatabaseManager!,
          chatLocks: ref.read(chatLocksProvider) as ChatLocks,
          clock: ref.read(syncClockProvider) as SyncClock,
          databaseRequiresLifetimeLease:
              persistenceDatabase != null &&
              persistenceDatabaseManager.serverIdForDatabase(
                    persistenceDatabase,
                  ) !=
                  null,
          mixedSessionProvenance: _captureHermesMixedSessionProvenance(
            ref,
            owner: owner,
            databaseManager: persistenceDatabaseManager,
          ),
        )
      : null;
  final originIsHermes = isNativeHermesConversation(originConversation);
  final originSessionValue = originConversation?.metadata['hermesSessionId'];
  final originConnectionIdentityValue =
      originConversation?.metadata[kHermesConnectionIdentityMetadataKey];
  final previousMixedSessionBinding = _lastHermesSessionBinding(
    existingMessages,
    persistenceContext?.mixedSessionProvenance,
  );
  final capturedSessionId = forceNewSession
      ? null
      : originIsHermes
      ? (originSessionValue is String
            ? originSessionValue
            : ref.read(hermesActiveSessionProvider))
      : originConversation == null
      ? null
      : previousMixedSessionBinding.sessionId;
  final capturedSessionConnectionIdentity = forceNewSession
      ? null
      : originIsHermes
      ? (originConnectionIdentityValue is String
            ? originConnectionIdentityValue
            : null)
      : originConversation == null
      ? null
      : previousMixedSessionBinding.connectionIdentity;
  final initialRunKey = owner.runKey(assistantMessageId);
  final cancellationSettled = Completer<void>();
  final cleanupSettled = Completer<void>();
  final latePersistence = <Future<void>>[];
  late final CancelToken cancelToken;
  late final _HermesRunProjection projection;
  if (assistantSeed.id != assistantMessageId ||
      assistantSeed.role != 'assistant' ||
      assistantSeed.metadata?['transport'] != kHermesTransport) {
    throw StateError('Hermes dispatch received an invalid assistant seed.');
  }
  cancelToken = registry.registerPending(
    initialRunKey,
    cancelToken: preRegisteredCancelToken,
    onCancelled: () {
      if (registry.hasReplacement(
        owner.runKey(assistantMessageId),
        cancelToken: cancelToken,
      )) {
        return;
      }
      if (!projectionStore.finalize(projection)) return;
      if (!owner.isActive(ref)) return;
      notifier.finishStreamingMessage(
        assistantMessageId,
        ownerConversationId: owner.notifierConversationId,
        requireConversationOwner: true,
        // The captured Hermes projection writes the rich final snapshot in
        // this dispatcher's finally block. Do not enqueue the generic turn
        // echo against the same chat lock as a second persistence owner.
        persistTurn: false,
      );
    },
    cancellationSettled: cancellationSettled.future,
    onCleanupSettled: () {
      if (!cleanupSettled.isCompleted) cleanupSettled.complete();
    },
  );
  final visibleMessages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  projection = projectionStore.begin(
    initialRunKey,
    cancelToken: cancelToken,
    requiresDurablePersistence: owner.usesOpenWebUiBackend,
    initialMessage: assistantSeed,
  );
  if (owner.usesOpenWebUiBackend) {
    final approvalPersistenceCoordinator =
        _HermesApprovalPersistenceCoordinator(
          owner: owner,
          projectionStore: projectionStore,
          projection: projection,
          persistenceContext: persistenceContext!,
          allowCapturedContextAfterRevocation: allowCapturedDatabasePersistence,
        );
    projectionStore.bindApprovalPersistenceScheduler(
      projection,
      approvalPersistenceCoordinator.schedule,
    );
  }

  StreamSubscription<RemapEvent>? remapSubscription;
  ProviderSubscription<_HermesOpenWebUiBackendContext>?
  backendContextSubscription;

  if (owner.usesOpenWebUiBackend) {
    backendContextSubscription = _listenForHermesOpenWebUiBackendChanges(ref, (
      _,
      _,
    ) {
      if (owner.backendContextIsCurrent(ref)) return;
      final cancellation = registry.cancelOwned(
        owner.runKey(assistantMessageId),
        cancelToken: cancelToken,
      );
      _observeDetachedCancellation(
        cancellation,
        scope: 'hermes/backend-revocation',
      );
    });
  }

  void followOpenWebUiRemap(String fromId, String toId) {
    if (!owner.canFollowOpenWebUiRemap(ref, fromId: fromId)) return;
    final fromKey = owner.runKey(assistantMessageId);
    if (!registry.owns(fromKey, cancelToken: cancelToken)) return;
    final toKey = owner.openWebUiRunKey(toId, assistantMessageId);
    final rebound = registry.rebindIfVacant(
      fromKey,
      toKey,
      cancelToken: cancelToken,
    );

    // Registry mutation and owner mutation are synchronous, so no stop/event
    // callback can observe a half-remapped key. On a destination collision,
    // move callback scope first so cancellation sees the replacement and
    // cannot finish its newer placeholder.
    owner.bindOpenWebUiRemap(toId);
    sendHandle?._bindOwnerScope(owner.scopedConversationId);
    if (rebound) {
      projectionStore.rebind(projection, toKey);
      return;
    }

    projectionStore.discard(projection);
    final cancellation = registry.cancelOwned(
      fromKey,
      cancelToken: cancelToken,
    );
    if (cancellation == null && !cancelToken.isCancelled) {
      cancelToken.cancel('Hermes chat remap ownership changed');
    }
    _observeDetachedCancellation(cancellation, scope: 'hermes/remap');
  }

  if (owner._backendIdentity != null) {
    try {
      final events = ref.read(syncEngineProvider.notifier).remapEvents;
      remapSubscription = trackHermesConversationRemaps(
        events: events,
        currentConversationId: () => owner._conversationId,
        onRemap: followOpenWebUiRemap,
      );

      // Subscribe first, then repair the only missed-event window from the
      // context-bound in-place marker. A later remap is delivered synchronously
      // by SyncEngine's broadcast stream.
      final active = ref.read(activeConversationProvider) as Conversation?;
      final remap = ref.read(activeConversationInPlaceRemapProvider);
      if (active != null &&
          remap != null &&
          active.id == remap.toId &&
          remap.matchesOpenWebUiContext(
            database: owner._mutationOwner.openWebUiDatabase,
            api: owner._mutationOwner.openWebUiApi,
            authSessionEpoch: owner._mutationOwner.openWebUiAuthSessionEpoch,
          )) {
        followOpenWebUiRemap(remap.fromId, remap.toId);
      }
    } catch (_) {
      // A narrow/offline test may not install SyncEngine. The immutable owner
      // checks remain authoritative; only live id tracking is unavailable.
    }
  }

  try {
    await _dispatchRegisteredHermesRunFromChat(
      ref,
      assistantMessageId: assistantMessageId,
      input: input,
      existingMessages: existingMessages,
      forceNewSession: forceNewSession,
      previousResponseIdOverride: previousResponseIdOverride,
      responseInput: responseInput,
      responseHistory: responseHistory,
      localDocumentPromptText: localDocumentPromptText,
      localDocumentEnvelopes: localDocumentEnvelopes,
      reasoningEffort: reasoningEffort,
      capturedSessionId: capturedSessionId,
      capturedSessionConnectionIdentity: capturedSessionConnectionIdentity,
      capturedSessionRequiresConnectionIdentity: !originIsHermes,
      mixedSessionProvenance: persistenceContext?.mixedSessionProvenance,
      notifier: notifier,
      registry: registry,
      cancelToken: cancelToken,
      owner: owner,
      projectionStore: projectionStore,
      projection: projection,
      persistenceContext: persistenceContext,
      ownerMessages: visibleMessages,
      sendHandle: sendHandle,
      allowCapturedDatabasePersistence: allowCapturedDatabasePersistence,
      trackLatePersistence: latePersistence.add,
      lateSessionCleanupDeadline: lateSessionCleanupDeadline,
      voiceContext: voiceContext,
      onRunStarting: onRunStarting,
      truncateBeforeRowId: truncateBeforeRowId,
      truncateSeenThroughRowId: truncateSeenThroughRowId,
      replaysStoredPrompt: replaysStoredPrompt,
    );
  } finally {
    var primaryProjectionPersisted = !owner.usesOpenWebUiBackend;
    final primaryPersistenceRevision = projection.persistenceRevision;
    if (projection.finalized && projectionStore.isCurrent(projection)) {
      try {
        primaryProjectionPersisted = await _persistCompletedHermesProjection(
          ref,
          owner: owner,
          projectionStore: projectionStore,
          projection: projection,
          persistenceContext: persistenceContext,
          allowCapturedContextAfterRevocation: allowCapturedDatabasePersistence,
        );
      } catch (_) {
        // Provider/database errors may contain reflected credentials. Keep the
        // retained projection for replay and log only the fixed failure site.
        DebugLogger.error(
          'completed-projection-persistence-failed',
          scope: 'hermes/transport',
        );
      }
    }
    projectionStore.markPrimaryPersistenceSettled(
      projection,
      persisted:
          primaryProjectionPersisted &&
          projection.persistenceRevision == primaryPersistenceRevision,
    );
    // Remote stop cleanup may report a terminal diagnostic after cancellation
    // settles the stream. Release the registry's cancellation waiter, then
    // keep the captured database lease alive until that cleanup has finished
    // publishing and every resulting persistence write has joined us.
    if (!cancellationSettled.isCompleted) cancellationSettled.complete();
    if (!cleanupSettled.isCompleted &&
        registry.owns(
          owner.runKey(assistantMessageId),
          cancelToken: cancelToken,
        )) {
      final cleanup = registry.cancelOwned(
        owner.runKey(assistantMessageId),
        cancelToken: cancelToken,
      );
      if (cleanup != null) {
        try {
          await cleanup;
        } catch (_) {
          DebugLogger.error('run-cleanup-failed', scope: 'hermes/transport');
        }
      }
    }
    await cleanupSettled.future;
    if (latePersistence.isNotEmpty) {
      await Future.wait<void>(latePersistence);
    }
    // Do this only after every durable attempt: active-conversation sync can
    // adopt messages while finishStreaming runs, and consuming the projection
    // before this point would make the captured persistence owner disappear.
    projectionStore.markDispatchSettled(projection);
    final subscription = remapSubscription;
    if (subscription != null) {
      try {
        // Calling cancel revokes event delivery synchronously; the returned
        // future belongs to the stream provider's cleanup and may never
        // settle. Do not hold the completed dispatch (or its database lease)
        // behind a hostile/stalled remap-stream teardown.
        _observeDetachedCancellation(
          subscription.cancel(),
          scope: 'hermes/remap-subscription',
        );
      } catch (_) {
        DebugLogger.error(
          'remap-subscription-cleanup-failed',
          scope: 'hermes/transport',
        );
      }
    }
    backendContextSubscription?.close();
  }
}

/// Tracks only the current chat's committed local-to-server remap. Keeping the
/// event filter separate makes subscription teardown and unrelated-id behavior
/// directly testable without exposing [_HermesConversationOwner].
@visibleForTesting
StreamSubscription<RemapEvent> trackHermesConversationRemaps({
  required Stream<RemapEvent> events,
  required String? Function() currentConversationId,
  required void Function(String fromId, String toId) onRemap,
}) {
  return events.listen((event) {
    if (event.entityKind != 'chat' || event.fromId != currentConversationId()) {
      return;
    }
    onRemap(event.fromId, event.toId);
  });
}

Future<void> _deleteLateHermesSessionWithinDeadline(
  HermesBackendService service,
  String sessionId, {
  required Duration deadline,
}) async {
  if (deadline <= Duration.zero) {
    throw ArgumentError.value(deadline, 'deadline');
  }

  // The run token is already cancelled in this branch. Cleanup needs an
  // independent token so Dio can send the best-effort DELETE, while the outer
  // timeout remains an absolute bound even if the peer keeps trickling bytes.
  final cleanupCancelToken = CancelToken();
  await service
      .deleteSession(sessionId, cancelToken: cleanupCancelToken)
      .timeout(
        deadline,
        onTimeout: () {
          if (!cleanupCancelToken.isCancelled) {
            cleanupCancelToken.cancel('late-session-cleanup-timeout');
          }
          throw TimeoutException(
            'Hermes late-session cleanup exceeded its deadline.',
          );
        },
      );
}

/// What a finished turn's notification calls the chat of [sessionId]: a Bot
/// Chat its bot, as its header does; otherwise the title Hermes has given the
/// session by now, as the open chat has it, else the latest title known for
/// the session ([remembered], from [hermesKnownSessionTitles]), else the
/// title the chat had as the turn began ([began]). Only what is in memory:
/// the session list is not read, as reading it fetches it again after an
/// invalidation. A title Hermes gives a moment later does not reach this
/// notification.
String? _hermesChatTitleAtFinish(
  dynamic ref,
  Conversation? began,
  String sessionId,
  String? remembered,
) {
  final bot = chatHermesBotPresentation(began);
  if (bot != null) return bot.title;
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (isNativeHermesConversation(active) &&
      active!.metadata['hermesSessionId'] == sessionId) {
    return active.title;
  }
  return remembered ?? began?.title;
}

/// Tells the Hermes push plugin that Conduit started a reply in [sessionId],
/// so it pushes when the reply finishes. Only an API server connection needs
/// this: the plugin pushes Hermes dashboard (`mobile`) sessions on its own.
/// A Hermes turn inside an Open WebUI chat is never watched: it belongs to
/// that chat, which Open WebUI notifies about, and is not announced here
/// either. Fire and forget; it never affects the turn.
void _watchHermesSessionForPush(
  dynamic ref,
  HermesBackendService service,
  String sessionId, {
  required bool usesOpenWebUiBackend,
}) {
  if (usesOpenWebUiBackend || service is! HermesApiService) return;
  final connectionId = service.config.connectionId;
  if (connectionId == null || connectionId.isEmpty) return;
  try {
    final watch = ref.read(pushHermesSessionWatchProvider);
    if (watch is PushHermesSessionWatch) watch(connectionId, sessionId);
  } catch (_) {
    // Push is best effort.
  }
}

void _deleteLateHermesSessionBestEffort(
  HermesBackendService service,
  String sessionId, {
  required Duration deadline,
}) {
  unawaited(
    _deleteLateHermesSessionWithinDeadline(
      service,
      sessionId,
      deadline: deadline,
    ).then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        // Provider errors and stacks may reflect credentials or opaque ids.
        // This cleanup is detached from run/database ownership by design.
        DebugLogger.error(
          'late-session-cleanup-failed',
          scope: 'hermes/transport',
        );
      },
    ),
  );
}

Future<void> _dispatchRegisteredHermesRunFromChat(
  dynamic ref, {
  required String assistantMessageId,
  required String input,
  required List<ChatMessage> existingMessages,
  required bool forceNewSession,
  required String? previousResponseIdOverride,
  required HermesChatInput? responseInput,
  required List<Map<String, dynamic>>? responseHistory,
  required String? localDocumentPromptText,
  required List<String> localDocumentEnvelopes,
  required String? reasoningEffort,
  required String? capturedSessionId,
  required String? capturedSessionConnectionIdentity,
  required bool capturedSessionRequiresConnectionIdentity,
  required _HermesMixedSessionProvenance? mixedSessionProvenance,
  required ChatMessagesNotifier notifier,
  required HermesRunRegistry registry,
  required CancelToken cancelToken,
  required _HermesConversationOwner owner,
  required _HermesRunProjectionStore projectionStore,
  required _HermesRunProjection projection,
  required _HermesProjectionPersistenceContext? persistenceContext,
  required List<ChatMessage> ownerMessages,
  required ChatSendPlaceholderHandle? sendHandle,
  required bool allowCapturedDatabasePersistence,
  required void Function(Future<void> persistence) trackLatePersistence,
  required Duration lateSessionCleanupDeadline,
  required String? voiceContext,
  required void Function()? onRunStarting,
  required int? truncateBeforeRowId,
  required int? truncateSeenThroughRowId,
  required bool replaysStoredPrompt,
}) async {
  final configController =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  // The connection this turn runs on. A switch cancels the run before it
  // changes, so a turn that ends unstopped ended here.
  final runConnectionId = ref.read(hermesActiveConnectionIdProvider) as String?;
  HermesRunKey currentRunKey() => owner.runKey(assistantMessageId);
  bool ownsRun() => registry.owns(currentRunKey(), cancelToken: cancelToken);
  bool cancelled() =>
      cancelToken.isCancelled ||
      !ownsRun() ||
      !owner.backendContextIsCurrent(ref);

  void updateProjectionIfOwned(
    ChatMessage Function(ChatMessage current) updater,
    void Function() visibleMutation,
  ) {
    // Some transport failure branches atomically remove their registry entry
    // before publishing the final error. Projection identity is the remaining
    // generation boundary in that synchronous window; a replacement has
    // already displaced this handle and an explicit stop has finalized it.
    if (!projectionStore.update(projection, updater)) return;
    if (owner.isActive(ref)) visibleMutation();
  }

  void appendProjectedContent(String content) {
    if (content.isEmpty) return;
    if (!projectionStore.appendContent(projection, content)) return;
    if (owner.isActive(ref)) {
      notifier.appendToMessageById(assistantMessageId, content);
    }
  }

  void replaceProjectedContent(String content) {
    updateProjectionIfOwned(
      (message) => message.copyWith(content: content),
      () => notifier.replaceMessageContentById(assistantMessageId, content),
    );
  }

  void appendProjectedStatus(ChatStatusUpdate update) {
    updateProjectionIfOwned(
      (message) => _appendHermesProjectionStatus(message, update),
      () => notifier.appendStatusUpdate(assistantMessageId, update),
    );
  }

  void updateProjectedMessage(
    ChatMessage Function(ChatMessage current) updater,
  ) {
    if (!projectionStore.update(projection, updater)) return;
    if (owner.isActive(ref)) {
      notifier.updateMessageById(assistantMessageId, updater);
    }
  }

  void persistFinalizedChange(String failure) {
    final persistenceRevision = projection.persistenceRevision;
    trackLatePersistence(() async {
      try {
        final persisted = await _persistCompletedHermesProjection(
          ref,
          owner: owner,
          projectionStore: projectionStore,
          projection: projection,
          persistenceContext: persistenceContext,
          allowCapturedContextAfterRevocation: allowCapturedDatabasePersistence,
        );
        if (persisted &&
            projection.persistenceRevision == persistenceRevision) {
          projectionStore.markDurablyPersisted(projection);
        }
      } catch (_) {
        DebugLogger.error(failure, scope: 'hermes/transport');
      }
    }());
  }

  void reportTerminalCleanupError(ChatMessageError error) {
    ChatMessage updater(ChatMessage message) => message.copyWith(error: error);
    final updatedLiveProjection = projectionStore.update(projection, updater);
    final updatedFinalizedError =
        !updatedLiveProjection &&
        projectionStore.updateFinalizedError(projection, updater);
    if (updatedLiveProjection && owner.isActive(ref)) {
      notifier.updateMessageById(assistantMessageId, updater);
    } else if (updatedFinalizedError && owner.isActive(ref)) {
      // A stop-cleanup callback is allowed to add only its terminal error to a
      // finalized projection. Apply that same narrow mutation to the visible
      // row instead of re-running a provider-owned updater that could also
      // rewrite already-sealed content or status state.
      final terminalError = projection.message.error;
      notifier.updateMessageById(
        assistantMessageId,
        (message) => message.copyWith(error: terminalError),
      );
    }
    if (updatedFinalizedError) {
      // Registry cancellation settles the dispatcher before remote stop
      // cleanup necessarily finishes. Persist the late cleanup diagnostic as
      // a second idempotent snapshot so an OpenWebUI-backed Hermes segment
      // cannot lose it on process restart.
      persistFinalizedChange('terminal-cleanup-persistence-failed');
    }
  }

  // A prompt kept off a model switch counts as sent once Hermes took it,
  // even after a stop sealed its reply: only the marker leaves it then.
  void markPromptAccepted() {
    ChatMessage accepted(ChatMessage message) =>
        message.metadata?[kHermesModelSwitchKeptKey] == true
        ? message.copyWith(
            metadata: {...?message.metadata}
              ..remove(kHermesModelSwitchKeptKey),
          )
        : message;
    if (projectionStore.update(projection, accepted)) {
      if (owner.isActive(ref)) {
        notifier.updateMessageById(assistantMessageId, accepted);
      }
      return;
    }
    if (!projectionStore.removeFinalizedMetadata(
      projection,
      kHermesModelSwitchKeptKey,
    )) {
      return;
    }
    if (owner.isActive(ref)) {
      notifier.updateMessageById(assistantMessageId, accepted);
    }
    persistFinalizedChange('accepted-prompt-persistence-failed');
  }

  // Notifies about a turn that ended without being stopped, as a push for it
  // would: the reply, or its failure. Only for a native Hermes chat; a Hermes
  // turn inside an Open WebUI chat belongs to that chat.
  var announcedFinish = false;
  // Its own id: a regeneration runs into the same assistant message.
  final turnRunId = const Uuid().v4();
  // The titles known for this connection's sessions; set once the turn has
  // its service.
  Map<String, String>? knownTitles;
  void announceFinished() {
    if (announcedFinish || owner.usesOpenWebUiBackend) return;
    announcedFinish = true;
    // Hermes titles a chat during its turn; a gateway that announces no
    // title lists it by now.
    ref.invalidate(hermesSessionsProvider);
    // A stop finishes the stream too; there is no reply to tell about.
    if (registry.wasStopped(cancelToken)) return;
    final connectionId = runConnectionId;
    if (connectionId == null || connectionId.isEmpty) return;
    try {
      final message = projection.message;
      final sessionId =
          message.metadata?['hermesSessionId'] ?? capturedSessionId;
      if (sessionId is! String || sessionId.isEmpty) return;
      registry.announceCompletion(
        HermesTurnCompletion(
          connectionId: connectionId,
          sessionId: sessionId,
          message: message,
          runId: turnRunId,
          title: _hermesChatTitleAtFinish(
            ref,
            owner._conversationSnapshot,
            sessionId,
            knownTitles?[sessionId],
          ),
        ),
      );
    } catch (_) {
      DebugLogger.error(
        'turn-completion-announce-failed',
        scope: 'hermes/transport',
      );
    }
  }

  void finishOwned() {
    if (!projectionStore.finalize(projection)) return;
    announceFinished();
    if (!owner.isActive(ref)) return;
    notifier.finishStreamingMessage(
      assistantMessageId,
      ownerConversationId: owner.notifierConversationId,
      requireConversationOwner: true,
      // Live Hermes dispatches persist their projection explicitly after all
      // terminal/cleanup mutations have settled.
      persistTurn: false,
    );
  }

  void completeStreamingUiOwned() {
    if (!projectionStore.finalize(projection)) return;
    if (!owner.isActive(ref)) return;
    notifier.completeStreamingUiForMessage(
      assistantMessageId,
      ownerConversationId: owner.notifierConversationId,
      requireConversationOwner: true,
    );
  }

  void failPreflight(Object error) {
    if (!registry.complete(currentRunKey(), cancelToken: cancelToken)) return;
    ChatMessage updater(ChatMessage message) => hermesFailedMessage(
      message,
      chatErrorContentForException(error),
      surface: error is HermesGatewaySignInRequired
          ? hermesApiErrorSurface(error)
          : null,
    );
    projectionStore.update(projection, updater);
    if (owner.isActive(ref)) {
      notifier.updateMessageById(assistantMessageId, updater);
    }
    finishOwned();
    completeStreamingUiOwned();
  }

  // Ensure a stable long-term memory key before reading the service (mutating
  // the key rebuilds hermesApiServiceProvider, so read it afterwards).
  if (ref.read(hermesConfigProvider).mode == HermesBackendMode.responsesApi) {
    try {
      await configController.ensureSessionKey();
    } catch (error) {
      if (!cancelled()) failPreflight(error);
      return;
    }
  }
  if (cancelled()) return;
  final HermesBackendService? service = ref.read(hermesApiServiceProvider);
  if (service == null) {
    if (!registry.complete(currentRunKey(), cancelToken: cancelToken)) return;
    ChatMessage updater(ChatMessage message) => message.copyWith(
      error: const ChatMessageError(
        content:
            'Hermes is not configured. Add the server URL and API key in '
            'Settings → Hermes Agent.',
      ),
    );
    projectionStore.update(projection, updater);
    if (owner.isActive(ref)) {
      notifier.updateMessageById(assistantMessageId, updater);
    }
    finishOwned();
    completeStreamingUiOwned();
    return;
  }
  knownTitles = hermesKnownSessionTitles(service);

  if (service is! HermesResponsesTurnService &&
      service is! HermesDesktopTurnService) {
    if (!registry.complete(currentRunKey(), cancelToken: cancelToken)) return;
    finishOwned();
    completeStreamingUiOwned();
    return;
  }
  final isDesktop = service is HermesDesktopTurnService;
  HermesDesktopSessionOptions? desktopOptions;
  if (service is HermesDesktopTurnService) {
    final selected = ref.read(selectedModelProvider);
    final metadata = selected?.metadata;
    final usesConfiguredDefault = metadata?['hermesConfiguredDefault'] == true;
    desktopOptions = HermesDesktopSessionOptions(
      model: usesConfiguredDefault
          ? null
          : metadata?['hermesModelId']?.toString(),
      provider: usesConfiguredDefault
          ? null
          : metadata?['hermesProvider']?.toString(),
      reasoningEffort: reasoningEffort,
      fast: hermesFastTierSelection(
        supported: metadata?['hermesFast'] == true,
        selected: ref.read(hermesFastTierSelectionProvider),
      ),
    );
  }
  final endpointIdentity = HermesConfigController.connectionEndpoint(
    service.config.baseUrl,
  );
  final documentTrustConnectionIdentity = endpointIdentity == null
      ? null
      : HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: endpointIdentity,
          principalId: configController.documentTrustPrincipalId(),
        );

  // Bind a server-side Hermes session so the transcript persists and is
  // reloadable from the sessions browser. For a Hermes segment embedded in an
  // OpenWebUI chat, reuse only a session recorded by that segment—not global
  // session state that may belong to another conversation.
  var sessionId = capturedSessionRequiresConnectionIdentity
      ? reusableHermesSessionId(
          candidateSessionId: capturedSessionId,
          candidateConnectionIdentity: capturedSessionConnectionIdentity,
          currentConnectionIdentity: documentTrustConnectionIdentity,
          sensitiveValues: _hermesIdentifierSensitiveValues(service),
        )
      : validateHermesOpaqueIdentifier(
          capturedSessionId,
          sensitiveValues: _hermesIdentifierSensitiveValues(service),
        );
  var responsePreviousResponseId = responseInput == null
      ? null
      : previousResponseIdOverride;
  responsePreviousResponseId ??= responseInput == null || forceNewSession
      ? null
      : _lastHermesMetadataId(
          existingMessages,
          'hermesResponseId',
          allowNativeHermesMetadata: !capturedSessionRequiresConnectionIdentity,
          mixedProvenance: mixedSessionProvenance,
        );
  final responseStartsNewChain =
      !isDesktop && responseInput != null && responsePreviousResponseId == null;
  // The session the turn starts from. A copy's earlier messages follow the
  // turn to the session it lands in: a new chain's, or one Hermes moved a
  // chain to.
  final turnSourceSessionId = isDesktop ? null : sessionId;
  if (responseStartsNewChain) {
    // The official Responses endpoint owns the session id for a new chain; it
    // does not bind to a pre-created /api/sessions row via request headers.
    sessionId = null;
  }
  if ((sessionId == null || sessionId.isEmpty) && !responseStartsNewChain) {
    try {
      // Title the session from the first user message when this is turn one.
      final title = existingMessages.isEmpty
          ? _deriveHermesSessionTitle(input, ownerMessages)
          : null;
      final createdSessionId = service is HermesDesktopTurnService
          ? await service.createDesktopSession(
              title: title,
              options: desktopOptions!,
              cancelToken: cancelToken,
            )
          : await service.createSession(title: title, cancelToken: cancelToken);
      if (cancelled()) {
        _deleteLateHermesSessionBestEffort(
          service,
          createdSessionId,
          deadline: lateSessionCleanupDeadline,
        );
        return;
      }
      sessionId = createdSessionId;
      if (documentTrustConnectionIdentity != null) {
        try {
          await HermesLocalDocumentTrustStore.prepareNewSession(
            connectionIdentity: documentTrustConnectionIdentity,
            sessionId: createdSessionId,
          );
        } catch (_) {
          _deleteLateHermesSessionBestEffort(
            service,
            createdSessionId,
            deadline: lateSessionCleanupDeadline,
          );
          failPreflight(
            StateError('Hermes could not safely initialize this session.'),
          );
          return;
        }
        if (cancelled()) {
          _deleteLateHermesSessionBestEffort(
            service,
            createdSessionId,
            deadline: lateSessionCleanupDeadline,
          );
          return;
        }
      }
      _bindHermesSessionToConversation(
        ref,
        owner: owner,
        registry: registry,
        projectionStore: projectionStore,
        projection: projection,
        cancelToken: cancelToken,
        assistantMessageId: assistantMessageId,
        sessionId: createdSessionId,
        connectionIdentity: documentTrustConnectionIdentity,
        input: input,
        ownerMessages: ownerMessages,
        sendHandle: sendHandle,
      );
      ref.invalidate(hermesSessionsProvider);
    } catch (error) {
      if (cancelled()) return;
      if (isDesktop || forceNewSession) {
        failPreflight(error);
        return;
      }
      // Session creation failed (older server / disabled): fall back to an
      // ephemeral run with no persistence rather than failing the turn.
      sessionId = null;
    }
  }

  if (sessionId != null && sessionId.isNotEmpty) {
    _bindHermesSessionToConversation(
      ref,
      owner: owner,
      registry: registry,
      projectionStore: projectionStore,
      projection: projection,
      cancelToken: cancelToken,
      assistantMessageId: assistantMessageId,
      sessionId: sessionId,
      connectionIdentity: documentTrustConnectionIdentity,
      input: input,
      ownerMessages: ownerMessages,
      sendHandle: sendHandle,
    );
    _watchHermesSessionForPush(
      ref,
      service,
      sessionId,
      usesOpenWebUiBackend: owner.usesOpenWebUiBackend,
    );
  }

  // Hermes v0.22.1+ refuses API turns into a session another Hermes surface
  // owns. Remember that, so the chat offers to continue in a copy instead.
  void markSessionRefused(String code) {
    final refusedSessionId = sessionId;
    if (code != HermesApiErrorCode.permissionDenied ||
        refusedSessionId == null ||
        refusedSessionId.isEmpty ||
        !owner.backendContextIsCurrent(ref)) {
      return;
    }
    ref.read(hermesReadOnlySessionsProvider.notifier).mark(refusedSessionId);
  }

  // Attachments require Responses. Once a conversation enters that response
  // chain, callers continue supplying [responseInput] for later text turns.
  if (responseInput != null || isDesktop) {
    final hasLocalDocumentProvenance =
        localDocumentPromptText != null && localDocumentEnvelopes.isNotEmpty;
    Set<String>? baselineServerMessageIds;
    if (hasLocalDocumentProvenance) {
      final baselineSessionId = sessionId;
      if (baselineSessionId != null) {
        try {
          final baselineRaw = service is HermesDesktopApiService
              ? (await service.getSessionMessagesPage(
                  baselineSessionId,
                  cancelToken: cancelToken,
                )).messages
              : await service.getSessionMessages(
                  baselineSessionId,
                  cancelToken: cancelToken,
                );
          baselineServerMessageIds = baselineRaw
                  .map(
                    (raw) =>
                        _validatedHermesHistoryMessageId(raw['id'], service),
                  )
                  .whereType<String>()
                  .toSet();
        } catch (error) {
          // Without a server-history baseline, an older identical prompt
          // cannot be distinguished from the row committed by this request.
          // Fail closed and leave the envelope visible on a later reopen.
          DebugLogger.warning(
            'local-document-trust-baseline-failed',
            scope: 'hermes/sessions',
            data: <String, Object?>{'errorType': error.runtimeType.toString()},
          );
        }
        if (cancelled()) return;
      }
      // Responses owns creation of a new chain. Its returned session is
      // prepared below before the known-empty history baseline is recorded.
    }
    if (cancelled()) return;
    // Past its preflight, the turn goes to its run.
    onRunStarting?.call();
    await dispatchHermesTurn(
      startTurn: (turnCancelToken) => switch (service) {
        HermesDesktopTurnService() => service.streamDesktopResponse(
          responseInput ?? HermesChatInput.text(input),
          sessionId: sessionId,
          options: desktopOptions!,
          cancelToken: turnCancelToken,
          voiceContext: voiceContext,
          truncateBeforeRowId: truncateBeforeRowId,
          truncateSeenThroughRowId: truncateSeenThroughRowId,
        ),
        HermesResponsesTurnService() => service.streamResponseWithReasoning(
          responseInput ?? HermesChatInput.text(input),
          sessionId: sessionId,
          previousResponseId: responsePreviousResponseId,
          conversationHistory: responseStartsNewChain ? responseHistory : null,
          reasoningEffort: reasoningEffort,
          cancelToken: turnCancelToken,
        ),
        _ => throw StateError('Hermes turn transport is unavailable.'),
      },
      sensitiveValues: service.config.sensitiveValues,
      recoverResponse: service is HermesApiService
          ? hermesResponseRecoverer(service)
          : null,
      registry: registry,
      assistantMessageId: assistantMessageId,
      runKey: currentRunKey(),
      currentRunKey: currentRunKey,
      cancelToken: cancelToken,
      onSessionEstablished: (establishedSessionId) async {
        if (establishedSessionId == null || cancelled()) return;
        final requestedSessionId = sessionId;
        if (!responseStartsNewChain &&
            requestedSessionId != null &&
            establishedSessionId != requestedSessionId) {
          // Hermes moves a response chain to a fresh session when its
          // session was deleted, and reports the lineage root of a compressed
          // one. A chained turn continues wherever Hermes says it lives.
          if (responsePreviousResponseId == null || isDesktop) {
            throw StateError(
              'Hermes returned a different session for an existing-session '
              'request.',
            );
          }
          // The pre-turn history belonged to the old session; without a
          // baseline for the new one, document provenance fails closed.
          baselineServerMessageIds = null;
        }
        final responseCreatedSession = responseStartsNewChain;
        if (responseCreatedSession && documentTrustConnectionIdentity != null) {
          try {
            await HermesLocalDocumentTrustStore.prepareNewSession(
              connectionIdentity: documentTrustConnectionIdentity,
              sessionId: establishedSessionId,
            );
          } catch (_) {
            _deleteLateHermesSessionBestEffort(
              service,
              establishedSessionId,
              deadline: lateSessionCleanupDeadline,
            );
            rethrow;
          }
          if (cancelled()) {
            _deleteLateHermesSessionBestEffort(
              service,
              establishedSessionId,
              deadline: lateSessionCleanupDeadline,
            );
            return;
          }
          if (hasLocalDocumentProvenance) {
            // A new Responses chain gets a server-owned, newly allocated
            // session. Its pre-turn history is therefore known to be empty;
            // establishing that boundary lets exact document provenance be
            // recorded after the turn without trusting an older lookalike.
            baselineServerMessageIds = <String>{};
          }
        }
        if (service is HermesApiService &&
            documentTrustConnectionIdentity != null &&
            turnSourceSessionId != null &&
            turnSourceSessionId.isNotEmpty &&
            establishedSessionId != turnSourceSessionId) {
          try {
            await _carryHermesCopiedHistory(
              ref,
              service,
              connectionIdentity: documentTrustConnectionIdentity,
              fromSessionId: turnSourceSessionId,
              toSessionId: establishedSessionId,
            );
          } catch (_) {
            // Bound to it, the new session would reopen without the copy's
            // earlier messages. The turn fails instead and the chat keeps
            // its session, so a retry carries them again; a new chain's
            // session is removed (a moved chain's may be an older one).
            if (responseCreatedSession) {
              _deleteLateHermesSessionBestEffort(
                service,
                establishedSessionId,
                deadline: lateSessionCleanupDeadline,
              );
            }
            rethrow;
          }
        }
        sessionId = establishedSessionId;
        _bindHermesSessionToConversation(
          ref,
          owner: owner,
          registry: registry,
          projectionStore: projectionStore,
          projection: projection,
          cancelToken: cancelToken,
          assistantMessageId: assistantMessageId,
          sessionId: establishedSessionId,
          connectionIdentity: documentTrustConnectionIdentity,
          input: input,
          ownerMessages: ownerMessages,
          sendHandle: sendHandle,
        );
        if (responseCreatedSession) {
          ref.invalidate(hermesSessionsProvider);
          _watchHermesSessionForPush(
            ref,
            service,
            establishedSessionId,
            usesOpenWebUiBackend: owner.usesOpenWebUiBackend,
          );
        }
      },
      onSessionRefused: markSessionRefused,
      // Saved during a restart with no response to follow: a Hermes chat
      // looks for the answer in its session. An OpenWebUI chat keeps the
      // note; its Hermes reply is stored only when a turn ends.
      onQueued: () {
        final followed = sessionId;
        if (service is! HermesResponsesTurnService ||
            owner.usesOpenWebUiBackend ||
            followed == null ||
            followed.isEmpty) {
          return;
        }
        unawaited(
          _followQueuedHermesAnswer(
            ref,
            service: service,
            sessionId: followed,
            owner: owner,
            notifier: notifier,
            assistantMessageId: assistantMessageId,
          ).catchError((Object error) {
            // Minutes later the chat may be gone with its providers.
            DebugLogger.warning(
              'queued-answer-follow-failed',
              scope: 'hermes/transport',
              data: <String, Object?>{
                'errorType': error.runtimeType.toString(),
              },
            );
          }),
        );
      },
      onCompletedSuccessfully: () async {
        final committedSessionId = sessionId;
        final committedBaselineMessageIds = baselineServerMessageIds;
        if (committedSessionId == null ||
            localDocumentPromptText == null ||
            localDocumentEnvelopes.isEmpty ||
            committedBaselineMessageIds == null ||
            documentTrustConnectionIdentity == null ||
            !owner.backendContextIsCurrent(ref)) {
          return;
        }
        await _rememberCommittedHermesLocalDocumentPrompt(
          service: service,
          connectionIdentity: documentTrustConnectionIdentity,
          sessionId: committedSessionId,
          promptText: localDocumentPromptText,
          documentEnvelopes: localDocumentEnvelopes,
          baselineMessageIds: committedBaselineMessageIds,
          cancelToken: cancelToken,
        );
      },
      appendContent: appendProjectedContent,
      replaceContent: replaceProjectedContent,
      appendStatus: appendProjectedStatus,
      prefillComposer: (text) {
        if (!owner.isActive(ref)) return;
        ref
            .read(composerTextInsertionProvider.notifier)
            .insert(targetId: chatComposerTextInsertionTargetId, text: text);
      },
      onTurnAccepted: markPromptAccepted,
      onPromptStored: (rowId) {
        if (!owner.isActive(ref) || !ownsRun()) return;
        final shown = ref.read(chatMessagesProvider) as List<ChatMessage>;
        final reply = shown.indexWhere(
          (message) => message.id == assistantMessageId,
        );
        final prompt = reply < 0
            ? -1
            : shown.lastIndexWhere((message) => message.role == 'user', reply);
        if (prompt < 0) return;
        // Row ids only grow: one the chat already holds is not this turn's.
        for (final message in shown) {
          final known = message.metadata?[kHermesRowIdMeta];
          if (known is int && known >= rowId) return;
        }
        notifier.updateMessageById(
          shown[prompt].id,
          (message) => message.copyWith(
            // A text kept from an earlier read is that row's, which a
            // regenerate replaced: the row is what finds the turn now.
            metadata: {...?message.metadata, kHermesRowIdMeta: rowId}
              ..remove(kHermesStoredPromptMeta),
          ),
        );
      },
      // Kept on its model, the chat gets its message back to send there,
      // and its picker back to that model.
      onModelSwitchDeclined: (declined) {
        final kept = hermesModelKeptOverSwitch(
          ref.read(modelsProvider).value ?? const <Model>[],
          previousModel: declined.previousModel,
          previousProvider: declined.previousProvider,
        );
        // The note speaks for the model the chat stayed on. A prompt sent
        // for the first time never reached the session, so history actions
        // skip it; a replayed one is still the session's.
        updateProjectedMessage(
          (message) => message.copyWith(
            model: kept?.id ?? message.model,
            metadata: {
              ...?message.metadata,
              'modelName': ?kept?.name,
              if (!replaysStoredPrompt) kHermesModelSwitchKeptKey: true,
            },
          ),
        );
        if (!owner.isActive(ref)) return;
        // Given back only to an empty composer: a draft begun meanwhile is
        // left as it is, and the words stay in the chat to copy.
        ref
            .read(composerTextInsertionProvider.notifier)
            .insert(
              targetId: chatComposerTextInsertionTargetId,
              text: input,
              onlyIntoEmpty: true,
            );
        if (kept != null) ref.read(selectedModelProvider.notifier).set(kept);
      },
      updateMessage: updateProjectedMessage,
      finishStreaming: finishOwned,
      completeStreamingUi: completeStreamingUiOwned,
    );
    return;
  }

  if (cancelled()) return;

  // Hermes Runs does not interpret a prior run id as conversation state.
  // Replay a bounded visible transcript explicitly on every text turn; this
  // is the documented Runs contract and also lets reopened server sessions
  // continue when their message rows do not expose response identifiers.
  final conversationHistory = _hermesVisibleHistory(
    existingMessages,
    inputImagesSupported: false,
  );

  if (service is! HermesApiService) {
    failPreflight(StateError('Hermes Responses API is unavailable.'));
    return;
  }

  // A crash can leave the session's previous run `unknown`; Hermes then holds
  // every new turn in the session until a client acknowledges that run. A
  // chat reopened from Hermes has no run ids, so fall back to the one
  // remembered when that run failed.
  final runSessionId = sessionId == null || sessionId.isEmpty
      ? null
      : sessionId;
  final unsettledRunId = runSessionId == null
      ? null
      : _lastFailedHermesRunId(existingMessages) ??
            ref.read(hermesUnsettledRunsProvider)[runSessionId] as String?;
  if (unsettledRunId != null) {
    final settled = await settleUnknownHermesRun(
      service,
      unsettledRunId,
      cancelToken: cancelToken,
    );
    if (cancelled()) return;
    if (settled) {
      ref
          .read(hermesUnsettledRunsProvider.notifier)
          .forget(runSessionId!, runId: unsettledRunId);
    }
  }

  // Past its preflight, the turn goes to its run.
  onRunStarting?.call();
  await dispatchHermesRun(
    service: service,
    registry: registry,
    assistantMessageId: assistantMessageId,
    runKey: currentRunKey(),
    currentRunKey: currentRunKey,
    input: input,
    sessionId: sessionId,
    conversationHistory: conversationHistory,
    reasoningEffort: reasoningEffort,
    cancelToken: cancelToken,
    appendContent: appendProjectedContent,
    replaceContent: replaceProjectedContent,
    appendStatus: appendProjectedStatus,
    updateMessage: updateProjectedMessage,
    reportStopError: reportTerminalCleanupError,
    onSessionRefused: markSessionRefused,
    finishStreaming: finishOwned,
    completeStreamingUi: completeStreamingUiOwned,
  );

  final finalMessage = projection.message;
  final runId = finalMessage.metadata?['hermesRunId'];
  if (runSessionId == null ||
      runId is! String ||
      runId.isEmpty ||
      !owner.backendContextIsCurrent(ref)) {
    return;
  }
  final unsettledRuns = ref.read(hermesUnsettledRunsProvider.notifier);
  if (finalMessage.error == null) {
    // Hermes took this turn, so an earlier failed run no longer holds it.
    unsettledRuns.forget(runSessionId);
  } else {
    unsettledRuns.remember(runSessionId, runId);
  }
}

/// The run id of the newest Hermes `/v1/runs` answer when that answer ended
/// in an error, which is when its outcome may still be unknown to Hermes.
String? _lastFailedHermesRunId(List<ChatMessage> messages) {
  for (final message in messages.reversed) {
    if (message.role != 'assistant') continue;
    final metadata = message.metadata;
    if (metadata?['transport'] != kHermesTransport) return null;
    final runId = metadata?['hermesRunId'];
    if (runId is! String || runId.isEmpty || message.error == null) {
      return null;
    }
    return runId;
  }
  return null;
}

/// Waits in the background for the answer of the message Hermes saved in
/// [sessionId] during a restart, and shows it in [assistantMessageId] once
/// it is there: the turn had no response to follow, and the message is
/// never sent again. Stops when the chat is left or something else is
/// sent; when the time allowed runs out, says to look again later. Each
/// change reaches the open conversation, as a finished reply's does.
Future<void> _followQueuedHermesAnswer(
  dynamic ref, {
  required HermesBackendService service,
  required String sessionId,
  required _HermesConversationOwner owner,
  required ChatMessagesNotifier notifier,
  required String assistantMessageId,
}) async {
  List<ChatMessage> messages() => ref.read(chatMessagesProvider);
  bool current() =>
      owner.isActive(ref) && messages().lastOrNull?.id == assistantMessageId;
  void update(ChatMessage Function(ChatMessage message) updater) {
    // Nothing to change once the turn has left the chat, and then the
    // conversation is not rewritten either.
    if (!owner.isActive(ref) ||
        !messages().any((message) => message.id == assistantMessageId)) {
      return;
    }
    notifier
      ..updateMessageById(assistantMessageId, updater)
      .._syncConversationStateAfterStreamingUpdate();
  }

  List<ChatStatusUpdate> settled(
    List<ChatStatusUpdate> history,
    String description,
  ) => [
    for (final status in history)
      if (status.action == kHermesQueuedAnswerAction)
        status.copyWith(description: description, done: true)
      else
        status,
  ];

  update(
    (message) => message.copyWith(
      statusHistory: [
        ...message.statusHistory,
        // Done, as the turn has already settled: a settled turn shows only
        // statuses that are. What comes of the wait replaces its words.
        const ChatStatusUpdate(
          action: kHermesQueuedAnswerAction,
          description: kHermesQueuedAnswerWaitingMessage,
          done: true,
        ),
      ],
    ),
  );
  HermesQueuedAnswer outcome;
  try {
    int? baseline;
    try {
      baseline = (await service.getSessionMessages(sessionId)).length;
    } catch (_) {
      // Taken from the first read that works instead, looked for often.
    }
    outcome = await awaitHermesQueuedAnswer(
      readTranscript: () => service.getSessionMessages(sessionId),
      isCurrent: current,
      baseline: baseline,
    );
  } catch (error) {
    DebugLogger.warning(
      'queued-answer-follow-failed',
      scope: 'hermes/transport',
      data: <String, Object?>{'errorType': error.runtimeType.toString()},
    );
    outcome = const HermesQueuedAnswerPending();
  }
  // Read again here: something else may have been sent while the last
  // look was under way.
  if (outcome is HermesQueuedAnswerArrived && !current()) {
    outcome = const HermesQueuedAnswerAbandoned();
  }
  switch (outcome) {
    case HermesQueuedAnswerArrived(:final rows):
      final placeholder = messages()
          .where((message) => message.id == assistantMessageId)
          .firstOrNull;
      final reply = hermesMessagesToChatMessages(
        rows,
        modelId: placeholder?.model,
        sensitiveValues: service.config.sensitiveValues,
      ).lastWhere((message) => message.role == 'assistant');
      update(
        (message) => message.copyWith(
          content: reply.content,
          files: reply.files,
          attachmentIds: reply.attachmentIds,
          // The answer's response id, so the next turn continues from it.
          metadata: {...?message.metadata, ...?reply.metadata},
          statusHistory: [
            ...settled(
              message.statusHistory,
              kHermesQueuedAnswerArrivedMessage,
            ),
            ...reply.statusHistory,
          ],
        ),
      );
    case HermesQueuedAnswerPending():
    case HermesQueuedAnswerAbandoned():
      update(
        (message) => message.copyWith(
          statusHistory: settled(
            message.statusHistory,
            kHermesQueuedAnswerLateMessage,
          ),
        ),
      );
  }
}

@visibleForTesting
Future<void> dispatchHermesRunFromChatForTest(
  dynamic ref, {
  required String assistantMessageId,
  ChatMessage? assistantSeed,
  required String input,
  required List<ChatMessage> existingMessages,
  bool forceNewSession = false,
  String? previousResponseIdOverride,
  HermesChatInput? responseInput,
  List<Map<String, dynamic>>? responseHistory,
  String? localDocumentPromptText,
  List<String> localDocumentEnvelopes = const <String>[],
  Duration lateSessionCleanupDeadline = _hermesLateSessionCleanupDeadline,
}) {
  // This seam deliberately snapshots before invoking the async dispatcher so
  // tests exercise the same ownership boundary as production callers.
  final capturedSeed =
      assistantSeed ??
      (ref.read(chatMessagesProvider) as List<ChatMessage>)
          .where((message) => message.id == assistantMessageId)
          .firstOrNull ??
      ChatMessage(
        id: assistantMessageId,
        role: 'assistant',
        content: '',
        timestamp: DateTime.now(),
        isStreaming: true,
        metadata: const <String, dynamic>{'transport': kHermesTransport},
      );
  return _dispatchHermesRunFromChat(
    ref,
    assistantMessageId: assistantMessageId,
    assistantSeed: capturedSeed,
    input: input,
    existingMessages: existingMessages,
    forceNewSession: forceNewSession,
    previousResponseIdOverride: previousResponseIdOverride,
    responseInput: responseInput,
    responseHistory: responseHistory,
    localDocumentPromptText: localDocumentPromptText,
    localDocumentEnvelopes: localDocumentEnvelopes,
    reasoningEffort: ref.read(configuredReasoningEffortProvider),
    lateSessionCleanupDeadline: lateSessionCleanupDeadline,
  );
}

Future<bool> _persistCompletedHermesProjection(
  dynamic ref, {
  required _HermesConversationOwner owner,
  required _HermesRunProjectionStore projectionStore,
  required _HermesRunProjection projection,
  _HermesProjectionPersistenceContext? persistenceContext,
  bool allowCapturedContextAfterRevocation = false,
}) async {
  if (!owner.usesOpenWebUiBackend) return true;
  // Freeze the exact generation before the first provider/lease/lock await.
  // A concurrent approval callback may replace [projection.message], but it
  // must never change the bytes this attempt writes.
  final messageSnapshot = projection.message;
  final revisionSnapshot = projection.persistenceRevision;
  final compactApprovalSnapshot = projection.approvalCompacted;
  bool ownsCapturedPersistence() =>
      projectionStore.isCurrent(projection) &&
      (allowCapturedContextAfterRevocation ||
          (ref != null && owner.backendContextIsCurrent(ref)));
  if (!projection.finalized || !ownsCapturedPersistence()) {
    return false;
  }
  bool ownsSnapshotRevision() =>
      ownsCapturedPersistence() &&
      projection.persistenceRevision == revisionSnapshot;
  final database = owner._mutationOwner.openWebUiDatabase;
  final recordedChatId = owner._conversationId;
  if (database == null || recordedChatId == null || recordedChatId.isEmpty) {
    return false;
  }
  if (persistenceContext == null && ref == null) return false;
  final manager =
      persistenceContext?.databaseManager ??
      ref.read(databaseManagerProvider) as DatabaseManager;
  final lease = manager.tryAcquireLease(database);
  // Captured ownership permits an old account's exact database to finish its
  // write; it never permits writing through a managed database that has begun
  // closing. Every detached/late attempt must hold its own lifetime lease.
  final databaseRequiresLifetimeLease =
      persistenceContext?.databaseRequiresLifetimeLease == true ||
      manager.serverIdForDatabase(database) != null;
  if (databaseRequiresLifetimeLease && lease == null) {
    return false;
  }
  try {
    final locks =
        persistenceContext?.chatLocks ??
        ref.read(chatLocksProvider) as ChatLocks;
    final now =
        (persistenceContext?.clock ?? ref.read(syncClockProvider) as SyncClock)
            .nowEpochSeconds();
    var wroteSnapshot = false;
    final resolvedChatId = await persistWithResolvedDirectConversationOwner(
      locks: locks,
      recordedChatId: recordedChatId,
      resolveCurrentId: (candidate) async {
        if (!ownsCapturedPersistence()) {
          return null;
        }
        return resolveDurableChatMessageOwner(
          database,
          recordedChatId: candidate,
          messageId: messageSnapshot.id,
          expectedRole: 'assistant',
        );
      },
      persist: (currentId) async {
        if (!ownsSnapshotRevision()) return;
        MessageRowData row;
        if (compactApprovalSnapshot) {
          final durable = await database.messagesDao.getMessage(
            currentId,
            messageSnapshot.id,
          );
          if (durable == null || !ownsSnapshotRevision()) return;
          final payload = jsonDecode(durable.payload) as Map<String, dynamic>;
          final metadata = Map<String, dynamic>.from(
            payload['metadata'] is Map
                ? (payload['metadata'] as Map).cast<String, dynamic>()
                : const <String, dynamic>{},
          );
          final durableApproval = metadata[kHermesApprovalMeta];
          final snapshotApproval =
              messageSnapshot.metadata?[kHermesApprovalMeta];
          if (snapshotApproval is! Map) return;
          if (durableApproval is Map &&
              (durableApproval['runId'] != snapshotApproval['runId'] ||
                  durableApproval['approvalId'] !=
                      snapshotApproval['approvalId'])) {
            return;
          }
          metadata[kHermesApprovalMeta] = <String, dynamic>{
            if (durableApproval is Map)
              ...durableApproval.cast<String, dynamic>(),
            'runId': snapshotApproval['runId'],
            'approvalId': snapshotApproval['approvalId'],
            'state': snapshotApproval['state'],
          };
          payload['metadata'] = metadata;
          final snapshotError = messageSnapshot.error;
          if (snapshotError != null) {
            // A compact approval write normally patches metadata only. A stop
            // cleanup diagnostic is also terminal state, and must survive a
            // process restart when it arrives after compaction.
            payload['error'] = snapshotError.toJson();
          }
          row = MessageRowData(
            id: durable.id,
            chatId: currentId,
            parentId: durable.parentId,
            role: durable.role,
            content: durable.content,
            model: durable.model,
            createdAt: durable.createdAt,
            orderIndex: durable.orderIndex,
            payload: payload,
          );
        } else {
          row = _directMessageRow(
            chatId: currentId,
            message: messageSnapshot,
            parentId: messageSnapshot.metadata?['parentId']?.toString(),
            childrenIds: message_tree
                .chatMessageChildrenIds(messageSnapshot)
                .toList(growable: false),
            orderIndex: 0,
            assistantTransport: kHermesTransport,
          );
        }
        // The lock may have waited behind another writer. Suppress a stale
        // snapshot before it can enqueue an obsolete updateChat operation.
        if (!ownsSnapshotRevision()) return;
        await database.chatsDao.appendMessagesWithUpdateOp(
          chatId: currentId,
          messages: <MessageRowData>[row],
          currentMessageId: compactApprovalSnapshot ? null : messageSnapshot.id,
          updatedAt: now,
          enqueueUpdate: true,
          enqueueCompletion: false,
        );
        wroteSnapshot = true;
      },
    );
    if (!wroteSnapshot || !ownsSnapshotRevision()) return false;
    final capturedProvenance =
        persistenceContext?.mixedSessionProvenance ??
        (ref == null
            ? null
            : _captureHermesMixedSessionProvenance(
                ref,
                owner: owner,
                databaseManager: manager,
              ));
    if (capturedProvenance != null) {
      try {
        await _rememberMixedHermesMessageProvenance(messageSnapshot, (
          storageAccountIdentity: capturedProvenance.storageAccountIdentity,
          conversationId: resolvedChatId,
        ));
      } catch (_) {
        // The assistant row is durable, but without the separate local proof
        // its serialized session/continuation metadata remains untrusted and
        // the next turn safely creates a fresh Hermes session.
        DebugLogger.warning(
          'mixed-session-provenance-persist-failed',
          scope: 'hermes/transport',
        );
      }
    }
    if (!ownsSnapshotRevision()) return false;
    if (resolvedChatId == owner._conversationId) {
      return true;
    }
    owner.bindOpenWebUiRemap(resolvedChatId);
    projectionStore.rebind(projection, owner.runKey(messageSnapshot.id));
    return ownsSnapshotRevision();
  } finally {
    await lease?.release();
  }
}

/// Serializes approval-state snapshots that arrive after stream persistence.
///
/// Approval HTTP callbacks can outlive both the card and the run dispatcher.
/// This coordinator retains only the dispatch's exact owner/projection and
/// coalesces revisions through the store's existing persistence CAS. A failed
/// exact revision stays retained for the ordinary owner-adoption retry instead
/// of spinning in the background.
final class _HermesApprovalPersistenceCoordinator {
  _HermesApprovalPersistenceCoordinator({
    required this.owner,
    required this.projectionStore,
    required this.projection,
    required this.persistenceContext,
    required this.allowCapturedContextAfterRevocation,
  });

  final _HermesConversationOwner owner;
  final _HermesRunProjectionStore projectionStore;
  final _HermesRunProjection projection;
  final _HermesProjectionPersistenceContext persistenceContext;
  final bool allowCapturedContextAfterRevocation;
  bool _draining = false;

  void schedule() {
    if (_draining || !projectionStore.approvalPersistenceIsReady(projection)) {
      return;
    }
    _draining = true;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    int? attemptedRevision;
    try {
      while (projectionStore.approvalPersistenceIsReady(projection)) {
        if (!projectionStore.beginPersistenceRetry(projection)) break;
        final persistenceRevision = projection.persistenceRevision;
        attemptedRevision = persistenceRevision;
        var persisted = false;
        try {
          persisted = await _persistCompletedHermesProjection(
            null,
            owner: owner,
            projectionStore: projectionStore,
            projection: projection,
            persistenceContext: persistenceContext,
            allowCapturedContextAfterRevocation:
                allowCapturedContextAfterRevocation,
          );
        } catch (_) {
          // Provider/database failures may contain reflected credentials.
          DebugLogger.error(
            'approval-projection-persistence-failed',
            scope: 'hermes/transport',
          );
        }
        final persistedExactRevision =
            persisted &&
            projectionStore.isCurrent(projection) &&
            projection.persistenceRevision == persistenceRevision;
        final revisionChanged =
            projectionStore.isCurrent(projection) &&
            projection.persistenceRevision != persistenceRevision;
        projectionStore.finishPersistenceRetry(
          projection,
          persisted: persistedExactRevision,
          retryLatestRevision: !persistedExactRevision && revisionChanged,
        );
        if (persistedExactRevision ||
            !projectionStore.isCurrent(projection) ||
            projection.persistenceRevision == persistenceRevision) {
          break;
        }
      }
    } catch (_) {
      // Keep this detached task incapable of reporting an unhandled error if
      // its provider container is disposed while the HTTP callback unwinds.
      DebugLogger.error(
        'approval-persistence-coordinator-failed',
        scope: 'hermes/transport',
      );
    } finally {
      _draining = false;
      if (projectionStore.approvalPersistenceIsReady(projection) &&
          attemptedRevision != projection.persistenceRevision) {
        schedule();
      }
    }
  }
}

void _retryHermesProjectionPersistenceAfterAdoption(
  dynamic ref, {
  required Conversation conversation,
  required _HermesRunProjectionStore projectionStore,
  required _HermesRunProjection projection,
}) {
  if (!projectionStore.beginPersistenceRetry(projection)) return;
  final owner = _HermesConversationOwner.capture(ref, conversation);
  if (!owner.usesOpenWebUiBackend ||
      owner.runKey(projection.message.id) != projection.key) {
    projectionStore.finishPersistenceRetry(projection, persisted: false);
    return;
  }

  unawaited(() async {
    var persisted = false;
    final persistenceRevision = projection.persistenceRevision;
    try {
      persisted = await _persistCompletedHermesProjection(
        ref,
        owner: owner,
        projectionStore: projectionStore,
        projection: projection,
      );
    } catch (_) {
      // Database/provider errors can contain reflected credentials. The next
      // owner adoption retries again; diagnostics identify only this site.
      DebugLogger.error('projection-retry-failed', scope: 'hermes/transport');
    } finally {
      projectionStore.finishPersistenceRetry(
        projection,
        persisted:
            persisted && projection.persistenceRevision == persistenceRevision,
      );
    }
  }());
}

/// A REST copy's earlier messages live only on this device (see
/// [HermesCopiedHistoryStore]). When the copy moves to another session (a
/// new Responses chain's, or one Hermes moved its chain to), they follow it
/// with the turns the copy stored: Hermes gives the new session neither, so
/// reopening it would drop them. When those turns are over the bound a copy
/// may keep, the earlier messages alone follow. Throws when none can be kept
/// for the new session.
Future<void> _carryHermesCopiedHistory(
  dynamic ref,
  HermesApiService service, {
  required String connectionIdentity,
  required String fromSessionId,
  required String toSessionId,
}) async {
  final store =
      ref.read(hermesCopiedHistoryStoreProvider) as HermesCopiedHistoryStore;
  final saved = await store.load(
    connectionIdentity: connectionIdentity,
    sessionId: fromSessionId,
  );
  if (saved == null) return;
  // The copy's own turns join them when they can be read; without them
  // the earlier messages still follow, rather than none.
  List<Map<String, dynamic>> own = const [];
  try {
    own = await service.getSessionMessages(fromSessionId);
  } catch (error) {
    DebugLogger.warning(
      'copied-history-carry-read-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
  final merged = mergeHermesCopiedHistory(saved, own);
  final kept = await store.save(
    connectionIdentity: connectionIdentity,
    sessionId: toSessionId,
    messages: merged,
  );
  if (kept.isNotEmpty || merged.isEmpty) return;
  // The newest of the copy's own messages alone is over the bound, so none
  // was kept: the earlier messages are, without the copy's own turns.
  DebugLogger.warning('copied-history-carry-trimmed', scope: 'hermes/sessions');
  final earlier = await store.save(
    connectionIdentity: connectionIdentity,
    sessionId: toSessionId,
    messages: saved,
  );
  if (earlier.isEmpty && saved.isNotEmpty) {
    throw StateError("Hermes could not keep this chat's earlier messages.");
  }
}
