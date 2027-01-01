part of 'chat_providers.dart';

/// The answers of the open chat whose turns this device keeps ([_OpenHermesTurn]), as
/// the app was ended while Hermes wrote them.
///
/// An Open WebUI chat's server has only the half of such an answer and no task for it,
/// which says nothing of its end: it runs in Hermes. And of a run at an API server
/// Hermes's own chat has nothing before its end. So each shows as being written until
/// Hermes tells how it ended, whatever copy of the chat comes in meanwhile, and the
/// last one with what Hermes asks the person.
final class _HermesKeptAnswers {
  _HermesKeptAnswers(this._ref);

  final Ref _ref;
  Conversation? _chat;
  AppDatabase? _database;
  final _turns = <String, _OpenHermesTurn>{};

  /// The last message of a chat of Hermes's own as it was opened. The kept answer goes
  /// after it: what is sent before Hermes has said that it runs comes later.
  String? _openedAt;

  /// What the last answer waits on, as its metadata has it. Null until that is known.
  Map<String, dynamic>? _cards;
  StreamSubscription<void>? _prompts;

  /// The answer that [_cards] and [_prompts] are for.
  String? _promptsOf;
  final _followed = Set<_HermesAsk>.identity();
  int _generation = 0;

  /// The reading of what is kept for the open chat, while it is out.
  Future<void>? _reading;

  /// Once what is kept for the open chat is read. A newer reading can begin during
  /// the one that is out, which finds nothing then.
  Future<void> whenRead() async {
    for (var reading = _reading; reading != null; reading = _reading) {
      await reading;
    }
  }

  /// Whether Hermes says how answer [answerId] ends, and nobody else.
  bool keeps(String answerId) => _turns.containsKey(answerId);

  /// [messages] of the open chat, those answers shown as being written.
  List<ChatMessage> shownIn(List<ChatMessage> messages) {
    final chat = _ref.read(activeConversationProvider);
    if (chat?.id != _chat?.id || !identical(_databaseOf(chat), _database)) {
      _forgetAll();
      _chat = chat;
      _openedAt = messages.lastOrNull?.id;
      read();
      return messages;
    }
    _openedAt ??= messages.lastOrNull?.id;
    return _shownIn(messages);
  }

  AppDatabase? _databaseOf(Conversation? chat) =>
      conversationUsesOpenWebUiStorage(chat)
      ? _readAppDatabaseOrNull(_ref)
      : _isOwn(chat)
      ? _deviceDatabaseOrNull(_ref)
      : null;

  /// Another chat is open, or none.
  void closed(Conversation? next) {
    if (_chat == null || next?.id == _chat!.id) return;
    _forgetAll();
    _chat = null;
  }

  /// Whether [chat] is one of Hermes's own at an API server.
  bool _isOwn(Conversation? chat) =>
      isNativeHermesConversation(chat) &&
      _ref.read(hermesApiServiceProvider) is HermesApiService;

  List<ChatMessage> _shownIn(List<ChatMessage> messages) {
    if (_turns.isEmpty) return messages;
    if (isNativeHermesConversation(_chat)) {
      final kept = _turns.entries.single;
      if (messages.isEmpty) return messages;
      if (messages.any((m) => m.id == kept.key)) {
        // One that nobody could be asked after for a while goes on.
        return List<ChatMessage>.unmodifiable([
          for (final (index, message) in messages.indexed)
            message.id == kept.key &&
                    !message.isStreaming &&
                    _hermesEndOpen(message)
                ? _running(
                    message.copyWith(error: null),
                    kept.value,
                    last: index == messages.length - 1,
                  )
                : message,
        ]);
      }
      final before = _before(messages, kept.key);
      return List<ChatMessage>.unmodifiable([
        ...before,
        ChatMessage(
          id: kept.key,
          role: 'assistant',
          content: '',
          timestamp: clock.now(),
          model: _chat!.model ?? kHermesDefaultModelId,
          isStreaming: true,
          metadata: {
            ..._openHermesTurnMetadata(kept.value),
            if (before.length == messages.length) ...?_cards,
          },
        ),
        ...messages.skip(before.length),
      ]);
    }
    if (!messages.any((message) => keeps(message.id))) return messages;
    final inUse = _hermesConnectionInUse(_ref);
    return List<ChatMessage>.unmodifiable([
      for (final (index, message) in messages.indexed)
        switch (_turns[message.id]) {
          final turn?
              when turn.connection == inUse && _isOpen(message) =>
            _running(message, turn, last: index == messages.length - 1),
          // Its connection isn't in use, or is gone.
          final turn? when message.isStreaming && turn.connection != inUse =>
            _withoutEnd(message),
          _ => message,
        },
    ]);
  }

