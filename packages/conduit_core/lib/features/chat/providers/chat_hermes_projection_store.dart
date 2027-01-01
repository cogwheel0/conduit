part of 'chat_providers.dart';

// Hermes runs are allowed to continue while their conversation is not the
// visible one. Keep their render state bound to the run owner so navigation
// cannot either redirect an event into the newly visible chat or silently drop
// it. Final snapshots are retained only as a bounded recovery bridge; the
// Hermes server remains authoritative for native Hermes session history.
const int _maxRetainedHermesProjections = 32;
const int _maxRetainedHermesProjectionBytes = 32 * 1024 * 1024;
const Duration _hermesLateSessionCleanupDeadline = Duration(seconds: 5);
const int _maxHermesReplayHistoryCharacters = 512 * 1024;
const int _maxHermesReplayRemoteImageUrlCharacters = 8 * 1024;
const int _maxHermesReplayJsonNodes = 10000;
const int _maxHermesPersistedAttachmentScanItems = 512;

@visibleForTesting
final hermesProjectionRetentionLimitsProvider =
    Provider<({int maxProjections, int maxBytes})>(
      (ref) => (
        maxProjections: _maxRetainedHermesProjections,
        maxBytes: _maxRetainedHermesProjectionBytes,
      ),
    );

@visibleForTesting
final hermesTurnStartPostCommitHookProvider = Provider<void Function()?>(
  (ref) => null,
);

@visibleForTesting
final hermesLocalDocumentServiceProvider = Provider<HermesLocalDocumentService>(
  (ref) => HermesLocalDocumentService(),
);

@visibleForTesting
final directLocalDocumentServiceProvider = Provider<DirectLocalDocumentService>(
  (ref) => DirectLocalDocumentService(),
);

final _hermesRunProjectionStoreProvider = Provider<_HermesRunProjectionStore>((
  ref,
) {
  final limits = ref.watch(hermesProjectionRetentionLimitsProvider);
  return _HermesRunProjectionStore(
    maxRetainedProjections: limits.maxProjections,
    maxRetainedBytes: limits.maxBytes,
  );
});

final class _HermesRunProjection {
  _HermesRunProjection({
    required this.key,
    required this.cancelToken,
    required this.message,
    required bool requiresDurablePersistence,
  }) : requiresDurablePersistence = requiresDurablePersistence,
       durablePersistenceComplete = !requiresDurablePersistence,
       contentBuffer = StringBuffer(message.content);

  HermesRunKey key;
  final CancelToken cancelToken;
  ChatMessage message;
  final StringBuffer contentBuffer;
  bool contentBufferDirty = false;
  final bool requiresDurablePersistence;
  bool finalized = false;
  bool dispatchSettled = false;
  bool primaryPersistenceSettled = false;
  bool durablePersistenceComplete;
  bool recoveryDelivered = false;
  bool persistenceRetryInFlight = false;
  bool approvalPersistencePending = false;
  bool approvalCompacted = false;
  void Function()? approvalPersistenceScheduler;

  /// What finds the turn in a transcript ([HermesKeptTurn]).
  Set<int> turnRowIds = const <int>{};
  List<int> holes = const [];

  /// Words are missing after what there is now, or those last missed are back.
  void wordsMissed(bool missed) {
    if (missed) {
      holes = [...holes, contentBuffer.length];
    } else if (holes.isNotEmpty) {
      holes = holes.sublist(0, holes.length - 1);
    }
  }
  ChatMessage? question;
  int lastRowBefore = 0;
  int askedSinceRow = 0;
  int? sentAfterRow;

  /// Keeps the turn over a restart, where a chat stores it.
  _HermesOpenTurnKeeper? keeper;

  void keepOpen(
    dynamic ref,
    _HermesConversationOwner owner,
    _HermesRunProjectionStore store,
    _HermesProjectionPersistenceContext? context,
  ) {
    final AppDatabase? database;
    final DatabaseManager databaseManager;
    if (context != null) {
      database = requiresDurablePersistence
          ? owner._mutationOwner.openWebUiDatabase
          : null;
      databaseManager = context.databaseManager;
    } else {
      // A gateway says itself what runs in a session.
      if (ref.read(hermesApiServiceProvider) is! HermesApiService) return;
      database = _deviceDatabaseOrNull(ref);
      if (database == null) return;
      databaseManager =
          ref.read(directLocalDatabaseManagerProvider) as DatabaseManager;
    }
    if (database == null) return;
    keeper = _HermesOpenTurnKeeper(
      ref,
      owner: owner,
      store: store,
      projection: this,
      context: context,
      databaseManager: databaseManager,
      database: database,
    )..begin();
  }

  /// What is kept of the turn, for a transcript that has its answer [at] some
  /// place. One [takenOff] the chat is not to be found again by its question; a
  /// running one can't be.
  HermesKeptTurn keptTurn({required int? at, required bool takenOff}) =>
      HermesKeptTurn(
        answer: message,
        finished: finalized,
        holes: holes,
        rows: turnRowIds,
        question: finalized && takenOff ? null : question,
        after: lastRowBefore,
        askedSince: askedSinceRow,
        sentAfter: sentAfterRow,
        at: at,
      );

