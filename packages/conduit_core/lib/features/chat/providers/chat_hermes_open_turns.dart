part of 'chat_providers.dart';

/// What tells a turn from every other, for as long as its end isn't stored, or heard:
/// the connection it was sent with, and what Hermes calls it there. [after] is the
/// newest row its session had before.
///
/// Kept on this device alone ([SyncMetaDao.keepOpenHermesTurn]): in the database of
/// the chat's account, and for a chat of Hermes's own in the device's. What the answer's own row says of it is the
/// server's to change, and is no reason to ask a Hermes.
typedef _OpenHermesTurn = ({
  String connection,
  String session,
  String? run,
  String? response,
  String? mode,
  int? after,
});

_OpenHermesTurn? _openHermesTurnOf(ChatMessage answer, int? after) {
  final metadata = answer.metadata ?? const <String, dynamic>{};
  String? named(String key) => validateHermesOpaqueIdentifier(metadata[key]);
  final connection = metadata[kHermesConnectionIdentityMetadataKey];
  final session = named('hermesSessionId');
  if (session == null || connection is! String || connection.isEmpty) {
    return null;
  }
  return (
    connection: connection,
    session: session,
    run: named('hermesRunId'),
    response: named('hermesResponseId'),
    mode: metadata['hermesTransportMode'] as String?,
    after: after,
  );
}

/// What an answer says of [turn].
Map<String, dynamic> _openHermesTurnMetadata(_OpenHermesTurn turn) => {
  'transport': kHermesTransport,
  kHermesConnectionIdentityMetadataKey: turn.connection,
  'hermesSessionId': turn.session,
  'hermesRunId': ?turn.run,
  'hermesResponseId': ?turn.response,
  'hermesTransportMode': ?turn.mode,
};

Map<String, Object?> _openHermesTurnToJson(_OpenHermesTurn turn) => {
  'connection': turn.connection,
  'session': turn.session,
  'run': ?turn.run,
  'response': ?turn.response,
  'mode': ?turn.mode,
  'after': ?turn.after,
};

_OpenHermesTurn? _openHermesTurnFrom(Map<String, dynamic>? json) =>
    switch (json) {
      {'connection': final String connection, 'session': final String session}
          when (json['run'] is String?) &&
              (json['response'] is String?) &&
              (json['mode'] is String?) &&
              (json['after'] is int?) =>
        (
          connection: connection,
          session: session,
          run: json['run'] as String?,
          response: json['response'] as String?,
          mode: json['mode'] as String?,
          after: json['after'] as int?,
        ),
      _ => null,
    };

/// Keeps [projection]'s turn findable while it runs, and what its answer has by now:
/// once its session or run is known, at each prompt that waits for the person, and as
/// the app leaves the front ([_HermesRunProjectionStore.storeRunning]).
final class _HermesOpenTurnKeeper {
  _HermesOpenTurnKeeper(
    this._ref, {
    required this.owner,
    required this.store,
    required this.projection,
    required this.context,
    required this.databaseManager,
    required this.database,
  });

  final dynamic _ref;
  final _HermesConversationOwner owner;
  final _HermesRunProjectionStore store;
  final _HermesRunProjection projection;

  /// How the answer is stored. Null in a chat of Hermes's own: Hermes stores it.
  final _HermesProjectionPersistenceContext? context;
  final DatabaseManager databaseManager;
  final AppDatabase database;

  /// The chat that is kept of. A chat of Hermes's own is one once it has a session.
  String? get _chatId =>
      context != null || isNativeHermesConversation(owner._conversationSnapshot)
      ? owner._conversationId
      : null;

  /// What the answer has is taken under the chat's lock, so it never goes over newer
  /// words.
  Future<bool> storeSoFar() async =>
      context != null &&
      await _persistCompletedHermesProjection(
    _ref,
    owner: owner,
    projectionStore: store,
    projection: projection,
    persistenceContext: context,
    soFar: true,
  );

  (_OpenHermesTurn, String)? _kept;
  (_OpenHermesTurn, String)? _writing;
  Future<void> _last = Future<void>.value();

  /// A new turn in the answer's place: whoever asks after the one before is too late.
  void begin() {
    if (_chatId case final chat?) {
      (_ref.read(_hermesAsksProvider) as _HermesAsks).overtaken(
        chat,
        projection.message.id,
      );
    }
    _next(() async {
      if (_chatId case final chat?) {
        await database.syncMetaDao.dropOpenHermesTurn(
          chat,
          projection.message.id,
        );
      }
    });
  }