  /// Whether [connection] is a saved one that isn't in use. Nobody here hears of what
  /// its Hermes is at work on until it is again.
  bool _isElsewhere(Object? connection) =>
      connection is String &&
      connection != _hermesConnectionInUse(_ref) &&
      _nativeHermesOwner(_ref, connection) != null;

  /// Another client is in use. What the page shows as being written at the one before
  /// was left there: it has its last words in the stream alone, and no end.
  void left() {
    final notifier = _notifier;
    final chat = _ref.read(activeConversationProvider);
    if (notifier == null || chat == null) return;
    final written = _ref.read(_hermesRunProjectionStoreProvider);
    for (final message in notifier._messages.toList()) {
      if (!message.isStreaming ||
          message.metadata?['transport'] != kHermesTransport ||
          !_isElsewhere(
            message.metadata?[kHermesConnectionIdentityMetadataKey] ??
                chat.metadata[kHermesConnectionIdentityMetadataKey],
          ) ||
          written.writes(message.id, chat: {chat.id})) {
        continue;
      }
      notifier
        ..finishStreamingMessage(message.id, persistTurn: false)
        ..updateMessageById(message.id, _withoutEnd);
    }
  }

  static ChatMessage _withoutEnd(ChatMessage message) => message.copyWith(
    isStreaming: false,
    metadata: {
      ...?message.metadata,
      kMessageServerUnfinishedMetadataKey: true,
    },
  );

  /// What of [messages], a chat of Hermes's own, comes before its kept answer
  /// [answerId].
  List<ChatMessage> _before(List<ChatMessage> messages, String answerId) {
    final at = messages.indexWhere((message) => message.id == answerId);
    if (at >= 0) return messages.sublist(0, at);
    final opened = messages.indexWhere((message) => message.id == _openedAt);
    return opened < 0 ? messages : messages.sublist(0, opened + 1);
  }

  static bool _isOpen(ChatMessage message) =>
      message.role == 'assistant' &&
      message.error == null &&
      (message.isStreaming ||
          message.metadata?[kMessageServerUnfinishedMetadataKey] == true ||
          message.content.trim().isEmpty);

  ChatMessage _running(
    ChatMessage message,
    _OpenHermesTurn turn, {
    required bool last,
  }) => message.copyWith(
    isStreaming: true,
    metadata: _withHermesCards({
      ...?message.metadata,
      ..._openHermesTurnMetadata(turn),
    }, last ? _cards : null)..remove(kMessageServerUnfinishedMetadataKey),
  );

  /// Reads what is kept for the open chat, and goes on with it.
  void read() {
    final chat = _chat;
    final database = _database = _databaseOf(chat);
    if (chat == null || database == null) return;
    final generation = ++_generation;
    final reading = _reading = _read(chat, database, () =>
        _ref.mounted &&
        generation == _generation &&
        identical(_database, database) &&
        _ref.read(activeConversationProvider)?.id == chat.id);
    unawaited(
      reading.whenComplete(() {
        if (identical(_reading, reading)) _reading = null;
      }),
    );
  }