  /// Notes the row that the started [turn] comes after.
  Future<HermesResponseStream> started(
    Future<HermesResponseStream> turn, {
    required CancelToken stop,
    required void Function() onStopFailed,
  }) async {
    // Before it has begun, too: its prompt can be on its way as it is stopped.
    unawaited(
      hermesStopUnheard(stop).then((_) {
        try {
          onStopFailed();
        } catch (_) {
          // Its chat is closed by now: nobody is left to tell.
        }
      }),
    );
    final stream = await turn;
    unawaited(
      stream.newestRowBefore?.then((row) {
        sentAfterRow = row;
        keeper?.look();
      }),
    );
    return stream;
  }

  /// Notes the turn's [rows], which find it without its question: that may hold
  /// pictures, and is let go.
  void turnStoredIn(Set<int> rows) {
    if (rows.isEmpty) return;
    turnRowIds = rows;
    question = null;
  }

  /// What of [question] tells it from another ([hermesSameQuestion]): its words
  /// and its files' names, not the pictures themselves.
  static ChatMessage _asAsked(ChatMessage question) => ChatMessage(
    id: question.id,
    role: question.role,
    content: question.content,
    timestamp: question.timestamp,
    attachmentIds: question.attachmentIds,
    files: [
      for (final file in question.files ?? const <Map<String, dynamic>>[])
        {
          for (final MapEntry(:key, :value) in file.entries)
            if (value is String && value.length <= 1024) key: value,
        },
    ],
  );

  /// Notes what this answers, of its chat's messages [shown] as it was sent.
  void rememberQuestion(List<ChatMessage> shown) {
    final reply = shown.indexWhere((next) => next.id == message.id);
    if (reply < 1) return;
    final asked = shown.lastIndexWhere((next) => next.role == 'user', reply);
    if (asked < 0) return;
    final question = this.question = _asAsked(shown[asked]);
    for (final (index, earlier) in shown.take(asked).indexed) {
      final row = hermesChatMessageRowId(earlier) ?? 0;
      if (row > lastRowBefore) {
        lastRowBefore = row;
        askedSinceRow = 0;
      } else if (row == 0 &&
          earlier.role == 'user' &&
          !hermesUserTurnNeverSent(shown, index) &&
          hermesSameQuestion(earlier, question)) {
        askedSinceRow++;
      }
    }
  }

  /// What tells the waiting alerts about this answer's prompts.
  HermesPromptWatch? prompts;
  int persistenceRevision = 0;
  int retainedBytes = 0;
}

final class _HermesProjectionPersistenceContext {
  const _HermesProjectionPersistenceContext({
    required this.databaseManager,
    required this.chatLocks,
    required this.clock,
    required this.databaseRequiresLifetimeLease,
    required this.mixedSessionProvenance,
  });

  final DatabaseManager databaseManager;
  final ChatLocks chatLocks;
  final SyncClock clock;
  final _HermesMixedSessionProvenance? mixedSessionProvenance;

  /// Whether the captured database belonged to [databaseManager] while the
  /// dispatch still held its original lifetime lease.
  ///
  /// A manager deliberately removes its reverse lookup immediately before the
  /// physical close begins. Detached approval callbacks must not reinterpret
  /// that missing lookup as an unmanaged test database and issue SQL against a
  /// closing executor.
  final bool databaseRequiresLifetimeLease;
}

List<_HermesRunProjection> _hermesAnswersWithHoles(ProviderContainer container) {
  final shown = {
    for (final message in container.read(chatMessagesProvider)) message.id,
  };
  return [
    for (final projection
        in container.read(_hermesRunProjectionStoreProvider)._finalized)
      if (projection.holes.isNotEmpty &&
          !projection.recoveryDelivered &&
          shown.contains(projection.message.id))
        projection,
  ];
}

/// Whether one of the answers that [container]'s chat shows lacks words that Hermes
/// stores: nobody has read them there yet.
bool hermesAnswersHaveHoles(ProviderContainer container) =>
    _hermesAnswersWithHoles(container).isNotEmpty;

/// Whether [rows], the chat's session as it is stored, have all of those answers as far
/// as they came here.
bool hermesHolesAreFilledBy(ProviderContainer container, List<ChatMessage> rows) {
  final turns = [
    for (final projection in _hermesAnswersWithHoles(container))
      projection.keptTurn(at: null, takenOff: false),
  ];
  final found = joinHermesKeptTurns(rows, turns).found;
  return turns.every((turn) => found[turn]?.whole ?? false);
}

/// Whether answer [answerId] of chat [chatId] is being written here.
bool _writesHermesAnswer(Ref ref, String chatId, String answerId) => ref
    .read(_hermesRunProjectionStoreProvider)
    .writes(answerId, chat: {chatId});

final class _HermesRunProjectionStore {
  /// The turns in chats of Hermes's own that were left at a gateway since the start, by
  /// their connections and sessions, with what they answer. Nothing of them is kept:
  /// Hermes has the chat.
  final leftAtGateways =
      <(String, String), ({_OpenHermesTurn turn, ChatMessage? question})>{};

