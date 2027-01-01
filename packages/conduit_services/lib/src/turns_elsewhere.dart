part of 'turns_service.dart';

/// Answers another of the account's devices asked for, in the chats the
/// windows show: each is told as a turn, as those begun here are. Over an
/// app's own container the app's page follows them ([TurnsService._followAppTurn]).
///
/// They are not ours: nothing but Stop stops them, neither leaving the account
/// nor the end of this service.
extension _AnswersElsewhere on TurnsService {
  /// The chats a window shows that the server says are answering, and no turn
  /// here runs in.
  void _followElsewhere() {
    if (_followsAppChat || _disposed) return;
    for (final chatId in _container.read(activeChatIdsProvider)) {
      if (_events.watches(chatId) && !isRunning(chatId)) {
        unawaited(_followIn(chatId));
      }
    }
  }

  /// The windows hear that [chatId] is answering before its copy is read, which can
  /// take seconds: until [_followIn] is over, its queue says so, and Stop is offered.
  void _tellOf(String chatId) {
    if (_toldElsewhere.add(chatId)) _publishAnswering(chatId);
  }

  void _publishAnswering(String chatId) {
    if (_disposed) return;
    final session = _sessionOf(chatId);
    if (session != null && !session.scope.isDisposed) {
      _publishQueue(session);
      return;
    }
    _events.emit(
      ConduitEventSpecs.queueChanged,
      queueGet(chatId),
      scope: chatId,
    );
  }

  /// [state], of a chat the windows were told is answering ([_tellOf]).
  QueueState _asTold(QueueState state) =>
      !state.answering && _toldElsewhere.contains(state.chatId)
      ? state.copyWith(answering: true, stop: true)
      : state;

  /// Stops the answer [_tellOf] told of: at the server now, and here once it is known
  /// which one that is. Null where none was told of, which is known without a wait: any
  /// other Stop takes effect at the press.
  Future<void>? _stopsElsewhere(String chatId, AccountScope account) {
    final looking = _lookingElsewhere[chatId];
    return looking == null ||
            !_toldElsewhere.contains(chatId) ||
            isRunning(chatId)
        ? null
        : _stopTold(chatId, account, looking.future);
  }