  Future<void> _read(
    Conversation chat,
    AppDatabase database,
    bool Function() stands,
  ) async {
    try {
      final kept = await database.syncMetaDao.openHermesTurnsOf(chat.id);
      if (!stands()) return;
      for (final answerId in _turns.keys.toList()) {
        if (kept.any((it) => it.answerId == answerId)) continue;
        final ask = _ref.read(_hermesAsksProvider).out(chat.id, answerId);
        // One that is out tells of the end itself.
        if (ask == null ||
            ask.isReplaced ||
            !identical(ask._service, _ref.read(hermesApiServiceProvider))) {
          _dropped(answerId);
        }
      }
      if (kept.isEmpty) return;
      await _ref.read(hermesConfigProvider.notifier).waitForSecretsHydration();
      if (!stands()) return;
      final written = _ref.read(_hermesRunProjectionStoreProvider);
      final turns = {
        for (final (:answerId, :turn) in kept)
          if (_openHermesTurnFrom(turn) case final known?
              when !written.writes(answerId, chat: {chat.id}))
            answerId: known,
      };
      if (isNativeHermesConversation(chat)) {
        final running = await _runningOf(turns, database, chat.id);
        if (!stands()) return;
        turns.removeWhere((answerId, _) => answerId != running);
      }
      _turns
        ..clear()
        ..addAll(turns);
      _show();
      _follow(chat, database);
    } catch (error) {
      DebugLogger.warning(
        'kept-answers-not-read',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Which of [turns], a chat of Hermes's own, still runs, as Hermes says. What it
  /// says has ended or doesn't know is in the chat by now, and forgotten here.
  Future<String?> _runningOf(
    Map<String, _OpenHermesTurn> turns,
    AppDatabase database,
    String chatId,
  ) async {
    final service = _ref.read(hermesApiServiceProvider);
    final inUse = _hermesConnectionInUse(_ref);
    if (service is! HermesApiService) return null;
    String? running;
    for (final MapEntry(key: answerId, value: turn) in turns.entries) {
      final messages = _notifier?._messages;
      if (messages == null ||
          turn.connection != inUse ||
          !keeps(answerId) &&
              messages.any((m) => m.id == answerId && !_hermesEndOpen(m))) {
        continue;
      }
      final byResponse = turn.mode == kHermesResponsesMode;
      final id = validateHermesOpaqueIdentifier(
        byResponse ? turn.response : turn.run,
        sensitiveValues: hermesSentSecrets(service),
      );
      var over = id == null;
      if (id != null) {
        try {
          final said = await (byResponse
              ? service.getResponse(id)
              : service.getRun(id));
          // Read before it ended, the chat hasn't got it: then it is asked for.
          over =
              hermesTurnIsOver(said['status']) &&
              hermesRowsEndInWords(_before(messages, answerId));
        } catch (error) {
          if (!_hermesForgot(error)) continue;
          over = true;
        }
      }
      if (over) {
        await database.syncMetaDao.dropOpenHermesTurn(chatId, answerId);
      } else {
        running = answerId;
      }
    }
    return running;
  }

  ChatMessagesNotifier? get _notifier => _ref.read(chatMessagesProvider.exists)
      ? _ref.read(chatMessagesProvider.notifier)
      : null;

  void _show() {
    final notifier = _notifier;
    if (notifier == null) return;
    final shown = _shownIn(notifier._messages);
    if (!identical(shown, notifier._messages)) notifier._messages = shown;
  }

  /// Asks after each of those answers, or joins who does.
  void _follow(Conversation chat, AppDatabase database) {
    final notifier = _notifier;
    final service = _ref.read(hermesApiServiceProvider);
    final inUse = _hermesConnectionInUse(_ref);
    if (notifier == null || service == null) return;
    final asks = _ref.read(_hermesAsksProvider);
    final messages = notifier._messages;
    final own = isNativeHermesConversation(chat);
    for (final message in messages) {
      final turn = _turns[message.id];
      if (turn == null || turn.connection != inUse || !message.isStreaming) {
        continue;
      }
      final last = identical(message, messages.last);
      if (last) {
        // With a Stop.
        unawaited(
          notifier._recoverColdHermesCheckpointIfNeeded(
            chat,
            settleUnrecoverable: true,
            expectedMessageId: message.id,
            besideKept: true,
          ),
        );
      }
      final ask = last
          ? asks.out(chat.id, message.id)
          : asks.ask(
              service,
              // A chat of Hermes's own is stored nowhere: its answer is only shown.
              database: own ? null : database,
              chatId: chat.id,
              answerId: message.id,
              turn: turn,
              shown: own ? message : null,
            );
      if (ask == null) continue;
      if (_followed.add(ask)) {
        void over(_StoredHermesAnswer? stored, [Object? error]) {
          _followed.remove(ask);
          if (_over(ask, chat.id, message.id, stored) &&
              isNativeHermesConversation(chat) &&
              (error == null || _hermesForgot(error))) {
            unawaited(
              database.syncMetaDao
                  .dropOpenHermesTurn(chat.id, message.id)
                  .catchError((Object _) {}),
            );
          }
        }

        ask.whole
            .then(over, onError: (Object error) => over(null, error))
            .ignore();
      }
      if (last) _followPrompts(service, turn, chat.id, message.id, ask);
    }
  }

  void _followPrompts(
    HermesBackendService service,
    _OpenHermesTurn turn,
    String chatId,
    String answerId,
    _HermesAsk ask,
  ) {
    if (_promptsOf != answerId) _forgetPrompts();
    _promptsOf = answerId;
    unawaited(_prompts?.cancel());
    if (service case final HermesSessionPrompts prompts) {
      _prompts = prompts.transcriptChanges.listen(
        (_) => unawaited(_readPrompts(prompts, turn, chatId, answerId, ask)),
      );
      unawaited(_readPrompts(prompts, turn, chatId, answerId, ask));
    } else {
      final sent = hermesSentSecrets(service);
      ask.tellPrompts(
        (waiting) => _waitsOn(
          chatId,
          answerId,
          ask,
          hermesPromptCards(
            waiting,
            runId: turn.run,
            sensitiveValues: sent,
          ),
        ),
      );
    }
  }

  Future<void> _readPrompts(
    HermesSessionPrompts prompts,
    _OpenHermesTurn turn,
    String chatId,
    String answerId,
    _HermesAsk ask,
  ) async {
    try {
      final waiting = hermesPendingDesktopDecisionMessages(
        await prompts.pendingDecisionsForSession(turn.session),
        modelId: kHermesDefaultModelId,
      );
      _waitsOn(chatId, answerId, ask, {
        for (final key in _hermesCardKeys)
          key: ?waiting
              .map((message) => message.metadata?[key])
              .nonNulls
              .firstOrNull,
      });
    } catch (error) {
      DebugLogger.warning(
        'kept-prompts-not-read',
        scope: 'hermes/transport',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The last answer of chat [chatId], [answerId], waits on [cards] now, and on nothing
  /// else. A copy of the chat has an answer of the same id.
  void _waitsOn(
    String chatId,
    String answerId,
    _HermesAsk ask,
    Map<String, dynamic> cards,
  ) {
    if (!_ref.mounted ||
        ask.cancelToken.isCancelled ||
        chatId != _chat?.id ||
        !keeps(answerId)) {
      return;
    }
    final notifier = _notifier;
    final chat = _ref.read(activeConversationProvider);
    if (notifier == null ||
        chat?.id != chatId ||
        notifier._messages.lastOrNull?.id != answerId) {
      return;
    }
    // An approval is answered for the run that asks.
    if (cards[kHermesApprovalMeta] case {'runId': final String runId}) {
      _ref.read(hermesRunRegistryProvider).bindRunId(
        _HermesConversationOwner.capture(_ref, chat).runKey(answerId),
        cancelToken: ask.cancelToken,
        runId: runId,
      );
    }
    _cards = cards;
    notifier.updateMessageById(
      answerId,
      (message) => message.copyWith(
        metadata: _withHermesCards({...?message.metadata}, cards),
      ),
    );
  }

  /// [ask] after answer [answerId] of chat [chatId] is over, with the answer as it is
  /// [stored] then. An answer before the last has nobody else who shows that. False
  /// where the ask only ended here: another chat is open, or another client in use.
  bool _over(
    _HermesAsk ask,
    String chatId,
    String answerId,
    _StoredHermesAnswer? stored,
  ) {
    if (!_ref.mounted ||
        chatId != _chat?.id ||
        !keeps(answerId) ||
        ask.isReplaced ||
        !identical(_ref.read(hermesApiServiceProvider), ask._service)) {
      return false;
    }
    final half = _end(answerId);
    final notifier = _notifier;
    if (notifier != null &&
        half != null &&
        half.id != notifier._messages.last.id &&
        half.isStreaming &&
        !ask.cancelToken.isCancelled) {
      _settle(notifier, half, stored);
    }
    return true;
  }

  /// Nothing is kept of answer [answerId] any more, and no ask says how it ends: the
  /// words so far stay, with their note.
  void _dropped(String answerId) {
    if (!keeps(answerId)) return;
    final half = _end(answerId);
    final notifier = _notifier;
    if (notifier == null || half == null || !half.isStreaming) return;
    _settle(notifier, half, null);
  }

  /// Answer [answerId] is kept no more, and waits on nothing: as it is shown, if it is.
  ChatMessage? _end(String answerId) {
    _turns.remove(answerId);
    if (_promptsOf == answerId) _forgetPrompts();
    final notifier = _notifier;
    final half = notifier?._messages
        .where((message) => message.id == answerId)
        .firstOrNull;
    if (half != null) {
      notifier!.updateMessageById(
        answerId,
        (message) => message.copyWith(
          metadata: _withHermesCards({...?message.metadata}, const {}),
        ),
      );
    }
    return half;
  }

  void _settle(
    ChatMessagesNotifier notifier,
    ChatMessage half,
    _StoredHermesAnswer? stored,
  ) => notifier._settleColdHermesCheckpoint(
    _HermesConversationOwner.capture(_ref, _ref.read(activeConversationProvider)),
    half,
    whole: stored?.answer,
    error: stored == null ? notifier._hermesUnsureError : null,
    store: stored != null,
  );

  void _forgetAll() {
    _generation++;
    _reading = null;
    _openedAt = null;
    _turns.clear();
    _forgetPrompts();
  }

  void _forgetPrompts() {
    _cards = null;
    _promptsOf = null;
    unawaited(_prompts?.cancel());
    _prompts = null;
  }
}

final _hermesKeptAnswersProvider = Provider<_HermesKeptAnswers>(
  _hermesKeptAnswers,
);

_HermesKeptAnswers _hermesKeptAnswers(Ref ref) {
  final kept = _HermesKeptAnswers(ref);
  // Its own listener would sleep: this provider is only read.
  final clients = ref.container.listen<HermesBackendService?>(
    hermesApiServiceProvider,
    (before, client) {
      if (before != null) kept.left();
      if (client != null) kept.read();
    },
    weak: true,
  );
  final chats = ref.container.listen<Conversation?>(
    activeConversationProvider,
    (_, chat) => kept.closed(chat),
  );
  final dropped = ref.read(_hermesAsksProvider).dropped.listen((it) {
    if (it.chat == kept._chat?.id) kept._dropped(it.answer);
  });
  ref.onDispose(() {
    clients.close();
    chats.close();
    unawaited(dropped.cancel());
    kept._forgetAll();
  });
  return kept;
}

/// The device's own database. Null where it can't be opened: a turn is sent and shown
/// without it.
AppDatabase? _deviceDatabaseOrNull(dynamic ref) {
  try {
    return ref.read(directLocalDatabaseProvider) as AppDatabase;
  } catch (_) {
    return null;
  }
}

/// Whether this device keeps a turn of chat [chatId] that the Hermes connection in use
/// may still be at work on, and nothing here writes.
Future<bool> hermesTurnIsKeptIn(
  ProviderContainer container,
  String chatId,
) async {
  final database = chatId.startsWith(kHermesSessionConversationIdPrefix)
      ? _deviceDatabaseOrNull(container)
      : _readAppDatabaseOrNull(container);
  if (database == null) return false;
  final kept = await database.syncMetaDao.openHermesTurnsOf(chatId);
  if (kept.isEmpty) return false;
  await container.read(hermesConfigProvider.notifier).waitForSecretsHydration();
  final inUse = _hermesConnectionInUse(container);
  final store = container.read(_hermesRunProjectionStoreProvider);
  return inUse != null &&
      kept.any(
        (it) =>
            _openHermesTurnFrom(it.turn)?.connection == inUse &&
            !store.writes(it.answerId, chat: {chatId}),
      );
}

/// Completes once the chat open in [scope] shows its kept answers as being written,
/// where they are ([_HermesKeptAnswers]).
Future<void> hermesAnswersShownIn(ProviderContainer scope) async {
  scope.read(chatMessagesProvider);
  await scope.read(_hermesKeptAnswersProvider).whenRead();
}

const _hermesCardKeys = [kHermesApprovalMeta, kHermesDecisionMeta];

/// [metadata] of an answer that waits on [cards] and on nothing else; null, that is
/// not known. A card that is there already keeps what the person did with it.
Map<String, dynamic> _withHermesCards(
  Map<String, dynamic> metadata,
  Map<String, dynamic>? cards,
) {
  if (cards == null) return metadata;
  Object? idOf(Object? card) =>
      card is Map ? card['approvalId'] ?? card['requestId'] : null;
  for (final key in _hermesCardKeys) {
    final shown = metadata[key];
    final asked = cards[key];
    if (asked is Map) {
      metadata[key] = {
        ...asked.cast<String, dynamic>(),
        if (shown is Map && idOf(shown) == idOf(asked))
          'state': ?shown['state'],
      };
    } else if (shown is Map &&
        const {null, 'pending'}.contains(shown['state'])) {
      metadata.remove(key);
    }
  }
  return metadata;
}

/// [metadata] of an answer that is over, with what [whole], as Hermes ended it, says:
/// it waits for nothing more.
Map<String, dynamic> _hermesMetadataAtEnd(
  Map<String, dynamic>? metadata, [
  Map<String, dynamic>? whole,
]) => {
  ..._withHermesCards({...?metadata}, const {}),
  ...?whole,
}..remove(kHermesRunAwaitingAnswerKey);