  _HermesRunProjectionStore({
    this.maxRetainedProjections = _maxRetainedHermesProjections,
    this.maxRetainedBytes = _maxRetainedHermesProjectionBytes,
    this.debugOnContentMaterialized,
  });

  final int maxRetainedProjections;
  final int maxRetainedBytes;
  @visibleForTesting
  final void Function()? debugOnContentMaterialized;
  final Map<HermesRunKey, _HermesRunProjection> _byKey = {};
  final LinkedHashSet<_HermesRunProjection> _finalized = LinkedHashSet();
  final Map<String, int> _asks = {};
  int _retainedBytes = 0;

  /// How many questions were asked from here in the chat of [ownerConversationId].
  int asksIn(String ownerConversationId) => _asks[ownerConversationId] ?? 0;

  int asks(String ownerConversationId) =>
      _asks[ownerConversationId] = asksIn(ownerConversationId) + 1;

  _HermesRunProjection begin(
    HermesRunKey key, {
    required CancelToken cancelToken,
    required ChatMessage initialMessage,
    required bool requiresDurablePersistence,
  }) {
    final existing = _byKey[key];
    if (existing != null && identical(existing.cancelToken, cancelToken)) {
      return existing;
    }
    if (existing != null) _remove(existing);
    final projection = _HermesRunProjection(
      key: key,
      cancelToken: cancelToken,
      message: initialMessage,
      requiresDurablePersistence: requiresDurablePersistence,
    );
    _byKey[key] = projection;
    asks(key.ownerConversationId);
    return projection;
  }

  /// The prompt watches of the runs whose answer asks question [requestId],
  /// in [session] when it is known.
  Iterable<HermesPromptWatch> promptsAsking(
    String requestId,
    String? session,
  ) => [
    for (final projection in _byKey.values)
      if (projection.message.metadata?[kHermesDecisionMeta]
          case {'requestId': final String id}
          when id == requestId &&
              (session == null ||
                  _decisionSession(projection.message) == session))
        ?projection.prompts,
  ];

  bool isCurrent(_HermesRunProjection projection) =>
      identical(_byKey[projection.key], projection);

  bool update(
    _HermesRunProjection projection,
    ChatMessage Function(ChatMessage current) updater,
  ) {
    if (!isCurrent(projection) || projection.finalized) return false;
    final current = _materializeContent(projection);
    final updated = updater(current);
    _replaceProjectionMessage(projection, current: current, updated: updated);
    projection.persistenceRevision += 1;
    projection.keeper?.look();
    return true;
  }

  /// [projection]'s answer as it is now, also while it is written.
  ChatMessage read(_HermesRunProjection projection) =>
      _materializeContent(projection);

  /// Whether answer [messageId] is being written here, in the chat that goes by the ids
  /// [chat]. A copy of the chat has an answer of the same id.
  bool writes(String messageId, {required Set<String> chat}) {
    final owners = {
      for (final id in chat) ...[
        openWebUiChatMutationOwnerScope(id),
        hermesChatMutationOwnerScope(id),
      ],
    };
    return _byKey.values.any(
      (projection) =>
          !projection.finalized &&
          projection.message.id == messageId &&
          owners.contains(projection.key.ownerConversationId),
    );
  }

  /// Stores what each running answer has by now, of a chat that isn't shown, too:
  /// the app may be ended before one does.
  Future<void> storeRunning() => Future.wait([
    for (final projection in _byKey.values)
      if (!projection.finalized) ?projection.keeper?.storeWords(),
  ]);

  /// Nothing is written of the running [answers] any more. Gives what cancels them.
  List<CancelToken> leave(Set<String> answers) {
    final left = [
      for (final projection in _byKey.values)
        if (!projection.finalized && answers.contains(projection.message.id))
          projection,
    ]..forEach(discard);
    return [for (final projection in left) projection.cancelToken];
  }

  bool appendContent(_HermesRunProjection projection, String content) {
    if (content.isEmpty || !isCurrent(projection) || projection.finalized) {
      return false;
    }
    projection
      ..contentBuffer.write(content)
      ..contentBufferDirty = true
      ..persistenceRevision += 1;
    return true;
  }

  bool updateCurrent(
    HermesRunKey key,
    ChatMessage Function(ChatMessage current) updater,
  ) {
    final projection = _byKey[key];
    if (projection == null || projection.finalized) return false;
    final current = _materializeContent(projection);
    final updated = updater(current);
    _replaceProjectionMessage(projection, current: current, updated: updated);
    projection.persistenceRevision += 1;
    projection.keeper?.look();
    return true;
  }

