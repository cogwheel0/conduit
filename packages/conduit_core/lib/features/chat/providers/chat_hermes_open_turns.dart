part of 'chat_providers.dart';

/// What tells a turn in an Open WebUI chat from every other, for as long as its end
/// isn't stored: the connection it was sent with, and what Hermes calls it there.
/// [after] is the newest row its session had before.
///
/// Kept on this device alone, in the database of the chat's account
/// ([SyncMetaDao.keepOpenHermesTurn]). What the answer's own row says of it is the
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
      {'connection': final String connection, 'session': final String session} =>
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
    required this.database,
  });

  final dynamic _ref;
  final _HermesConversationOwner owner;
  final _HermesRunProjectionStore store;
  final _HermesRunProjection projection;
  final _HermesProjectionPersistenceContext context;
  final AppDatabase database;

  /// What the answer has is taken under the chat's lock, so it never goes over newer
  /// words.
  Future<bool> storeSoFar() => _persistCompletedHermesProjection(
    _ref,
    owner: owner,
    projectionStore: store,
    projection: projection,
    persistenceContext: context,
    soFar: true,
  );

  (_OpenHermesTurn, String)? _kept;
  Future<void> _last = Future<void>.value();

  void look() {
    if (projection.finalized) return;
    final message = projection.message;
    final turn = _openHermesTurnOf(message, projection.sentAfterRow);
    if (turn == null) return;
    final asks = [
      for (final key in const [kHermesApprovalMeta, kHermesDecisionMeta])
        switch (message.metadata?[key]) {
          {'state': final Object state} && final Map card =>
            '${card['approvalId'] ?? card['requestId']}:$state',
          _ => '',
        },
    ].join('/');
    if (_kept == (turn, asks)) return;
    final known = _kept?.$1 == turn;
    _kept = (turn, asks);
    _next(() async {
      final chat = owner._conversationId;
      if (!known && chat != null) {
        await database.syncMetaDao.keepOpenHermesTurn(
          chat,
          message.id,
          _openHermesTurnToJson(turn),
        );
      }
      await storeSoFar();
    });
  }

  Future<void> storeWords() {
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
      if (owner._conversationId case final chat?) {
        await database.syncMetaDao.dropOpenHermesTurn(chat, message.id);
      }
    });
  }

  void _next(Future<void> Function() write) {
    _last = _last.then((_) async {
      final lease = context.databaseManager.tryAcquireLease(database);
      if (context.databaseRequiresLifetimeLease && lease == null) return;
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
    metadata: {...?answer.metadata}..remove(kHermesRunAwaitingAnswerKey),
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

/// Puts [end] in the place of the half answer [answerId] that chat [chatId] has
/// stored, and has it uploaded. An answer that is over by now stays as it is, and
/// nothing is written to a chat that is gone. The answer stored, or null.
Future<ChatMessage?> _storeHermesEnd(
  dynamic ref, {
  required AppDatabase database,
  required String chatId,
  required String answerId,
  required _HermesEnd end,
}) async {
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  final now = (ref.read(syncClockProvider) as SyncClock).nowEpochSeconds();
  final source = _hermesSource(ref);
  ChatMessage? stored;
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
      if (row == null) return;
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      final half = _storedHermesAnswer(row, payload);
      if (!_hermesEndOpen(half)) return;
      final whole = _withHermesEnd(half, end, source);
      payload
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
      stored = whole;
    },
  );
  if (stored != null) {
    unawaited(
      (ref.read(syncEngineProvider.notifier) as SyncEngine)
          .drainNowForDatabase(database)
          .catchError((Object _) {}),
    );
  }
  return stored;
}

/// Which connection is in use, as answers name it. Null without one that can be asked.
String? _hermesConnectionInUse(dynamic ref) {
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  final endpoint = HermesConfigController.connectionEndpoint(config.baseUrl);
  if (!config.isUsable || config.awaitsSignIn || endpoint == null) return null;
  final controller =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  return HermesLocalDocumentTrustStore.connectionIdentity(
    endpointIdentity: endpoint,
    principalId: controller.documentTrustPrincipalId(),
  );
}

/// Asks after the turns whose end this device didn't hear, of the account in use and
/// the connection in use: as the app starts, as either changes, and as the network or
/// the app comes back. The answer open on screen that still shows as being written is
/// asked after there ([ChatMessagesNotifier]).
///
/// The host's start holds it.
final hermesOpenTurnsProvider = Provider<void>((ref) {
  final asked = <String, CancelToken>{};
  Object? askedOf;

  Future<void> ask(
    AppDatabase database,
    HermesBackendService service,
    ({String chatId, String answerId, Map<String, dynamic> turn}) kept,
    _OpenHermesTurn turn,
    CancelToken cancelToken,
  ) async {
    Future<void> drop() =>
        database.syncMetaDao.dropOpenHermesTurn(kept.chatId, kept.answerId);
    final chatId = await _resolveDurableChatOwner(database, kept.chatId);
    final row = chatId == null
        ? null
        : await database.messagesDao.getMessage(chatId, kept.answerId);
    if (chatId == null || row == null) return drop();
    final half = _storedHermesAnswer(
      row,
      jsonDecode(row.payload) as Map<String, dynamic>,
    );
    if (!_hermesEndOpen(half)) return drop();
    final asking = row.parentId == null
        ? null
        : await database.messagesDao.getMessage(chatId, row.parentId!);
    final end = await _askHermesForEnd(
      service,
      turn,
      question: asking == null
          ? null
          : ChatMessage(
              id: asking.id,
              role: asking.role,
              content: asking.content,
              timestamp: half.timestamp,
              files: switch (jsonDecode(asking.payload)) {
                {'files': final List files} =>
                  files.whereType<Map<String, dynamic>>().toList(),
                _ => null,
              },
            ),
      cancelToken: cancelToken,
      reach: HermesReachWait(lifecycle: ref.read(appLifecycleProvider)),
    );
    if (!ref.mounted ||
        cancelToken.isCancelled ||
        !identical(ref.read(appDatabaseProvider), database) ||
        !identical(ref.read(hermesApiServiceProvider), service)) {
      return;
    }
    if (end != null) {
      final whole = await _storeHermesEnd(
        ref,
        database: database,
        chatId: chatId,
        answerId: kept.answerId,
        end: end,
      );
      if (whole != null && ref.mounted && ref.read(chatMessagesProvider.exists)) {
        _showHermesEnd(ref, chatId, whole);
      }
    }
    await drop();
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
      if (!identical(service, askedOf)) {
        for (final token in asked.values) {
          token.cancel();
        }
        asked.clear();
        askedOf = service;
      }
      final inUse = _hermesConnectionInUse(ref);
      for (final kept in open) {
        final turn = _openHermesTurnFrom(kept.turn);
        if (turn == null ||
            turn.connection != inUse &&
                _nativeHermesOwner(ref, turn.connection) == null) {
          // Nobody is left to ask: the words so far stay, with their note.
          await database.syncMetaDao.dropOpenHermesTurn(
            kept.chatId,
            kept.answerId,
          );
          continue;
        }
        if (service == null ||
            turn.connection != inUse ||
            asked.containsKey(kept.answerId) ||
            ref.read(_hermesRunProjectionStoreProvider).writes(kept.answerId) ||
            ref.read(chatMessagesProvider.exists) &&
                ref.read(chatMessagesProvider).any(
                  (message) =>
                      message.id == kept.answerId && message.isStreaming,
                )) {
          continue;
        }
        final cancelToken = asked[kept.answerId] = CancelToken();
        unawaited(
          ask(database, service, kept, turn, cancelToken)
              .catchError((Object error) async {
                // A run that Hermes doesn't know any more has no end to hear.
                if (error is DioException &&
                    error.response?.statusCode == 404 &&
                    !cancelToken.isCancelled) {
                  await database.syncMetaDao.dropOpenHermesTurn(
                    kept.chatId,
                    kept.answerId,
                  );
                }
                DebugLogger.warning(
                  'open-turn-not-asked',
                  scope: 'hermes/transport',
                  data: {'errorType': error.runtimeType.toString()},
                );
              })
              .whenComplete(() {
                if (identical(asked[kept.answerId], cancelToken)) {
                  asked.remove(kept.answerId);
                }
              }),
        );
      }
    } catch (error) {
      DebugLogger.warning(
        'open-turns-not-read',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void again() => unawaited(look());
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
  ref.onDispose(() {
    unawaited(phases.cancel());
    for (final token in asked.values) {
      token.cancel();
    }
  });
});

/// Shows [whole], which chat [chatId] has stored in place of its half answer.
void _showHermesEnd(Ref ref, String chatId, ChatMessage whole) {
  if (ref.read(activeConversationProvider)?.id != chatId) return;
  ref.read(chatMessagesProvider.notifier)
    ..updateMessageById(
      whole.id,
      (current) => current.copyWith(
        content: whole.content,
        error: whole.error,
        statusHistory: whole.statusHistory,
        metadata: whole.metadata,
      ),
    )
    .._syncConversationStateAfterStreamingUpdate();
}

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

/// Asks how [checkpoint], the last answer of the reopened chat [conversation] that
/// broke off as the app ended, went on. An Open WebUI chat stores that.
Future<_HermesEnd?> _askForStoredHermesEnd(
  Ref ref,
  HermesBackendService service,
  Conversation conversation,
  List<ChatMessage> messages,
  ChatMessage checkpoint,
  CancelToken cancelToken,
) async {
  final database = _hermesTurnDatabase(ref, conversation);
  final (turn, question) = await _storedHermesTurn(
    database,
    conversation,
    messages,
    checkpoint,
  );
  final end = await _askHermesForEnd(
    service,
    turn,
    question: question,
    cancelToken: cancelToken,
    reach: HermesReachWait(lifecycle: ref.read(appLifecycleProvider)),
  );
  if (cancelToken.isCancelled) return null;
  if (end == null) throw StateError('Hermes has no answer to this message.');
  if (database != null &&
      identical(ref.read(appDatabaseProvider), database)) {
    await _storeHermesEnd(
      ref,
      database: database,
      chatId: conversation.id,
      answerId: checkpoint.id,
      end: end,
    );
    await database.syncMetaDao.dropOpenHermesTurn(
      conversation.id,
      checkpoint.id,
    );
  }
  return end;
}

/// Stops the turn of [checkpoint], which [_askForStoredHermesEnd] asks after, on its
/// gateway, and asks after it no more. An API server's is stopped by its run.
///
/// A gateway stops whatever runs in a session. So only while the last question
/// there is this one, without its answer.
Future<void> _stopStoredHermesTurn(
  Ref ref,
  HermesBackendService service,
  Conversation conversation,
  List<ChatMessage> messages,
  ChatMessage checkpoint,
) async {
  final database = _hermesTurnDatabase(ref, conversation);
  try {
    final (turn, question) = await _storedHermesTurn(
      database,
      conversation,
      messages,
      checkpoint,
    );
    await database?.syncMetaDao.dropOpenHermesTurn(
      conversation.id,
      checkpoint.id,
    );
    final after = turn.after;
    if (service is! HermesDesktopTurnService ||
        service is! HermesSessionTurns ||
        question == null ||
        after == null) {
      return;
    }
    final rows = await _hermesRowsNow(service, turn);
    final asked = hermesQuestionAt(rows, question: question, after: after);
    // Another client may have asked since, the same words too.
    if (asked >= 0 &&
        asked == rows.lastIndexWhere((message) => message.role == 'user') &&
        hermesAnswerHeard(rows, question: question, after: after) == null) {
      await (service as HermesSessionTurns).interrupt(turn.session);
    }
  } catch (error) {
    DebugLogger.warning(
      'stored-turn-not-stopped',
      scope: 'hermes/transport',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}