  void look() {
    if (projection.finalized) return;
    final message = projection.message;
    final turn = _openHermesTurnOf(message, projection.sentAfterRow);
    if (turn == null) return;
    // Hermes's own chat is asked for by the run.
    if (context == null &&
        (_chatId == null || (turn.run ?? turn.response) == null)) {
      return;
    }
    final asks = [
      for (final key in const [kHermesApprovalMeta, kHermesDecisionMeta])
        switch (message.metadata?[key]) {
          {'state': final Object state} && final Map card =>
            '${card['approvalId'] ?? card['requestId']}:$state',
          _ => '',
        },
    ].join('/');
    final now = (turn, asks);
    if (_kept == now || _writing == now) return;
    _writing = now;
    _next(() async {
      try {
        final chat = _chatId;
        if (_kept?.$1 != turn && chat != null) {
          await database.syncMetaDao.keepOpenHermesTurn(
            chat,
            message.id,
            _openHermesTurnToJson(turn),
          );
        }
        _kept = now;
        await storeSoFar();
      } finally {
        if (_writing == now) _writing = null;
      }
    });
  }

  Future<void> storeWords() {
    look();
    _next(storeSoFar);
    return _last;
  }

  /// The turn is over. One whose end wasn't heard, or [stored], is asked after again.
  void ended({required bool stored}) {
    final message = projection.message;
    if (!stored ||
        (message.error?.turnMayHaveRun ?? false) ||
        message.metadata?[kHermesRunAwaitingAnswerKey] == true) {
      return;
    }
    _next(() async {
      if (_chatId case final chat?) {
        await database.syncMetaDao.dropOpenHermesTurn(chat, message.id);
      }
    });
  }

  void _next(Future<void> Function() write) {
    _last = _last.then((_) async {
      final leased =
          context?.databaseRequiresLifetimeLease ??
          databaseManager.serverIdForDatabase(database) != null;
      final lease = databaseManager.tryAcquireLease(database);
      if (leased && lease == null) {
        _writing = null;
        return;
      }
      try {
        await write();
      } catch (error) {
        DebugLogger.error(
          'open-turn-not-kept',
          scope: 'hermes/transport',
          data: {'errorType': error.runtimeType.toString()},
        );
      } finally {
        await lease?.release();
      }
    });
  }
}

/// How a turn ended, as Hermes says it later: a gateway's [whole] answer with its
/// [tools], or the [text] an API server ends a run or a response with.
typedef _HermesEnd = ({
  String? whole,
  List<ChatStatusUpdate> tools,
  String? text,
  String status,
});

/// The session of [turn] as [service] has it now, cleaned as a live answer is: it is
/// stored, and uploaded.
Future<List<ChatMessage>> _hermesRowsNow(
  HermesDesktopTurnService service,
  _OpenHermesTurn turn,
) async => hermesMessagesToChatMessages(
  await service.getCurrentSessionMessages(turn.session),
  modelId: kHermesDefaultModelId,
  sensitiveValues: hermesSentSecrets(service),
);

/// Asks [service] how [turn], which answers [question], ended, for as long as it still
/// runs there. Null where it was cancelled, or a gateway has no answer to it.
Future<_HermesEnd?> _askHermesForEnd(
  HermesBackendService service,
  _OpenHermesTurn turn, {
  required ChatMessage? question,
  required CancelToken cancelToken,
  required HermesReachWait reach,
  required void Function(List<HermesRunEvent> waiting) onPrompts,
}) async {
  try {
    if (service is HermesApiService) {
      final ended = await recoverHermesCheckpoint(
        service: service,
        runId: turn.run,
        responseId: turn.response,
        transportMode: turn.mode,
        cancelToken: cancelToken,
        maxExtendedPolls: 720,
        reach: reach,
        onPendingControls: onPrompts,
      );
      return ended == null
          ? null
          : (
              whole: null,
              tools: const <ChatStatusUpdate>[],
              text: ended.text,
              status: ended.status,
            );
    }
    if (service is! HermesDesktopTurnService) return null;
    final after = turn.after;
    // Without it, an answer to the same words from earlier can't be told from this.
    if (question == null || after == null) return null;
    var idle = false;
    for (var looks = 0; !cancelToken.isCancelled; looks++) {
      try {
        final rows = await _hermesRowsNow(service, turn);
        reach.back();
        final answer = hermesAnswerHeard(
          rows,
          question: question,
          after: after,
        );
        if (answer != null) {
          return (
            whole: [
              for (final row in answer)
                if (row.content.trim().isNotEmpty) row.content.trim(),
            ].join('\n\n'),
            tools: [for (final row in answer) ...row.statusHistory],
            text: null,
            status: 'completed',
          );
        }
      } catch (error) {
        if (!hermesOutOfReach(error) ||
            !await reach.again(until: cancelToken.whenCancel)) {
          rethrow;
        }
        continue;
      }
      final runs =
          service is HermesSessionTurns &&
          (service as HermesSessionTurns).turnStateFor(turn.session) ==
              HermesDesktopTurnState.running;
      // Its end can have come after those rows were read: looked at once more.
      if (!runs && idle) return null;
      idle = !runs;
      await Future.any([
        Future<void>.delayed(
          kHermesQueuedAnswerDelays[math.min(
            looks,
            kHermesQueuedAnswerDelays.length - 1,
          )],
        ),
        cancelToken.whenCancel,
      ]);
    }
    return null;
  } finally {
    reach.close();
  }
}