  ({bool found, bool changed, HermesRunKey? key}) updateApprovalForGeneration({
    required CancelToken cancelToken,
    required String messageId,
    required String runId,
    required String approvalId,
    required String expectedState,
    required String nextState,
    String? given,
  }) {
    final projection = _byKey.values
        .where((candidate) => identical(candidate.cancelToken, cancelToken))
        .firstOrNull;
    if (projection == null) {
      return (found: false, changed: false, key: null);
    }
    final updated = transitionHermesApproval(
      _materializeContent(projection),
      messageId: messageId,
      runId: runId,
      approvalId: approvalId,
      expectedState: expectedState,
      nextState: nextState,
      given: given,
    );
    if (updated == null) {
      return (found: true, changed: false, key: projection.key);
    }
    projection.prompts?.observe(updated);
    final retainedForRecovery = _finalized.contains(projection);
    if (retainedForRecovery) _retainedBytes -= projection.retainedBytes;
    projection
      ..message = updated
      ..persistenceRevision += 1
      ..durablePersistenceComplete = projection.finalized
          ? !projection.requiresDurablePersistence
          : projection.durablePersistenceComplete
      ..approvalPersistencePending =
          projection.approvalPersistencePending ||
          (projection.finalized && projection.requiresDurablePersistence)
      ..retainedBytes = projection.finalized
          ? _estimateHermesProjectionBytes(projection)
          : 0;
    if (projection.finalized &&
        projection.primaryPersistenceSettled &&
        _hermesApprovalResolutionInFlight(projection.message)) {
      if (retainedForRecovery) _retainedBytes += projection.retainedBytes;
      _compactResolvingApproval(projection);
    } else if (retainedForRecovery) {
      _retainedBytes += projection.retainedBytes;
      if (projection.retainedBytes > maxRetainedBytes) {
        _removeFromRecoveryCache(projection);
      } else {
        _trimFinalized();
      }
    }
    _scheduleApprovalPersistenceIfReady(projection);
    return (found: true, changed: true, key: projection.key);
  }

  /// Cancellation settles the visible stream before owner-bound remote cleanup
  /// finishes. Permit only a newly reported terminal cleanup error after that
  /// point; content/status/approval events remain sealed against hostile late
  /// stream delivery.
  bool updateFinalizedError(
    _HermesRunProjection projection,
    ChatMessage Function(ChatMessage current) updater,
  ) {
    if (!isCurrent(projection) || !projection.finalized) return false;
    final current = _materializeContent(projection);
    final updated = updater(current);
    if (updated.error == null || updated.error == current.error) {
      return false;
    }
    return _replaceFinalizedMessage(
      projection,
      current.copyWith(error: updated.error),
    );
  }

  /// Drops metadata [key] from a finalized projection's message, and nothing
  /// else: a fact about the turn that arrived after a stop sealed it.
  bool removeFinalizedMetadata(_HermesRunProjection projection, String key) {
    if (!isCurrent(projection) || !projection.finalized) return false;
    final current = _materializeContent(projection);
    final metadata = current.metadata;
    if (metadata == null || !metadata.containsKey(key)) return false;
    return _replaceFinalizedMessage(
      projection,
      current.copyWith(metadata: {...metadata}..remove(key)),
    );
  }

  bool _replaceFinalizedMessage(
    _HermesRunProjection projection,
    ChatMessage message,
  ) {
    final retainedForRecovery = _finalized.contains(projection);
    if (retainedForRecovery) _retainedBytes -= projection.retainedBytes;
    projection
      ..message = message
      ..persistenceRevision += 1
      ..durablePersistenceComplete = !projection.requiresDurablePersistence
      ..retainedBytes = _estimateHermesProjectionBytes(projection);
    if (retainedForRecovery) _retainedBytes += projection.retainedBytes;
    if (projection.retainedBytes > maxRetainedBytes) {
      // Reject the oversized newcomer itself. Letting it evict older bounded
      // snapshots first would let one hostile response flush the whole cache.
      _removeFromRecoveryCache(projection);
      return true;
    }
    _trimFinalized();
    return true;
  }

  bool finalize(_HermesRunProjection projection) {
    if (!isCurrent(projection)) return false;
    if (projection.finalized) return true;
    projection.prompts?.end();
    final current = _materializeContent(projection);
    projection
      ..message = current.copyWith(isStreaming: false)
      ..finalized = true
      ..persistenceRevision += 1
      ..retainedBytes = _estimateHermesProjectionBytes(projection);
    // The finalized message now owns the immutable content. Keeping the
    // accumulator would retain a second, unaccounted copy for every recovery
    // projection in the bounded cache.
    projection.contentBuffer.clear();
    _finalized.add(projection);
    _retainedBytes += projection.retainedBytes;
    if (projection.retainedBytes > maxRetainedBytes) {
      _removeFromRecoveryCache(projection);
      // Eviction affects navigation recovery only. The transport still owned
      // this generation, so callers must finish the exact visible bubble.
      return true;
    }
    _trimFinalized();
    return true;
  }

  void markDispatchSettled(_HermesRunProjection projection) {
    if (!isCurrent(projection)) return;
    projection.dispatchSettled = true;
    _scheduleApprovalPersistenceIfReady(projection);
    _retireUnrecoverableSettledProjection(projection);
  }

  void markDurablyPersisted(_HermesRunProjection projection) {
    if (!isCurrent(projection)) return;
    projection
      ..durablePersistenceComplete = true
      ..approvalPersistencePending = false;
    _trimFinalized();
    _retireUnrecoverableSettledProjection(projection);
  }

