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
        ? service.sessionNews
              .where((id) => _hermesRuns(service, id))
              .listen((id) => _followHermes([hermesChatId(id)]))
        : null;
  }

  Future<void> _lookAtHermesSession(String chatId, AccountScope account) async {
    final sessionId = hermesSessionOf(chatId);
    final hermes = _hermes;
    final service = _container.read(hermesApiServiceProvider);
    if (sessionId == null ||
        hermes == null ||
        service is! HermesDesktopApiService ||
        await hermes.elsewhere(sessionId) != null) {
      return;
    }
    bool stands() =>
        !_disposed &&
        account.isCurrent &&
        identical(_container.read(hermesApiServiceProvider), service);
    int? after;
    // Null where there is nothing to show of it.
    Future<List<ChatMessage>?> read({required bool atEnd}) async {
      // Asked first: that is what attaches the session, and has its state.
      final waits = await service.pendingDecisionsForSession(sessionId);
      if (!stands() || !atEnd && !_hermesRuns(service, sessionId)) return null;
      final rows = await hermes.transcript(sessionId, reload: true);
      final running = _hermesRuns(service, sessionId);
      if (!stands() || !atEnd && !running) return null;
      final from = after ??= hermesRunningTurnAfter(rows);
      List<ChatMessage> answered(List<ChatMessage> messages, int after) =>
          withHermesRunningAnswer(
            messages,
            sessionId: sessionId,
            modelId: kHermesDefaultModelId,
            after: after,
            running: running && after == from,
            waits: waits,
          );
      return {
        ...?_sessionOf(chatId)?.hermesTurns,
        from,
      }.fold<List<ChatMessage>>(rows, answered);
    }

    final messages = await read(atEnd: false);
    if (messages == null ||
        isRunning(chatId) ||
        _sessionOf(chatId)?.hermesTurnStopped == after) {
      return;
    }
    final session = await _sessionFor(chatId, account: account, follow: false);
    try {
      if (TurnsService._busy(session) || !_events.watches(chatId)) return;
      session.followsElsewhere = true;
      session.hermesTurns.add(after!);
      _showHermesSession(session, messages);
      final turn = session.turn;
      if (!TurnsService._busy(session) || turn == null) {
        session.followsElsewhere = false;
        return;
      }
      _announce(chatId);
      _followHermesSession(session, turn, service, sessionId, read);
    } finally {
      _release(session);
    }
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
    HermesDesktopApiService service,
    String sessionId,
    Future<List<ChatMessage>?> Function({required bool atEnd}) read,
  ) {
    bool over() => turn.finished || turn.stopped || session.scope.isDisposed;
    var reading = false;
    var again = false;
    Future<void> readAgain() async {
      again = true;
      if (reading) return;
      reading = true;
      try {
        while (again && !over()) {
          again = false;
          final messages = await read(atEnd: true);
          if (messages != null && !over()) {
            _showHermesSession(session, messages);
          }
        }
      } on Object catch (error) {
        // The next change reads it.
        DebugLogger.warning(
          'session-not-read',
          scope: 'daemon/turns',
          data: {'errorType': error.runtimeType.toString()},
        );
      } finally {
        reading = false;
      }
    }

    final changes = service.sessionNews
        .where((id) => id == sessionId)
        .listen(
          (_) => unawaited(readAgain()),
          // Another connection is in use: nothing tells of this one any more.
          onDone: () {
            if (over()) return;
            _showHermesSession(session, [
              for (final message in session.scope.messages)
                message.id == turn.messageId
                    ? hermesRunningAnswerLeft(message)
                    : message,
            ]);
          },
        );
    unawaited(
      turn.ended.future.whenComplete(() {
        unawaited(changes.cancel());
        // The next one can have begun by then.
        if (turn.stopped) {
          session.hermesTurnStopped = session.hermesTurns.last;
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
}