/// [answer], which broke off here, as it [end]ed.
ChatMessage _withHermesEnd(
  ChatMessage answer,
  _HermesEnd end,
  AnswerSource source,
) {
  final notice = hermesRecoveredRunNotice(end.status);
  bool isTool(ChatStatusUpdate status) =>
      status.action?.startsWith('hermes_tool_') ?? false;
  return answer.copyWith(
    content: end.whole ?? _hermesAnswerSettledWith(end.text, answer),
    isStreaming: false,
    error: hermesRecoveredRunError(end.status, source),
    metadata: _hermesMetadataAtEnd(answer.metadata),
    statusHistory: [
      ...end.tools,
      for (final status in answer.statusHistory)
        if (status.action != kHermesRunAwaitingAction &&
            !(end.whole != null && isTool(status)))
          status,
      if (notice != null &&
          !answer.statusHistory.any((status) => status.description == notice))
        ChatStatusUpdate(
          action: kHermesRunNoticeAction,
          description: notice,
          done: true,
        ),
    ],
  );
}

/// Whether more of [answer] was to come when it was stored.
bool _hermesEndOpen(ChatMessage answer) =>
    answer.isStreaming ||
    (answer.error?.turnMayHaveRun ?? false) ||
    answer.metadata?[kHermesRunAwaitingAnswerKey] == true;

ChatMessage _storedHermesAnswer(MessageRow row, Map<String, dynamic> payload) {
  final error = payload['error'];
  return ChatMessage(
    id: row.id,
    role: row.role,
    content: row.content,
    timestamp: DateTime.fromMillisecondsSinceEpoch(row.createdAt * 1000),
    isStreaming: payload['isStreaming'] == true || payload['done'] != true,
    metadata: switch (payload['metadata']) {
      final Map<String, dynamic> metadata => metadata,
      _ => null,
    },
    statusHistory: [
      for (final status in payload['statusHistory'] as List? ?? const [])
        if (status is Map<String, dynamic>) ChatStatusUpdate.fromJson(status),
    ],
    error: error is Map<String, dynamic>
        ? ChatMessageError.fromJson(error)
        : null,
  );
}

/// Whether [answer], stored under [model], can be [turn]'s: Regenerate gives its new
/// answer the id of the one before.
bool _isAnswerOf(_OpenHermesTurn turn, ChatMessage answer, String? model) {
  final metadata = answer.metadata ?? const <String, dynamic>{};
  bool agrees(String key, String? known) =>
      metadata[key] == null || known == null || metadata[key] == known;
  return (model == null || model.startsWith(kHermesModelIdPrefix)) &&
      agrees('transport', kHermesTransport) &&
      agrees('hermesSessionId', turn.session) &&
      agrees('hermesRunId', turn.run) &&
      agrees('hermesResponseId', turn.response);
}

/// Answer [row] of chat [chatId], where that is [turn]'s.
({String chatId, MessageRow row, ChatMessage answer})? _storedAnswerOf(
  String chatId,
  MessageRow row,
  _OpenHermesTurn turn,
) {
  final answer = _storedHermesAnswer(
    row,
    jsonDecode(row.payload) as Map<String, dynamic>,
  );
  return _isAnswerOf(turn, answer, row.model)
      ? (chatId: chatId, row: row, answer: answer)
      : null;
}