  void markPrimaryPersistenceSettled(
    _HermesRunProjection projection, {
    required bool persisted,
  }) {
    if (!isCurrent(projection)) return;
    projection.primaryPersistenceSettled = true;
    if (persisted) {
      projection
        ..durablePersistenceComplete = true
        ..approvalPersistencePending = false;
    }
    // The turn-start placeholder is already durable. Even when the rich
    // primary snapshot fails, retain the in-flight decision as a compact
    // record so a later result can patch that exact row without pinning an
    // oversized response outside the recovery budget.
    _compactResolvingApproval(projection);
    _scheduleApprovalPersistenceIfReady(projection);
    _trimFinalized();
    _retireUnrecoverableSettledProjection(projection);
  }

  void bindApprovalPersistenceScheduler(
    _HermesRunProjection projection,
    void Function() scheduler,
  ) {
    if (!isCurrent(projection)) return;
    projection.approvalPersistenceScheduler = scheduler;
    _scheduleApprovalPersistenceIfReady(projection);
  }

  void markRecoveryDelivered(_HermesRunProjection projection) {
    if (!isCurrent(projection) || !projection.finalized) return;
    projection.recoveryDelivered = true;
  }

  bool beginPersistenceRetry(_HermesRunProjection projection) {
    if (!isCurrent(projection) ||
        !projection.finalized ||
        !projection.dispatchSettled ||
        projection.durablePersistenceComplete ||
        projection.persistenceRetryInFlight) {
      return false;
    }
    projection.persistenceRetryInFlight = true;
    return true;
  }

  void finishPersistenceRetry(
    _HermesRunProjection projection, {
    required bool persisted,
    bool retryLatestRevision = false,
  }) {
    if (!isCurrent(projection)) return;
    projection.persistenceRetryInFlight = false;
    if (persisted) {
      projection
        ..durablePersistenceComplete = true
        ..approvalPersistencePending = false;
      _trimFinalized();
    } else {
      _scheduleApprovalPersistenceIfReady(projection);
    }
    if (!retryLatestRevision) {
      _retireUnrecoverableSettledProjection(projection);
    }
  }

  bool approvalPersistenceIsReady(_HermesRunProjection projection) =>
      isCurrent(projection) &&
      projection.approvalPersistencePending &&
      projection.finalized &&
      projection.primaryPersistenceSettled &&
      projection.dispatchSettled &&
      !projection.durablePersistenceComplete &&
      !projection.persistenceRetryInFlight;

  void _compactResolvingApproval(_HermesRunProjection projection) {
    if (!isCurrent(projection) ||
        projection.approvalCompacted ||
        !projection.requiresDurablePersistence ||
        !_hermesApprovalResolutionInFlight(projection.message)) {
      return;
    }
    final approval = projection.message.metadata?[kHermesApprovalMeta];
    if (approval is! Map) return;
    final compactApproval = <String, dynamic>{
      'state': 'resolving',
      'runId': approval['runId'],
      'approvalId': approval['approvalId'],
    };
    projection.approvalCompacted = true;
    _removeFromRecoveryCache(projection);
    projection
      ..message = ChatMessage(
        id: projection.message.id,
        role: 'assistant',
        content: '',
        timestamp: projection.message.timestamp,
        isStreaming: false,
        // Remote stop cleanup can finish before an approval callback returns.
        // Compaction may discard rich render state, but it must not discard the
        // terminal diagnostic that the cleanup path already sealed.
        error: projection.message.error,
        metadata: <String, dynamic>{
          'transport': kHermesTransport,
          kHermesApprovalMeta: compactApproval,
        },
      )
      ..retainedBytes = _estimateHermesProjectionBytes(projection);
  }

  bool rebind(_HermesRunProjection projection, HermesRunKey nextKey) {
    if (!isCurrent(projection)) return false;
    if (projection.key == nextKey) return true;
    final displaced = _byKey[nextKey];
    if (displaced != null && !identical(displaced, projection)) {
      _remove(displaced);
    }
    _byKey.remove(projection.key);
    projection.key = nextKey;
    _byKey[nextKey] = projection;
    return true;
  }

  void discard(_HermesRunProjection projection) {
    if (isCurrent(projection)) _remove(projection);
  }

  List<_HermesRunProjection> forOwner({
    required String ownerConversationId,
    required HermesRunBackendIdentity? backendIdentity,
  }) {
    final available = <_HermesRunProjection>[];
    for (final projection in _byKey.values.toList(growable: false)) {
      if (projection.key.ownerConversationId != ownerConversationId ||
          projection.key.backendIdentity != backendIdentity) {
        continue;
      }
      // A finalized projection rejected by the hard recovery-cache budget is
      // kept generation-addressable only until its exact primary durability
      // attempt settles. It must never become an unaccounted navigation cache.
      if (projection.finalized &&
          !_finalized.contains(projection) &&
          !(projection.approvalCompacted &&
              projection.approvalPersistencePending)) {
        continue;
      }
      if (projection.finalized &&
          projection.dispatchSettled &&
          projection.durablePersistenceComplete &&
          projection.recoveryDelivered &&
          !_hermesApprovalResolutionInFlight(projection.message)) {
        // The prior adoption consumed this recovery bridge. Retire it when a
        // later authoritative adoption arrives, leaving a window for any
        // owner-bound stop-cleanup diagnostic to land in between.
        _remove(projection);
        continue;
      }
      _materializeContent(projection);
      available.add(projection);
    }
    return List<_HermesRunProjection>.unmodifiable(available);
  }