  Future<void> _stopTold(
    String chatId,
    AccountScope account,
    Future<void> looked,
  ) async {
    try {
      await _container.read(apiServiceProvider)?.stopTasksByChat(chatId);
    } on Object catch (error) {
      // Asked again below, which says whether it was taken.
      DebugLogger.warning(
        'answer-elsewhere-not-stopped',
        scope: 'daemon/turns',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    await looked;
    final session = _sessionOf(chatId);
    final turn = session?.turn;
    if (session != null &&
        turn != null &&
        turn.runsElsewhere &&
        !turn.finished &&
        account.isCurrent) {
      await _stopTurn(session, turn);
    }
  }

  /// The server says that one starts. The windows are told of another person's only once
  /// it is read: it isn't this account's to stop.
  void _startedElsewhere(({String chatId, bool again, bool isOthers}) start) {
    final chatId = start.chatId;
    if (_disposed || !_events.watches(chatId)) return;
    if (!start.again) {
      if (isRunning(chatId)) return;
      if (!start.isOthers) _tellOf(chatId);
      unawaited(_followIn(chatId));
      return;
    }
    if (_lookingElsewhere.containsKey(chatId)) {
      _startedMeanwhile.add(chatId);
      if (!start.isOthers && !isRunning(chatId)) _tellOf(chatId);
    } else if (_sessionOf(chatId)?.turn?.runsElsewhere ?? false) {
      _startedMeanwhile.add(chatId);
    } else if (!isRunning(chatId)) {
      if (!start.isOthers) _tellOf(chatId);
      unawaited(_followIn(chatId));
    }
  }

  /// The LibreChat chats among [chatIds], which a window has just opened, whose
  /// answer their server is still writing: this service was started again in the
  /// middle of it, say.
  void _followLibreChat(Iterable<String> chatIds) {
    if (_followsAppChat || _disposed) return;
    if (_container.read(libreChatStreamClientProvider) == null) return;
    for (final chatId in chatIds) {
      if (!_events.watches(chatId) || isRunning(chatId)) continue;
      if (_lookingElsewhere.containsKey(chatId)) {
        _lookAgain.add(chatId);
      } else {
        unawaited(_followIn(chatId, look: _lookInLibreChat));
      }
    }
  }

  /// Whether the LibreChat account in charge has [chatId] stored.
  Future<bool> _isLibreChats(String chatId) async =>
      await _container
          .read(chatDatabaseRepositoryProvider)
          .libreChatLocation
          ?.database
          .chatsDao
          .getChat(chatId) !=
      null;

  Future<void> _lookInLibreChat(String chatId) async {
    do {
      _lookAgain.remove(chatId);
      await _lookOnceInLibreChat(chatId);
    } while (_lookAgain.contains(chatId) &&
        !_disposed &&
        _events.watches(chatId) &&
        !isRunning(chatId));
  }

  Future<void> _lookOnceInLibreChat(String chatId) async {
    // Another account can be in charge after each wait: the chat is not its.
    final account = AccountScope.capture(_container);
    bool over() => _disposed || !account.isCurrent || isRunning(chatId);
    // A window listens to more than chats, and to other backends'.
    if (!await _isLibreChats(chatId) || over()) return;
    // Read before the wait for the server, while the account is in charge.
    final reading = loadConversationOnce(_container, chatId)..ignore();
    final found = await lookAtLibreChatReply(_container, chatId, reading);
    if (over()) return;
    final chat = await reading;
    if (!isLibreChatConversation(chat) || over()) return;
    switch (found) {
      case LibreChatReplyLook.nothing:
        return;
      case LibreChatReplyLook.readAgain:
        _container.invalidate(loadConversationProvider(chatId));
        _announce(chatId);
        return;
      case LibreChatReplyLook.writing:
    }
    final session = await _sessionFor(chatId, account: account, follow: false);
    try {
      if (TurnsService._busy(session) || !_events.watches(chatId)) return;
      final before = session.turn;
      session.followsElsewhere = true;
      await followLibreChatReplyIn(session.scope.container, chat);
      final followed = !identical(session.turn, before);
      if (followed) _lookAgain.remove(chatId);
      if (session.scope.isDisposed || !account.isCurrent) return;
      if (!TurnsService._busy(session)) session.followsElsewhere = false;
      // It ended before it could be followed.
      if (!followed) {
        _container.invalidate(loadConversationProvider(chatId));
        _announce(chatId);
      }
    } finally {
      _release(session);
    }
  }

  /// The chats among [chatIds], which a window shows, with an answer that Hermes may
  /// still be writing for this device: the app was ended in the middle of it.
  void _followHermes(Iterable<String> chatIds) {
    if (_followsAppChat || _disposed) return;
    if (_container.read(hermesApiServiceProvider) == null) return;
    for (final chatId in chatIds) {
      if (!_events.watches(chatId) || isRunning(chatId)) continue;
      if (_lookingElsewhere.containsKey(chatId)) {
        // What looks now may have asked too early, or look for another's answer.
        _lookAgainInHermes.add(chatId);
      } else {
        unawaited(_followIn(chatId, look: _lookInHermes));
      }
    }
  }

  /// Looks again once there is a client, or an account's storage: a window can be
  /// open before.
  List<ProviderSubscription<Object?>> _followHermesOnceThere() => [
    _container.listen<HermesBackendService?>(hermesApiServiceProvider, (_, now) {
      _hearHermesSessions(now);
      if (now != null) _followHermes(_events.watchedScopes);
    }, fireImmediately: true),
    _container.listen<AppDatabase?>(appDatabaseProvider, (_, now) {
      if (now != null) _followHermes(_events.watchedScopes);
    }),
  ];

  Future<void> _lookInHermes(String chatId) async {
    final account = AccountScope.capture(_container);
    if (!await hermesTurnIsKeptIn(_container, chatId)) {
      return _lookAtHermesSession(chatId, account);
    }
    if (_disposed ||
        !account.isCurrent ||
        isRunning(chatId)) {
      return;
    }
    final session = await _sessionFor(chatId, account: account, follow: false);
    try {
      if (TurnsService._busy(session) || !_events.watches(chatId)) return;
      session.followsElsewhere = true;
      await hermesAnswersShownIn(session.scope.container);
      if (session.scope.isDisposed || !account.isCurrent) return;
      _project(session);
      if (!TurnsService._busy(session)) session.followsElsewhere = false;
    } finally {
      _release(session);
    }
  }

  /// Whether [session]'s chat shows an answer that Hermes began by itself: to a
  /// message that waited in its queue, or another device's. The windows read the chat
  /// for its question.
  bool _followsHermesTurn(_ChatSession session, List<ChatMessage> messages) {
    final chatId = session.chatId;
    final answer = messages.lastOrNull;
    if (chatId == null ||
        answer == null ||
        !answer.isStreaming ||
        !_tellsOf(session, chatId, answer.id) ||
        !_container.read(followedHermesAnswersProvider).containsKey(answer.id)) {
      return false;
    }
    session.followsElsewhere = true;
    _announce(chatId);
    return true;
  }

  /// Whether answer [answerId], begun without a turn here, is told as one: where a
  /// window shows [chatId]. One to a message queued here is told in any case, as what is
  /// sent is: it can wait for an approval.
  bool _tellsOf(_ChatSession session, String chatId, String answerId) =>
      _events.watches(chatId) ||
      !session.root &&
          _container.read(followedHermesAnswersProvider)[answerId] == true;

  void _endedElsewhere(_ChatSession session, _Turn turn) {
    session.followsElsewhere = false;
    if (_startedMeanwhile.remove(turn.chatId)) {
      // Not told of yet: that word can have been of this same answer.
      unawaited(_followIn(turn.chatId));
    }
  }

  /// Follows an answer of this account's that the server's copy of [chatId] ends
  /// with and has as not done, where no turn runs here: whatever says that one
  /// may be there leads here.
  Future<void> _followIn(
    String chatId, {
    Future<void> Function(String chatId)? look,
  }) async {
    if (_lookingElsewhere.containsKey(chatId)) return;
    final looking = _lookingElsewhere[chatId] = Completer<void>();
    try {
      do {
        _startedMeanwhile.remove(chatId);
        await (look ?? _lookIn)(chatId);
      } while (!_disposed &&
          !isRunning(chatId) &&
          _startedMeanwhile.contains(chatId));
    } on Object catch (error, stackTrace) {
      // Another account is in charge, or the chat can't be read now: its end
      // brings the answer, as `chats.changed` does.
      DebugLogger.error(
        'answer-elsewhere-not-followed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
        data: <String, Object?>{'chatId': chatId},
      );
    } finally {
      _lookingElsewhere.remove(chatId);
      if (_toldElsewhere.remove(chatId)) _publishAnswering(chatId);
      looking.complete();
      if (_lookAgainInHermes.remove(chatId)) _followHermes([chatId]);
    }
  }

  Future<void> _lookIn(String chatId) async {
    // The server also lists what it does after an answer, as making a title:
    // only its copy says whether one is being written.
    final chat = await _container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    if (chat == null ||
        !answersUnfinished(chat, _container.read(currentUserProvider2)?.id) ||
        isRunning(chatId)) {
      return;
    }
    _container.invalidate(loadConversationProvider(chatId));
    final session = await _sessionFor(chatId, follow: false);
    try {
      if (TurnsService._busy(session) || !_events.watches(chatId)) return;
      session.followsElsewhere = true;
      await followAnswerIn(
        session.scope.container.read(chatMessagesProvider.notifier),
        chat,
      );
      if (session.scope.isDisposed) return;
      _project(session);
      if (!TurnsService._busy(session)) session.followsElsewhere = false;
    } finally {
      _release(session);
    }
  }
}