/// Puts [end] in the place of the half answer that chat [chatId] has stored of
/// [turn], and has it uploaded. One that is over by now stays as it is, and nothing
/// is written to a chat that is gone, to another turn's answer, or once [stands] says
/// no. The answer as it is stored then, or null.
Future<_StoredHermesAnswer?> _storeHermesEnd(
  dynamic ref, {
  required AppDatabase database,
  required String chatId,
  required String answerId,
  required _OpenHermesTurn turn,
  required _HermesEnd end,
  required bool Function() stands,
}) async {
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  final now = (ref.read(syncClockProvider) as SyncClock).nowEpochSeconds();
  final source = _hermesSource(ref);
  _StoredHermesAnswer? stored;
  var wrote = false;
  await persistWithResolvedDirectConversationOwner(
    locks: locks,
    recordedChatId: chatId,
    resolveCurrentId: (candidate) => resolveDurableChatMessageOwner(
      database,
      recordedChatId: candidate,
      messageId: answerId,
      expectedRole: 'assistant',
    ),
    persist: (currentId) async {
      final row = await database.messagesDao.getMessage(currentId, answerId);
      final half = row == null ? null : _storedAnswerOf(currentId, row, turn);
      final kept = _openHermesTurnFrom(
        await database.syncMetaDao.openHermesTurn(currentId, answerId),
      );
      // A turn that was kept and isn't any more was overtaken, or stopped.
      final others = kept == null ? turn.connection.isNotEmpty : kept != turn;
      if (half == null || others || !stands()) return;
      if (!_hermesEndOpen(half.answer)) {
        stored = (chatId: currentId, answer: half.answer);
        return;
      }
      final settled = _withHermesEnd(half.answer, end, source);
      // What is known of the turn, where its words never got stored.
      final whole = kept == null
          ? settled
          : settled.copyWith(
              metadata: {
                ..._openHermesTurnMetadata(turn),
                ...?settled.metadata,
              },
            );
      final payload = jsonDecode(row!.payload) as Map<String, dynamic>
        ..remove('error')
        ..remove('output')
        ..addAll({
          'content': whole.content,
          'isStreaming': false,
          'done': true,
          'statusHistory': [
            for (final status in whole.statusHistory) status.toJson(),
          ],
          'metadata': whole.metadata,
          'error': ?whole.error?.toJson(),
        });
      await database.chatsDao.appendMessagesWithUpdateOp(
        chatId: currentId,
        messages: [
          MessageRowData(
            id: row.id,
            chatId: currentId,
            parentId: row.parentId,
            role: row.role,
            content: whole.content,
            model: row.model,
            createdAt: row.createdAt,
            orderIndex: row.orderIndex,
            payload: payload,
          ),
        ],
        updatedAt: now,
        enqueueUpdate: true,
        enqueueCompletion: false,
      );
      wrote = true;
      stored = (chatId: currentId, answer: whole);
      if (kept != null) await _trustStoredHermesAnswer(ref, stored!);
    },
  );
  if (wrote) {
    unawaited(
      (ref.read(syncEngineProvider.notifier) as SyncEngine)
          .drainNowForDatabase(database)
          .catchError((Object _) {}),
    );
  }
  return stored;
}

/// Notes on this device that [stored]'s session is this account's, as a live turn's
/// end does: the next message goes on in it.
Future<void> _trustStoredHermesAnswer(
  dynamic ref,
  _StoredHermesAnswer stored,
) async {
  final chat = withChatStorageProvenance(
    Conversation(
      id: stored.chatId,
      title: '',
      createdAt: stored.answer.timestamp,
      updatedAt: stored.answer.timestamp,
    ),
    ChatStorageKind.openWebUi,
  );
  try {
    await _rememberMixedHermesMessageProvenance(
      stored.answer,
      _captureHermesMixedSessionProvenance(
        ref,
        owner: _HermesConversationOwner.capture(ref, chat),
        databaseManager: ref.read(databaseManagerProvider) as DatabaseManager,
      ),
    );
  } catch (_) {
    DebugLogger.warning(
      'stored-turn-not-trusted',
      scope: 'hermes/transport',
    );
  }
}

/// Which connection is in use, as answers name it. Null without one that can be asked.
String? _hermesConnectionInUse(dynamic ref) {
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  return config.isUsable && !config.awaitsSignIn
      ? hermesConnectionIdentityInUse(ref)
      : null;
}