  void _trimFinalized() {
    while (_finalized.length > maxRetainedProjections ||
        _retainedBytes > maxRetainedBytes) {
      // Durable/native snapshots are expendable recovery bridges. Preserve a
      // failed OpenWebUI write for retry ahead of a newcomer whose primary
      // write has not run yet; that newcomer can leave the recovery cache and
      // still persist through its exact in-flight generation.
      final recoverable = _finalized
          .where(
            (candidate) =>
                candidate.durablePersistenceComplete &&
                !_hermesApprovalResolutionInFlight(candidate.message),
          )
          .firstOrNull;
      final primaryNotAttempted = _finalized
          .where(
            (candidate) =>
                candidate.requiresDurablePersistence &&
                !candidate.primaryPersistenceSettled,
          )
          .lastOrNull;
      final victim = recoverable ?? primaryNotAttempted ?? _finalized.first;
      _removeFromRecoveryCache(victim);
    }
  }

  void _scheduleApprovalPersistenceIfReady(_HermesRunProjection projection) {
    if (!approvalPersistenceIsReady(projection)) return;
    projection.approvalPersistenceScheduler?.call();
  }

  void _retireUnrecoverableSettledProjection(_HermesRunProjection projection) {
    if (!projection.finalized ||
        _finalized.contains(projection) ||
        !projection.dispatchSettled ||
        !projection.primaryPersistenceSettled ||
        projection.persistenceRetryInFlight ||
        (projection.approvalCompacted &&
            (_hermesApprovalResolutionInFlight(projection.message) ||
                projection.approvalPersistencePending))) {
      return;
    }
    if (identical(_byKey[projection.key], projection)) {
      _byKey.remove(projection.key);
    }
  }

  void _removeFromRecoveryCache(_HermesRunProjection projection) {
    if (_finalized.remove(projection)) {
      _retainedBytes -= projection.retainedBytes;
      if (_retainedBytes < 0) _retainedBytes = 0;
    }
    _retireUnrecoverableSettledProjection(projection);
  }

  void _remove(_HermesRunProjection projection) {
    projection.prompts?.end();
    if (identical(_byKey[projection.key], projection)) {
      _byKey.remove(projection.key);
    }
    _removeFromRecoveryCache(projection);
  }

  ChatMessage _materializeContent(_HermesRunProjection projection) {
    if (!projection.contentBufferDirty) return projection.message;
    final content = projection.contentBuffer.toString();
    debugOnContentMaterialized?.call();
    projection
      ..message = projection.message.copyWith(content: content)
      ..contentBufferDirty = false;
    return projection.message;
  }

  void _replaceProjectionMessage(
    _HermesRunProjection projection, {
    required ChatMessage current,
    required ChatMessage updated,
  }) {
    projection.message = updated;
    projection.prompts?.observe(updated);
    if (updated.content == current.content) return;
    projection.contentBuffer
      ..clear()
      ..write(updated.content);
    projection.contentBufferDirty = false;
  }
}

bool _hermesApprovalResolutionInFlight(ChatMessage message) {
  final approval = message.metadata?[kHermesApprovalMeta];
  return approval is Map && approval['state'] == 'resolving';
}

int _estimateHermesProjectionBytes(_HermesRunProjection projection) {
  final estimator = _HermesProjectionSizeEstimator(
    saturationLimit: _maxRetainedHermesProjectionBytes + 1,
  );
  estimator.addMessage(projection.message);
  if (projection.question case final question?) estimator.addMessage(question);
  return estimator.bytes;
}

/// Saturating, cycle-safe estimate for the complete retained message graph.
///
/// Provider JSON can contain deeply nested maps/lists, while regenerated
/// messages add typed versions, files, source metadata, and code results. The
/// estimator deliberately saturates instead of trying to measure past the
/// retention limit; an unknown/non-JSON object is treated as oversized because
/// it cannot be persisted safely either.
final class _HermesProjectionSizeEstimator {
  _HermesProjectionSizeEstimator({required this.saturationLimit});

  static const int _maxDepth = 64;
  static const int _maxNodes = 100000;
  static const int _containerOverhead = 24;
  static const int _scalarOverhead = 8;

  final int saturationLimit;
  final Set<Object> _seenContainers = HashSet<Object>.identity();
  int _nodes = 0;
  int bytes = 0;

  bool get _saturated => bytes >= saturationLimit;

  void _addBytes(int amount) {
    if (_saturated || amount <= 0) return;
    final remaining = saturationLimit - bytes;
    bytes = amount >= remaining ? saturationLimit : bytes + amount;
  }

