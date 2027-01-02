part of 'turns_service.dart';

/// Turns that a gateway runs in a chat of Hermes's own that a window shows, and that
/// nothing here began or keeps: a plugin's, say, or another device's. Each is told as a
/// turn, its answer as far as Hermes has stored it, with what it waits for the person
/// on. It is read again at each change, until the session is idle.
extension _HermesElsewhere on TurnsService {
  /// Looks at a shown chat as a turn begins in its session, or there is news of it.
  void _hearHermesSessions(HermesBackendService? service) {
    unawaited(_hermesSessions?.cancel());
    _hermesSessions = service is HermesDesktopApiService && !_disposed
        ? service.sessionNews.listen((id) {
            if (_hermesRuns(service, id)) {
              _followHermes([hermesChatId(id)]);
              return;
            }
            _hermes?.ranOut(id);
            if (service.isTranscriptShortened(id) ||
                _endsInLeftAnswer(hermesChatId(id))) {
              unawaited(_readHermesAgain(service, id));
            }
          })
        : null;
  }

  /// Whether the page of [chatId] still ends in an answer that its Hermes can have gone
  /// on with, and that one is in use: it was left there, as another connection came into
  /// use, or stopped while that couldn't be told. The page has only the beginning.
  /// Another Hermes can have a session of the same id.
  bool _endsInLeftAnswer(String chatId) {
    final session = _sessionOf(chatId);
    final id = hermesSessionOf(chatId);
    if (session == null || id == null || session.scope.isDisposed) return false;
    final answer = session.scope.messages.lastOrNull;
    return (answer?.metadata?[kMessageServerUnfinishedMetadataKey] == true ||
            answer?.error?.turnMayHaveRun == true) &&
        (answer?.metadata?[kHermesConnectionIdentityMetadataKey] ??
                TurnsService._hermesConnectionOf(
                  session.scope.conversation,
                  id,
                )) ==
            _hermes?.connection.identity;
  }

  /// Whether [shown], a page, ends in an answer that Hermes may not have finished, and
  /// [rows], its copy, don't have that to its end. It may not even have the question.
  /// Others can have asked more there since.
  static bool _mayLack(List<ChatMessage> rows, List<ChatMessage> shown) {
    if (shown.lastOrNull?.error?.turnMayHaveRun != true) return false;
    final asked = shown.where((message) => message.role == 'user');
    if (asked.isEmpty) return true;
    final turns = rows.splitBefore((message) => message.role == 'user').where(
      (turn) => turn.first.role == 'user',
    );
    final turn = turns
        .skip(asked.length - 1)
        .where((turn) => hermesSameQuestion(turn.first, asked.last))
        .firstOrNull;
    return turn == null || !hermesRowsEndInWords(turn);
  }