/// Asks after the turns whose end this device didn't hear, of the account in use and
/// the connection in use: as the app starts, as either changes, and as the network or
/// the app comes back. An open chat waits for the same ask ([_HermesAsks]).
///
/// The host's start holds it.
final hermesOpenTurnsProvider = Provider<void>((ref) {
  final asks = ref.read(_hermesAsksProvider);

  /// Forgets the turns of Hermes's own chats that nobody is left to ask for. The rest
  /// is asked for as its chat opens ([_HermesKeptAnswers]).
  Future<void> forgetGone() async {
    try {
      final turns = ref.read(directLocalDatabaseProvider).syncMetaDao;
      final open = await turns.openHermesTurns();
      if (open.isEmpty || !ref.mounted) return;
      await ref.read(hermesConfigProvider.notifier).waitForSecretsHydration();
      for (final kept in open) {
        if (!ref.mounted) return;
        final turn = _openHermesTurnFrom(kept.turn);
        if (turn != null &&
            turn.connection != _hermesConnectionInUse(ref) &&
            _nativeHermesOwner(ref, turn.connection) == null) {
          await turns.dropOpenHermesTurn(kept.chatId, kept.answerId);
        }
      }
    } catch (error) {
      DebugLogger.warning(
        'gone-turns-not-forgotten',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<void> look() async {
    final database = ref.read(appDatabaseProvider);
    if (database == null) return;
    try {
      final open = await database.syncMetaDao.openHermesTurns();
      // Rarely is there one. Only then is the connection loaded for it.
      if (open.isEmpty || !ref.mounted) return;
      final config = ref.read(hermesConfigProvider.notifier);
      await config.waitForSecretsHydration();
      if (!ref.mounted ||
          !identical(ref.read(appDatabaseProvider), database)) {
        return;
      }
      final service = ref.read(hermesApiServiceProvider);
      asks.keepOnly(service, database);
      final inUse = _hermesConnectionInUse(ref);
      Future<void> lookAt(
        ({String chatId, String answerId, Map<String, dynamic> turn}) kept,
      ) async {
        final turn = _openHermesTurnFrom(kept.turn);
        if (turn == null ||
            turn.connection != inUse &&
                _nativeHermesOwner(ref, turn.connection) == null) {
          // Nobody is left to ask: the words so far stay, with their note.
          final chatId = await _resolveDurableChatOwner(database, kept.chatId);
          if (!ref.mounted) return;
          if (turn != null && chatId != null) {
            await _storeHermesEnd(
              ref,
              database: database,
              chatId: kept.chatId,
              answerId: kept.answerId,
              turn: turn,
              end: (whole: null, tools: const [], text: null, status: 'unknown'),
              stands: () => ref.mounted,
            );
            if (!ref.mounted) return;
          }
          await database.syncMetaDao.dropOpenHermesTurn(
            kept.chatId,
            kept.answerId,
          );
          if (!ref.mounted) return;
          asks.drop(chatId ?? kept.chatId, kept.answerId);
          return;
        }
        if (service == null || turn.connection != inUse) return;
        final chatId = await _resolveDurableChatOwner(database, kept.chatId);
        if (!ref.mounted) return;
        if (ref
            .read(_hermesRunProjectionStoreProvider)
            .writes(kept.answerId, chat: {kept.chatId, ?chatId})) {
          return;
        }
        unawaited(
          asks
              .ask(
                service,
                database: database,
                // The id that the chat has by now, as the open one has it.
                chatId: chatId ?? kept.chatId,
                answerId: kept.answerId,
                turn: turn,
              )
              .whole
              .then((stored) {
                if (stored != null &&
                    ref.mounted &&
                    ref.read(chatMessagesProvider.exists)) {
                  _showStoredHermesAnswer(ref, stored);
                }
              })
              .catchError((Object error) {
                DebugLogger.warning(
                  'open-turn-not-asked',
                  scope: 'hermes/transport',
                  data: {'errorType': error.runtimeType.toString()},
                );
              }),
        );
      }

      // One that fails is looked at again the next time, and holds up no other.
      for (final kept in open) {
        try {
          await lookAt(kept);
        } catch (error) {
          DebugLogger.warning(
            'open-turn-not-looked-at',
            scope: 'hermes/transport',
            data: {'errorType': error.runtimeType.toString()},
          );
        }
        if (!ref.mounted) return;
      }
    } catch (error) {
      DebugLogger.warning(
        'open-turns-not-read',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void again() {
    unawaited(look());
    unawaited(forgetGone());
    unawaited(_lookAtUnheardRun(ref));
    ref.read(_hermesKeptAnswersProvider).read();
  }

  // Weak: neither is started for this.
  ref
    ..listen(appDatabaseProvider, (_, _) => again(), fireImmediately: true)
    ..listen(hermesApiServiceProvider, weak: true, (_, _) => again())
    ..listen(isOnlineProvider, weak: true, (was, online) {
      if (was == false && online) again();
    });
  final phases = ref.watch(appLifecycleProvider).changes.listen((phase) {
    if (phase == AppLifecyclePhase.resumed) again();
  });
  ref.onDispose(() => unawaited(phases.cancel()));
});

/// What is known of the turn of [checkpoint], an answer of [conversation], and the
/// question it answers.
Future<(_OpenHermesTurn, ChatMessage?)> _storedHermesTurn(
  AppDatabase? database,
  Conversation conversation,
  List<ChatMessage> messages,
  ChatMessage checkpoint,
) async {
  final named = checkpoint.metadata ?? const <String, dynamic>{};
  final kept = await database?.syncMetaDao.openHermesTurn(
    conversation.id,
    checkpoint.id,
  );
  return (
    _openHermesTurnFrom(kept) ??
        (
          connection: '',
          session: named['hermesSessionId'] as String? ?? '',
          run: named['hermesRunId'] as String?,
          response: named['hermesResponseId'] as String?,
          mode: named['hermesTransportMode'] as String?,
          after: null,
        ),
    messages
        .takeWhile((message) => message.id != checkpoint.id)
        .where((message) => message.role == 'user')
        .lastOrNull,
  );
}

AppDatabase? _hermesTurnDatabase(Ref ref, Conversation conversation) =>
    conversationUsesOpenWebUiStorage(conversation)
    ? ref.read(appDatabaseProvider)
    : null;

/// Stops the turn of [checkpoint], which is asked after ([_HermesAsks]), on its
/// gateway, and asks after it no more. An API server's is stopped by its run.
///
/// Completes once the stored answer is over here too, with the words that it has, and
/// waits to be uploaded: the server has it as unfinished, and its next copy would show
/// it as being written again.
Future<void> _stopStoredHermesTurn(
  Ref ref,
  HermesBackendService service,
  Conversation conversation,
  List<ChatMessage> messages,
  ChatMessage checkpoint,
) async {
  final database = _hermesTurnDatabase(ref, conversation);
  void failed(Object error) => DebugLogger.warning(
    'stored-turn-not-stopped',
    scope: 'hermes/transport',
    data: {'errorType': error.runtimeType.toString()},
  );
  try {
    final (turn, question) = await _storedHermesTurn(
      database,
      conversation,
      messages,
      checkpoint,
    );
    unawaited(
      _interruptHermesTurn(service, turn, question)
          .then<void>((_) {}, onError: failed),
    );
    if (database == null) return;
    await _storeHermesEnd(
      ref,
      database: database,
      chatId: conversation.id,
      answerId: checkpoint.id,
      turn: turn,
      end: (whole: null, tools: const [], text: null, status: 'completed'),
      stands: () => ref.mounted,
    );
    // Not stored any more, it is asked after once more. Nor is a newer turn of the
    // same answer this one's to forget.
    if (!ref.mounted) return;
    await database.syncMetaDao.dropOpenHermesTurn(
      conversation.id,
      checkpoint.id,
      only: (kept) => _openHermesTurnFrom(kept) == turn,
    );
  } catch (error) {
    failed(error);
  }
}

/// A gateway stops whatever runs in a session. So only while the last question
/// there is this one, without its answer. Whether it was.
Future<bool> _interruptHermesTurn(
  HermesBackendService service,
  _OpenHermesTurn turn,
  ChatMessage? question,
) async {
  final after = turn.after;
  if (service is! HermesDesktopTurnService ||
      service is! HermesSessionTurns ||
      question == null ||
      after == null) {
    return false;
  }
  final rows = await _hermesRowsNow(service, turn);
  final asked = hermesQuestionAt(rows, question: question, after: after);
  // Another client may have asked since, the same words too.
  if (asked < 0 ||
      asked != rows.lastIndexWhere((message) => message.role == 'user') ||
      hermesAnswerHeard(rows, question: question, after: after) != null) {
    return false;
  }
  await (service as HermesSessionTurns).interrupt(turn.session);
  return true;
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