  bool _beginNode() {
    if (_saturated) return false;
    _nodes++;
    if (_nodes > _maxNodes) {
      bytes = saturationLimit;
      return false;
    }
    return true;
  }

  void _addString(String? value) {
    if (value == null || !_beginNode()) return;
    _addBytes(_scalarOverhead + (value.length * 2));
  }

  void _addScalar(Object? value) {
    if (value == null || !_beginNode()) return;
    if (value is String) {
      _addBytes(_scalarOverhead + (value.length * 2));
    } else {
      _addBytes(_scalarOverhead);
    }
  }

  void _addJson(Object? value, [int depth = 0]) {
    if (value == null || _saturated) return;
    if (depth > _maxDepth || !_beginNode()) {
      bytes = saturationLimit;
      return;
    }
    switch (value) {
      case String string:
        _addBytes(_scalarOverhead + (string.length * 2));
      case num() || bool():
        _addBytes(_scalarOverhead);
      case Map map:
        if (!_seenContainers.add(map)) return;
        _addBytes(_containerOverhead);
        for (final entry in map.entries) {
          if (_saturated) break;
          final key = entry.key;
          if (key is String) {
            _addString(key);
          } else {
            // JSON persistence cannot represent arbitrary key objects.
            bytes = saturationLimit;
            break;
          }
          _addJson(entry.value, depth + 1);
        }
      case List list:
        if (!_seenContainers.add(list)) return;
        _addBytes(_containerOverhead);
        for (final item in list) {
          if (_saturated) break;
          _addJson(item, depth + 1);
        }
      default:
        bytes = saturationLimit;
    }
  }

  void _addStrings(Iterable<String> values) {
    _addBytes(_containerOverhead);
    for (final value in values) {
      if (_saturated) break;
      _addString(value);
    }
  }

  void _addError(ChatMessageError? error) {
    if (error == null || !_beginNode()) return;
    _addString(error.content);
  }

  void _addStatus(ChatStatusUpdate status) {
    if (!_beginNode()) return;
    _addString(status.action);
    _addString(status.description);
    _addScalar(status.done);
    _addScalar(status.hidden);
    _addScalar(status.count);
    _addString(status.query);
    _addStrings(status.queries);
    _addStrings(status.urls);
    _addBytes(_containerOverhead);
    for (final item in status.items) {
      if (_saturated || !_beginNode()) break;
      _addString(item.title);
      _addString(item.link);
      _addString(item.snippet);
      _addJson(item.metadata);
    }
    _addScalar(status.occurredAt);
  }

  void _addSource(ChatSourceReference source) {
    if (!_beginNode()) return;
    _addString(source.id);
    _addString(source.title);
    _addString(source.url);
    _addString(source.snippet);
    _addString(source.type);
    _addJson(source.metadata);
  }

  void _addCodeExecution(ChatCodeExecution execution) {
    if (!_beginNode()) return;
    _addString(execution.id);
    _addString(execution.name);
    _addString(execution.language);
    _addString(execution.code);
    _addJson(execution.metadata);
    final result = execution.result;
    if (result == null || !_beginNode()) return;
    _addString(result.output);
    _addString(result.error);
    _addJson(result.metadata);
    _addBytes(_containerOverhead);
    for (final file in result.files) {
      if (_saturated || !_beginNode()) break;
      _addString(file.name);
      _addString(file.url);
      _addJson(file.metadata);
    }
  }

  void _addRichAssistantFields({
    required List<Map<String, dynamic>>? files,
    required List<Map<String, dynamic>>? output,
    required List<Map<String, dynamic>>? embeds,
    required List<ChatSourceReference> sources,
    required List<String> followUps,
    required List<ChatCodeExecution> codeExecutions,
    required Map<String, dynamic>? usage,
    required ChatMessageError? error,
  }) {
    _addJson(files);
    _addJson(output);
    _addJson(embeds);
    _addBytes(_containerOverhead);
    for (final source in sources) {
      if (_saturated) break;
      _addSource(source);
    }
    _addStrings(followUps);
    _addBytes(_containerOverhead);
    for (final execution in codeExecutions) {
      if (_saturated) break;
      _addCodeExecution(execution);
    }
    _addJson(usage);
    _addError(error);
  }

  void _addVersion(ChatMessageVersion version) {
    if (!_beginNode()) return;
    _addString(version.id);
    _addString(version.content);
    _addScalar(version.timestamp);
    _addString(version.model);
    _addString(version.modelName);
    _addRichAssistantFields(
      files: version.files,
      output: version.output,
      embeds: version.embeds,
      sources: version.sources,
      followUps: version.followUps,
      codeExecutions: version.codeExecutions,
      usage: version.usage,
      error: version.error,
    );
  }

