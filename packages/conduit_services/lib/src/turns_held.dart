part of 'turns_service.dart';

/// A request Open WebUI holds until a reply running in its chat ends
/// (0.13.4's queue) is never a turn: Open WebUI's own client takes each of
/// its empty answers away at once, shows the question waiting, and reloads
/// the chat when the answer comes under new ids. Each answer ends held, once.
extension _HeldTurns on TurnsService {
  /// Whether the server held the request for answer [answerId] until another
  /// reply in its chat ends (Open WebUI 0.13.4), as the core recorded it: the
  /// core takes that empty answer away, and the server's own answer comes
  /// under other ids. Not the question's mark, which the core leaves off once
  /// a pull has stored an answer to it, and which a pull can replace.
  bool _requestHeld(String answerId) =>
      _container.read(heldCompletionsProvider).contains(answerId);

  /// Whether the server holds the answer to [answerId]'s request until the
  /// reply is written, and has let the time to refuse it pass: the turn starts
  /// then, though its send has not settled. Of [pending]'s own request: an
  /// earlier one of the same answer says nothing of it.
  bool _heldPastRefusal(_PendingTurn pending, String answerId) {
    final held = _container.read(heldAnswersProvider)[answerId];
    return held != null && !identical(held, pending.heldBefore[answerId]);
  }

  /// Starts the turns whose answers count as held from now on.
  ProviderSubscription<Object?> _watchHeldAnswers() =>
      _container.listen<Object?>(heldAnswersProvider, (_, _) {
        for (final session in _sessions) {
          _project(session);
        }
      });

  /// [turn]'s request was held by the server ([_requestHeld]): the turn ends
  /// here, with neither an answer nor a failure, as a queued one does
  /// ([_handOffQueued]), even once the server has answered the question. The
  /// windows fetch the chat, where the question shows waiting, or with the
  /// answer a pull stored meanwhile; a later answer comes with a later fetch.
  /// A comparison's other answers end held first, the same way.
  void _endHeld(_ChatSession session, _Turn turn) {
    final companions = _endWaitingCompanions(turn, held: true);
    turn.finished = true;
    _releaseTurnStreams(turn);
    if (!turn.ended.isCompleted) turn.ended.complete();
    turn.ticker?.cancel();
    final pending = session.pending;
    if (pending != null && identical(pending, turn.pending)) {
      session.pending = null;
    }
    _scheduleLinger(session);
    _emitHeld(session, turn.chatId, turn.messageId, companions: companions);
  }

  /// Ends each of [turn]'s other answers still to come as the turn's own is
  /// about to: its request waits, at the server ([held]) or in the outbox.
  List<TurnFinished> _endWaitingCompanions(
    _Turn turn, {
    bool held = false,
    bool queued = false,
  }) {
    final ended = <TurnFinished>[];
    for (final entry in turn.companions.entries) {
      if (entry.value.finished) continue;
      entry.value.finished = true;
      _remember(entry.key);
      final finished = TurnFinished(
        chatId: turn.chatId,
        messageId: entry.key,
        ok: true,
        held: held,
        queued: queued,
      );
      ended.add(finished);
      _events.emit(ConduitEventSpecs.turnFinished, finished);
    }
    return ended;
  }

  /// Tells the windows [messageId]'s turn ended held, after [companions], its
  /// comparison's other answers that did. From now on the scope waits for
  /// the server's answer ([_scheduleLinger]), and announces the chat when it
  /// comes ([_project]), however soon that is.
  void _emitHeld(
    _ChatSession session,
    String? chatId,
    String messageId, {
    List<TurnFinished> companions = const <TurnFinished>[],
  }) {
    session.heldSince ??= _now();
    if (chatId == null) return;
    _remember(messageId);
    final finished = TurnFinished(
      chatId: chatId,
      messageId: messageId,
      ok: true,
      held: true,
    );
    // A window back after `turn.started` is told too ([catchUp]): once the
    // server has answered, nothing in the chat shows the turn ended.
    session.ended = _Ended.held(<TurnFinished>[...companions, finished]);
    _events.emit(ConduitEventSpecs.turnFinished, finished);
    // Told once the chat shows the hold: [_project] announces it when the
    // empty answers still here go.
    if (_showsHeldAnswer(session)) {
      session.heldUnannounced = true;
    } else {
      _announce(chatId);
    }
  }

  /// Whether [session]'s transcript still shows an empty answer of a
  /// request the server held.
  bool _showsHeldAnswer(_ChatSession session) =>
      !session.scope.isDisposed &&
      session.scope.messages.any(
        (m) => m.role == 'assistant' && _requestHeld(m.id),
      );

  /// [pending]'s request was held before its turn started: each of its
  /// answers ends held, a comparison's other answers first, as [_endHeld]
  /// ends a started turn's.
  void _endHeldBeforeStart(
    _ChatSession session,
    _PendingTurn pending,
    String answerId,
  ) {
    final chatId = session.chatId;
    final companions = <TurnFinished>[];
    if (chatId != null) {
      for (final id in pending.columns) {
        if (id == answerId) continue;
        _remember(id);
        final finished = TurnFinished(
          chatId: chatId,
          messageId: id,
          ok: true,
          held: true,
        );
        companions.add(finished);
        _events.emit(ConduitEventSpecs.turnFinished, finished);
      }
    }
    _endQueuedBeforeStart(session, pending, answerId);
    _emitHeld(session, chatId, answerId, companions: companions);
  }

  /// Ends [pending], whose answer [answerId] the core queued (or removed)
  /// before it ever started: `turns.send` answers with it, and the chat no
  /// longer counts as answering, so its scope can linger and close.
  void _endQueuedBeforeStart(
    _ChatSession session,
    _PendingTurn pending,
    String answerId,
  ) {
    final chatId = session.chatId;
    if (chatId == null) return;
    if (!pending.started.isCompleted) {
      pending.started.complete(
        _Turn(
          streamId: _nextStreamId++,
          chatId: chatId,
          messageId: answerId,
          model: pending.model,
          userMessageId: pending.userMessageId,
          clientOwned: false,
        )..finished = true,
      );
    }
    if (identical(session.pending, pending)) session.pending = null;
    _scheduleLinger(session);
  }
}