  /// Reads session [id] again after an undo elsewhere, or for an answer that was left
  /// there, also where no window shows it now.
  Future<void> _readHermesAgain(
    HermesDesktopApiService service,
    String id,
  ) async {
    final chatId = hermesChatId(id);
    // Undone elsewhere, it lacks what it has no more.
    final shortened = service.isTranscriptShortened(id);
    // What was read before has the turn still.
    _hermes?.forget(id);
    try {
      final rows = await _untilRead(
        () async => _hermes?.transcript(id, reload: true),
        while_: () =>
            !_disposed &&
            identical(_container.read(hermesApiServiceProvider), service),
      );
      if (rows == null ||
          _disposed ||
          !identical(_container.read(hermesApiServiceProvider), service)) {
        return;
      }
      final session = _sessionOf(chatId);
      if (session != null &&
          !shortened &&
          _mayLack(rows, session.scope.messages)) {
        return;
      }
      if (session != null &&
          !session.root &&
          !session.scope.isDisposed &&
          !TurnsService._busy(session)) {
        session.scope.container
            .read(chatMessagesProvider.notifier)
            .setMessages(_withHermesTurns(session, id, rows));
      }
      _announce(chatId);
    } on Object catch (error) {
      DebugLogger.warning(
        'session-not-read-again',
        scope: 'daemon/turns',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Reads session [id] again once a turn of [session] is over, where words of it were
  /// said while Hermes was out of reach: it stores them, in a moment at the latest. The
  /// turn that runs there by then is followed.
  Future<void> _fillHermesHoles(_ChatSession session, String id) async {
    final service = _container.read(hermesApiServiceProvider);
    if (service == null) return;
    bool wanted() =>
        !_disposed &&
        !session.scope.isDisposed &&
        !TurnsService._busy(session) &&
        identical(_container.read(hermesApiServiceProvider), service) &&
        hermesAnswersHaveHoles(session.scope.container);
    if (!wanted()) return;
    for (var tries = 1; tries <= 4 && wanted(); tries++) {
      try {
        final rows = await _hermes?.transcript(id, reload: true);
        if (rows == null || !wanted()) return;
        if (hermesHolesAreFilledBy(session.scope.container, rows)) {
          session.scope.container
              .read(chatMessagesProvider.notifier)
              .setMessages(_withHermesTurns(session, id, rows));
          _announce(hermesChatId(id));
        }
      } on Object catch (error) {
        DebugLogger.warning(
          'missed-words-not-read',
          scope: 'daemon/turns',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (wanted()) await _pause(Duration(seconds: 1 << tries));
    }
    // The next turn can have begun meanwhile, which nobody here heard.
    if (service is HermesDesktopApiService && _hermesRuns(service, id)) {
      _followHermes([hermesChatId(id)]);
    }
  }

  /// What [read] gives, asked for again a few times where it fails: nothing else would
  /// come to have it read. Not where [while_] no longer holds.
  Future<T> _untilRead<T>(
    Future<T> Function() read, {
    required bool Function() while_,
  }) async {
    for (var tries = 1; ; tries++) {
      try {
        return await read();
      } on Object {
        if (tries == 4 || !while_()) rethrow;
        await _pause(Duration(seconds: 1 << tries));
        if (!while_()) rethrow;
      }
    }
  }

  /// Has the windows read the chat again where answer [id], which is stopped here, gets
  /// its failure only once its turn is over: Hermes can take a while to refuse a Stop.
  void _hearLateFailure(_ChatSession session, String id) {
    if (session.scope.isDisposed) return;
    session.lateFailures.remove(id)?.close();
    session.lateFailures[id] = session.scope.container.listen<Object?>(
      chatMessagesProvider.select(
        (messages) =>
            messages.where((message) => message.id == id).firstOrNull?.error,
      ),
      (_, error) {
        if (error == null) return;
        session.lateFailures.remove(id)?.close();
        final chatId = session.chatId;
        if (chatId == null || TurnsService._busy(session)) return;
        _announce(chatId);
        // The turn can be over there already, and nothing tells of that again.
        final service = _container.read(hermesApiServiceProvider);
        final sessionId = hermesSessionOf(chatId);
        if (sessionId != null &&
            service is HermesDesktopApiService &&
            !_hermesRuns(service, sessionId) &&
            _endsInLeftAnswer(chatId)) {
          unawaited(_readHermesAgain(service, sessionId));
        }
      },
    );
  }

  /// Whether [answer] is to a turn that something else began, which is followed here.
  bool _isHermesElsewhere(ChatMessage answer) =>
      isRestoredHermesDesktopRunningMessage(answer) ||
      _container.read(followedHermesAnswersProvider).containsKey(answer.id);

  /// Stops [turn], which something else began. Where Hermes refuses, it goes on.
  Future<void> _stopHermesSession(_ChatSession session, _Turn turn) async {
    final stopped = await session.scope.container.read(
      stopGenerationSettledProvider,
    )();
    if (stopped) {
      // Hermes can say for a moment that it runs.
      final service = _container.read(hermesApiServiceProvider);
      if ((service, hermesSessionOf(turn.chatId))
          case (final HermesDesktopApiService service, final id?)) {
        session.hermesTurnStopped =
            service.runningTurnFor(id)?.id ?? session.hermesTurnStopped;
      }
      return;
    }
    if (turn.finished || session.scope.isDisposed) return;
    turn.stopped = false;
    // What came meanwhile was left unread.
    session.hermesReads?.call();
    _project(session);
    throw const RpcError(
      code: ConduitErrorCodes.connectionFailed,
      retryable: true,
      debugMessage: 'Hermes did not stop the turn',
    );
  }

  /// [rows], session [id] as it is stored, with each turn that was followed here as one
  /// answer; [running] draws the one that runs.
  static List<ChatMessage> _withHermesTurns(
    _ChatSession? session,
    String id,
    List<ChatMessage> rows, {
    HermesTurnPlace? here,
    List<ChatMessage> Function(List<ChatMessage> messages)? running,
  }) {
    var messages = rows;
    for (final turn in session?.hermesTurns.values ?? const <HermesTurnPlace>[]) {
      if (turn.key == here?.key || !hasHermesTurn(rows, turn)) continue;
      messages = withHermesRunningAnswer(
        messages,
        sessionId: id,
        modelId: kHermesDefaultModelId,
        place: turn,
        running: false,
      );
    }
    return running?.call(messages) ?? messages;
  }

  Future<void> _lookAtHermesSession(String chatId, AccountScope account) async {
    final sessionId = hermesSessionOf(chatId);
    final hermes = _hermes;
    final service = _container.read(hermesApiServiceProvider);
    if (sessionId == null ||
        hermes == null ||
        service is! HermesDesktopApiService ||
        await hermes.elsewhere(sessionId) != null ||
        _followsHermesItself(chatId)) {
      return;
    }
    bool stands() =>
        !_disposed &&
        account.isCurrent &&
        identical(_container.read(hermesApiServiceProvider), service);
    // Heard from before the first read on: what comes during it is read again.
    final news = _HermesNews(service, sessionId);
    HermesTurnPlace? place;
    var ran = false;
    // An older gateway names none.
    String? turnId;
    bool goesOn() {
      final now = service.runningTurnFor(sessionId)?.id;
      return _hermesRuns(service, sessionId) &&
          (now == null || turnId == null || now == turnId);
    }

    // The rows as last read, with what the turn has said since.
    List<ChatMessage> Function()? shown;
    var said = const <String>[];
    // As last read, also where older rows are drawn, and by which read.
    var waits = const <HermesPendingDesktopDecision>[];
    var waitsOf = 0;
    var reads = 0;
    // A question can be answered here while what it waits for is read: that read has it
    // still. One that a later read lists was not answered at Hermes, and is asked again.
    final answered = <String, ({Object card, int during})>{};
    List<HermesPendingDesktopDecision> open() {
      final session = _sessionOf(chatId);
      if (session != null && !session.scope.isDisposed) {
        for (final message in session.scope.messages) {
          final card = message.metadata?[kHermesDecisionMeta];
          if (card case {'state': 'resolved', 'requestId': final String id}
              when !identical(answered[id]?.card, card)) {
            answered[id] = (card: card as Object, during: reads);
          }
        }
      }
      return [
        for (final wait in waits)
          if ((answered[wait.requestId]?.during ?? -1) < waitsOf) wait,
      ];
    }

    void Function()? says;
    StreamSubscription<List<String>>? words;
    // Null where there is nothing to show of it.
    Future<List<ChatMessage>?> read({required bool atEnd}) async {
      // Asked first: that is what attaches the session, and has its state.
      open();
      final asked = ++reads;
      final listed = await service.pendingDecisionsForSession(sessionId);
      (waits, waitsOf) = (listed, asked);
      if (!stands() || !atEnd && !_hermesRuns(service, sessionId)) return null;
      ran = true;
      final began = service.runningTurnFor(sessionId);
      turnId ??= began?.id;
      words ??= service.liveWords(sessionId, turn: turnId).listen((parts) {
        said = parts;
        says?.call();
      }, onDone: () => words = null);
      late List<ChatMessage> rows;
      late bool ranBefore, running;
      do {
        ranBefore = goesOn();
        rows = await hermes.transcript(sessionId, reload: true);
        if (!stands()) return null;
        running = goesOn();
        // Read as it ended, it can lack its last words.
      } while (ranBefore && !running);
      final here = place = hermesTurnPlaceNow(
        rows,
        place ?? hermesTurnPlace(rows, began),
      );
      if (!atEnd && !running) return null;
      return (shown = () => _withHermesTurns(
        _sessionOf(chatId),
        sessionId,
        rows,
        here: here,
        running: (messages) => withHermesRunningAnswer(
          messages,
          sessionId: sessionId,
          modelId: kHermesDefaultModelId,
          place: here,
          running: running,
          waits: open(),
          said: said,
        ),
      ))();
    }

    var followed = false;
    try {
      final messages = await read(atEnd: false);
      if (messages == null) {
        if (!stands() || isRunning(chatId)) return;
        if (_endsInLeftAnswer(chatId)) {
          await _readHermesAgain(service, sessionId);
        } else if (ran) {
          // It ended as it was read.
          _announce(chatId);
        }
        return;
      }
      if (isRunning(chatId) ||
          _followsHermesItself(chatId) ||
          _sessionOf(chatId)?.hermesTurnStopped == place!.key) {
        return;
      }
      final session = await _sessionFor(
        chatId,
        account: account,
        follow: false,
      );
      try {
        if (!stands() ||
            TurnsService._busy(session) ||
            !_events.watches(chatId)) {
          return;
        }
        session.followsElsewhere = true;
        session.hermesTurns[place!.key] = place!;
        _showHermesSession(session, messages);
        final turn = session.turn;
        if (!TurnsService._busy(session) || turn == null) {
          session.followsElsewhere = false;
          return;
        }
        _announce(chatId);
        followed = true;
        _followHermesSession(session, turn, news, () async {
          final messages = await read(atEnd: true);
          if (messages != null) session.hermesTurns[place!.key] = place!;
          return messages;
        }, runs: () => _hermesRuns(service, sessionId));
        says = () {
          if (!turn.finished && !turn.stopped && !session.scope.isDisposed) {
            _showHermesSession(session, shown!());
          }
        };
        unawaited(turn.ended.future.whenComplete(() => words?.cancel()));
      } finally {
        _release(session);
      }
    } finally {
      if (!followed) {
        news.close();
        unawaited(words?.cancel());
      }
    }
  }

  /// Whether [chatId] was open here as the turn began, and writes it out by itself, also
  /// while no window showed it. That is told to the window now.
  bool _followsHermesItself(String chatId) {
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) return false;
    final answer = session.scope.messages.lastOrNull;
    if (answer == null ||
        !answer.isStreaming ||
        !_container.read(followedHermesAnswersProvider).containsKey(answer.id)) {
      return false;
    }
    _project(session);
    return true;
  }

  static bool _hermesRuns(HermesDesktopApiService service, String sessionId) =>
      service.turnStateFor(sessionId) == HermesDesktopTurnState.running;

  void _showHermesSession(_ChatSession session, List<ChatMessage> messages) {
    session.scope.container
        .read(chatMessagesProvider.notifier)
        .setMessages(messages);
    _project(session);
  }

  /// Reads [turn]'s session again at each change of it, one read at a time.
  void _followHermesSession(
    _ChatSession session,
    _Turn turn,
    _HermesNews news,
    Future<List<ChatMessage>?> Function() read, {
    required bool Function() runs,
  }) {
    bool over() => turn.finished || turn.stopped || session.scope.isDisposed;
    void left() => _showHermesSession(session, [
      for (final message in session.scope.messages)
        message.id == turn.messageId
            ? hermesRunningAnswerLeft(message)
            : message,
    ]);
    var reading = false;
    var again = false;
    Future<void> readAgain() async {
      again = true;
      if (reading) return;
      reading = true;
      try {
        while (again && !over()) {
          again = false;
          try {
            final messages = await _untilRead(
              read,
              // While it runs, the next change reads it.
              while_: () => !runs() && !again && !over(),
            );
            if (messages != null && !over()) {
              _showHermesSession(session, messages);
            }
          } on Object catch (error) {
            DebugLogger.warning(
              'session-not-read',
              scope: 'daemon/turns',
              data: {'errorType': error.runtimeType.toString()},
            );
            // It is over there, and what it said last can't be had.
            if (!runs() && !again && !over()) left();
          }
        }
      } finally {
        reading = false;
      }
    }

    session.hermesReads = () => unawaited(readAgain());
    news.tell(
      () => unawaited(readAgain()),
      // Another connection is in use: nothing tells of this one any more.
      gone: () => over() ? null : left(),
    );
    unawaited(
      turn.ended.future.whenComplete(() {
        news.close();
        session.hermesReads = null;
        // The next one can have begun by then.
        if (turn.stopped) {
          session.hermesTurnStopped = session.hermesTurns.keys.last;
        } else {
          _followHermes([turn.chatId]);
        }
      }),
    );
  }

  /// [answer] waits on no approval any more: the one a window was asked for was
  /// answered elsewhere, or is out of time.
  void _withdrawSettledHermesApproval(
    _ChatSession session,
    ChatMessage answer,
  ) {
    final gone = session.hermesApprovalGone;
    if (gone == null ||
        gone.isCompleted ||
        pendingHermesApprovalOf(
              session.scope.container,
              answer,
              includeResolving: true,
            ) !=
            null) {
      return;
    }
    gone.complete();
  }

  Future<void> _answerHermesApproval(
    _ChatSession session,
    _Turn turn,
    HermesPendingApproval approval,
    Completer<void> gone,
  ) async {
    final ask = _uiRequests;
    if (ask == null) return;
    // Nothing waits on the answer once its run is over, or the prompt gone.
    final until = Future.any<void>([turn.ended.future, gone.future]);
    bool over() =>
        session.scope.isDisposed || turn.finished || gone.isCompleted;
    Map<String, String>? heldBack;
    var failed = false;
    while (true) {
      final choice = await ask.askHermesApproval(
        summary: approval.summary ?? '',
        summaryHidden: approval.summaryHidden,
        summaryPartHidden: approval.summaryPartHidden,
        chatId: session.chatId,
        choices: OpenChatApprovals._hermesApprovalChoices(approval),
        cost: OpenChatApprovals._hermesApprovalCost(approval),
        approvalKind: approval.kind,
        access: approval.access,
        heldBack: heldBack,
        last: OpenChatApprovals._lastAnswer(approval, failed: failed),
        until: until,
      );
      if (choice == null || over()) return;
      final sent = await sentOrHeldBack(
        () => resolveHermesApproval(
          session.scope.container,
          approval,
          choice: choice,
        ),
      );
      if (sent.told == HermesDecisionAnswerOutcome.answered) return;
      DebugLogger.warning('hermes-approval-not-taken', scope: 'daemon/turns');
      if (over()) return;
      heldBack = sent.heldBack;
      failed = sent.told == HermesDecisionAnswerOutcome.failed;
      _tellApproval(sent.told);
      final now = session.scope.messages
          .where((message) => message.id == approval.messageId)
          .map((m) => pendingHermesApprovalOf(session.scope.container, m))
          .firstOrNull;
      if (now == null || now.promptKey != approval.promptKey) return;
      approval = now;
    }
  }
}

/// The news of one session, kept from the start until somebody listens to them.
final class _HermesNews {
  _HermesNews(HermesDesktopApiService service, String sessionId) {
    _heard = service.sessionNews
        .where((id) => id == sessionId)
        .listen(
          (_) => _tell == null ? _came = true : _tell!(),
          onDone: () => _gone == null ? _ended = true : _gone!(),
        );
  }

  late final StreamSubscription<String> _heard;
  void Function()? _tell;
  void Function()? _gone;
  bool _came = false;
  bool _ended = false;

  void tell(void Function() tell, {required void Function() gone}) {
    _tell = tell;
    _gone = gone;
    if (_ended) {
      gone();
    } else if (_came) {
      tell();
    }
  }

  void close() => unawaited(_heard.cancel());
}