  void addMessage(ChatMessage message) {
    _addString(message.id);
    _addString(message.role);
    _addString(message.content);
    _addScalar(message.timestamp);
    _addString(message.model);
    _addScalar(message.isStreaming);
    final attachmentIds = message.attachmentIds;
    if (attachmentIds != null) _addStrings(attachmentIds);
    _addJson(message.metadata);
    _addBytes(_containerOverhead);
    for (final status in message.statusHistory) {
      if (_saturated) break;
      _addStatus(status);
    }
    _addRichAssistantFields(
      files: message.files,
      output: message.output,
      embeds: message.embeds,
      sources: message.sources,
      followUps: message.followUps,
      codeExecutions: message.codeExecutions,
      usage: message.usage,
      error: message.error,
    );
    _addBytes(_containerOverhead);
    for (final version in message.versions) {
      if (_saturated) break;
      _addVersion(version);
    }
  }
}

/// Exercises the real store's byte-retention policy without exposing its
/// mutable implementation to production callers.
@visibleForTesting
List<String> retainedHermesProjectionIdsForTest(
  List<ChatMessage> finalizedMessages, {
  required int maxRetainedBytes,
  int maxRetainedProjections = _maxRetainedHermesProjections,
}) {
  final store = _HermesRunProjectionStore(
    maxRetainedBytes: maxRetainedBytes,
    maxRetainedProjections: maxRetainedProjections,
  );
  for (final message in finalizedMessages) {
    final key = hermesRunKey(
      ownerConversationId: 'test-owner',
      assistantMessageId: message.id,
    );
    final projection = store.begin(
      key,
      cancelToken: CancelToken(),
      initialMessage: message,
      requiresDurablePersistence: false,
    );
    store.finalize(projection);
  }
  return store._finalized
      .map((projection) => projection.message.id)
      .toList(growable: false);
}

@visibleForTesting
({
  String beforeMetadataBoundary,
  String afterMetadataBoundary,
  String beforeFinalize,
  String finalizedContent,
  int finalizedBufferLength,
  int materializationCount,
})
bufferedHermesProjectionContentForTest(Iterable<String> chunks) {
  var materializationCount = 0;
  final store = _HermesRunProjectionStore(
    debugOnContentMaterialized: () => materializationCount += 1,
  );
  final projection = store.begin(
    hermesRunKey(
      ownerConversationId: 'test-owner',
      assistantMessageId: 'test-assistant',
    ),
    cancelToken: CancelToken(),
    initialMessage: ChatMessage(
      id: 'test-assistant',
      role: 'assistant',
      content: 'seed:',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      isStreaming: true,
    ),
    requiresDurablePersistence: false,
  );
  final chunkList = chunks.toList(growable: false);
  final boundary = chunkList.length ~/ 2;
  for (var index = 0; index < boundary; index += 1) {
    store.appendContent(projection, chunkList[index]);
  }
  final beforeMetadataBoundary = projection.message.content;
  store.update(
    projection,
    (message) => message.copyWith(
      metadata: const <String, dynamic>{'transport': kHermesTransport},
    ),
  );
  final afterMetadataBoundary = projection.message.content;
  for (var index = boundary; index < chunkList.length; index += 1) {
    store.appendContent(projection, chunkList[index]);
  }
  final beforeFinalize = projection.message.content;
  store.finalize(projection);
  return (
    beforeMetadataBoundary: beforeMetadataBoundary,
    afterMetadataBoundary: afterMetadataBoundary,
    beforeFinalize: beforeFinalize,
    finalizedContent: projection.message.content,
    finalizedBufferLength: projection.contentBuffer.length,
    materializationCount: materializationCount,
  );
}

/// Regression seam for compact approval snapshots that leave the bounded
/// recovery cache while an approval decision still needs a durable retry.
@visibleForTesting
bool failedCompactedHermesApprovalRemainsAdoptableForTest() {
  final store = _HermesRunProjectionStore(
    maxRetainedProjections: 1,
    maxRetainedBytes: 1024,
  );
  final cancelToken = CancelToken();
  final key = (
    ownerConversationId: 'test-owner',
    assistantMessageId: 'approval-assistant',
    backendIdentity: null,
  );
  final projection = store.begin(
    key,
    cancelToken: cancelToken,
    initialMessage: ChatMessage(
      id: key.assistantMessageId,
      role: 'assistant',
      content: 'rich response that is compacted',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      isStreaming: true,
      metadata: const <String, dynamic>{
        'transport': kHermesTransport,
        kHermesApprovalMeta: <String, dynamic>{
          'state': 'resolving',
          'runId': 'run-id',
          'approvalId': 'approval-id',
        },
      },
    ),
    requiresDurablePersistence: true,
  );
  store.finalize(projection);
  store.markPrimaryPersistenceSettled(projection, persisted: false);
  store.markDispatchSettled(projection);
  final resolution = store.updateApprovalForGeneration(
    cancelToken: cancelToken,
    messageId: key.assistantMessageId,
    runId: 'run-id',
    approvalId: 'approval-id',
    expectedState: 'resolving',
    nextState: 'approved',
  );
  if (!resolution.changed || !store.beginPersistenceRetry(projection)) {
    return false;
  }
  store.finishPersistenceRetry(projection, persisted: false);
  return store
      .forOwner(
        ownerConversationId: key.ownerConversationId,
        backendIdentity: null,
      )
      .contains(projection);
}
