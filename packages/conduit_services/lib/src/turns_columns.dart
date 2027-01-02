part of 'turns_service.dart';

/// What a window was told of an answer's end, and what it was made from.
typedef _Told = ({_Ended end, Object from});

/// How a turn's own answer ends: with the turn, or, as the first column of a
/// comparison, by itself while the others are still being written. Whether it
/// is over, and how, is read from its message each time; only what the
/// windows were told last is kept ([_Turn.told]), so it is told once, and
/// again when its text, error or token counts have changed since.
extension _TurnColumns on TurnsService {
  /// Whether nothing writes [answer], one of [turn]'s, any more.
  bool _isOver(_Turn turn, ChatMessage answer) =>
      !answer.isStreaming &&
      // An Open WebUI answer is finished once the send that started it has
      // settled too; before that its placeholder can still be swapped for
      // the stored row while the request goes out.
      (turn.clientOwned || (turn.pending?.sendSettled ?? true));

  /// Whether [answer] ends before [turn] does. The first column whose tools
  /// may still be written on ([_goesOn]) ends with the turn.
  bool _endsAlone(_Turn turn, ChatMessage answer) =>
      _isOver(turn, answer) &&
      (answer.id != turn.messageId ||
          _stopped(turn, answer) ||
          !_goesOn(answer));

  /// Whether [turn]'s own [answer] was stopped by itself, and does not go on
  /// under another task. One adopted from the server may name none.
  static bool _stopped(_Turn turn, ChatMessage answer) =>
      turn.stoppedTask != null &&
      (answer.metadata?['taskId'] ?? turn.stoppedTask) == turn.stoppedTask;

  /// Whether the server may write on in [answer] though it does not look so: a
  /// tool call in it waits for the user, or was just answered. Open WebUI says
  /// `done` only at the end of an answer, never as one waits, and the core
  /// takes that back when the call is answered. A copy read from the server
  /// comes without that word: there the end is a completed message behind the
  /// last call (`tool_approval.py` puts an `in_progress` one as it goes on).
  static bool _goesOn(ChatMessage answer) {
    final output = answer.output ?? const <Map<String, dynamic>>[];
    if (!output.any((item) => item['type'] == 'function_call')) return false;
    final last = output.last;
    return answer.metadata?['responseDone'] != true &&
        answer.metadata?['tasksCancelled'] != true &&
        !(last['type'] == 'message' && last['status'] == 'completed');
  }

  List<MessageBlockDto> _told(String messageId, List<MessageBlockDto> blocks) =>
      withToolLines(_container, messageId, blocks);

  /// The running answers with a line about a tool are told again, as are the
  /// columns beside them that are over: a window keeps those until the last ends.
  void _tellToolLines() {
    for (final session in _sessions) {
      final turn = session.turn;
      if (turn == null || turn.finished || turn.expiring) continue;
      for (final blocks in [
        if (turn.told?.end case final end?)
          _blocksOf(session, end)
        else if (turn.hasParsedBlocks)
          _lastBlocks(session, turn),
        for (final MapEntry(key: id, value: column) in turn.companions.entries)
          if (column.end case final end?)
            _blocksOf(session, end)
          else if (column.hasParsedBlocks)
            _lastCompanionBlocks(session, turn, id),
      ]) {
        if (blocks == null || !nameTools(blocks.blocks)) continue;
        _events.emit(
          ConduitEventSpecs.turnBlocks,
          blocks,
          scope: turn.chatId,
        );
      }
    }
  }

  /// The blocks [turn]'s answer was last read as.
  TurnBlocks _lastBlocks(_ChatSession session, _Turn turn) => TurnBlocks(
    chatId: turn.chatId,
    messageId: turn.messageId,
    openWebUiLinks: _openWebUiLinks(session, turn),
    blocks: _told(turn.messageId, _opened(session, turn, turn.messageId, turn.lastBlocks)),
    artifacts: turn.lastArtifacts,
    tasks: _tasksOf(session),
  );

  /// The same for its companion [id].
  TurnBlocks _lastCompanionBlocks(
    _ChatSession session,
    _Turn turn,
    String id,
  ) {
    final companion = turn.companions[id]!;
    return TurnBlocks(
      chatId: turn.chatId,
      messageId: id,
      openWebUiLinks: _openWebUiLinks(session, turn, id),
      blocks: _told(id, _opened(session, turn, id, companion.lastBlocks)),
      artifacts: companion.lastArtifacts,
    );
  }

  List<MessageBlockDto> _opened(
    _ChatSession session,
    _Turn turn,
    String id,
    List<MessageBlockDto> blocks,
  ) {
    final named =
        pictures?.namedInAnswer(
          turn.chatId,
          blocks,
          account: () => AccountScope.capture(_container),
        ) ??
        blocks;
    if (session.scope.isDisposed) {
      return MessageBlocks.opened(
        named,
        const MadeItemOpening(notes: false, webClient: null),
        shown: const [],
        hermesIsHere: false,
      );
    }
    final answer = TurnsService._answerOf(session, turn, id);
    String? Function(ChatMessage)? names;
    return MessageBlocks.opened(
      named,
      session.scope.container.read(madeItemOpeningProvider),
      shown:
          answer != null &&
              isAnswerOfHermes(
                session.scope.conversation,
                answer,
                chatId: turn.chatId,
              )
          ? hermesShown(
              toolsOfAnswerEndingAt(
                    session.scope.messages,
                    answer.id,
                    displayModelName: (message) => (names ??= answerNameReader(
                      _container,
                      session.scope.conversation,
                    ))(
                      // Its placeholder may not name it yet.
                      message.model == null && message.id == turn.messageId
                          ? message.copyWith(model: turn.model)
                          : message,
                    ),
                  ) ??
                  answer.statusHistory,
            )
          : const [],
      hermesIsHere: _hermesIsHere(turn.chatId),
    );
  }

  /// Whose the links in one of [turn]'s answers are ([answerLinksAreOpenWebUi]);
  /// null once that answer can't be read.
  bool? _openWebUiLinks(_ChatSession session, _Turn turn, [String? id]) {
    final answer = TurnsService._answerOf(session, turn, id);
    return answer == null
        ? null
        : answerLinksAreOpenWebUi(session.scope.conversation, answer);
  }

  /// [turn]'s start, for the windows there now or one that comes later, with
  /// the answers that are over: a window did not wait for those.
  TurnStarted _startOf(_ChatSession session, _Turn turn) => TurnStarted(
    chatId: turn.chatId,
    messageId: turn.messageId,
    model: turn.model,
    companionIds: turn.companions.keys.toList(growable: false),
    over: [
      if (turn.companions.isNotEmpty)
        for (final id in turn.answers)
          if (TurnsService._answerOf(session, turn, id) case final answer?
              when (id == turn.messageId
                          ? turn.told
                          : turn.companions[id]?.end) !=
                      null ||
                  _endsAlone(turn, answer))
            id,
    ],
    displayNames: _answerNames(session, turn),
    queuedHere:
        _container.read(followedHermesAnswersProvider)[turn.messageId] ?? false,
  );

  Map<String, String> _writtenNames(_ChatSession? session) =>
      switch ((session, session?.turn)) {
        (final session?, final turn?) => _answerNames(session, turn),
        _ => const <String, String>{},
      };

  Map<String, String> _answerNames(_ChatSession session, _Turn turn) =>
      writtenAnswerNames(_container, session.scope.conversation, {
        for (final id in turn.answers)
          if (TurnsService._answerOf(session, turn, id) case final answer?)
            // Its placeholder may not name it yet; another column's never
            // goes by this one.
            id: answer.model == null && id == turn.messageId
                ? answer.copyWith(model: turn.model)
                : answer,
      });

  /// The first column is over while others run on: it says so as each of them
  /// will, and `turn.finished` still waits for the last.
  void _endOwnColumn(_ChatSession session, _Turn turn, ChatMessage answer) {
    if (turn.finished || turn.expiring) return;
    final before = turn.told;
    final told = _ownEnd(session, turn, answer, over: false);
    turn.told = told;
    if (!identical(told, before)) _tellOwnEnd(session, turn, told.end);
  }

  /// How [turn]'s own answer ends, by [answer] as it is now and [failure],
  /// its whole text parsed: what was told last, while that still holds.
  _Told _ownEnd(
    _ChatSession session,
    _Turn turn,
    ChatMessage? answer, {
    String? failure,
    bool over = true,
  }) {
    final told = turn.told;
    // Over by itself before the turn was: a stop or a loss is the others'.
    if (told != null && (answer == null || answer.isStreaming)) return told;
    final error =
        TurnsService._shownError(answer) ?? (told == null ? failure : null);
    final failed = error != null || answer?.error != null;
    final from = _madeFrom(answer, error);
    if (told != null && told.from == from) return told;
    turn.blocksEpoch++;
    _blockParser.releaseStream(turn.streamId);
    if (answer != null) turn.text = _wordsOf(answer, turn.chatId, over: over);
    if (answer != null && !answer.isStreaming) turn.settled.add(answer.id);
    // The whole answer, parsed reusing the worker's closed prefix.
    final blocks = _blocksSync(session, turn, finished: true);
    final end = failed
        ? _Ended(
            blocks: blocks,
            failed: TurnFailed(
              chatId: turn.chatId,
              messageId: turn.messageId,
              code: ConduitErrorCodes.serverError,
              // The server's own words: a refusal like "this model needs a
              // paid plan" is information only the server has. Apple's
              // engine's own texts carry their code too, as the stored
              // error block does.
              args: <String, String>{
                'detail': ?error,
                'type':
                    ?(tailscaleAlwaysErrorType(error) ?? appleErrorType(error)),
              },
              partialText: turn.text,
            ),
          )
        : _Ended(
            blocks: blocks,
            completed: TurnCompleted(
              chatId: turn.chatId,
              messageId: turn.messageId,
              text: turn.text,
              usage: TurnsService._usageOf(answer?.usage),
            ),
          );
    return (end: end, from: from);
  }

  /// What an [answer]'s end is made from, shown with [error].
  static Object _madeFrom(ChatMessage? answer, String? error) => (
    answer?.content,
    error,
    error != null || answer?.error != null,
    '${TurnsService._usageOf(answer?.usage)}',
    answer == null ? null : messageBlockInputsHash(answer),
  );

  /// Companion [id] of [turn] is over: told again when the server has added to
  /// it or taken something back since, as the turn's own answer is.
  void _correctCompanion(_ChatSession session, _Turn turn, String id) {
    final before = turn.companions[id]!.over;
    var answer = TurnsService._answerOf(session, turn, id);
    if (before == null || answer == null || answer.isStreaming) return;
    // Folded into the shown answer it is a version, which keeps less.
    if (answer.metadata == null) {
      answer = answer.copyWith(
        metadata: before.metadata,
        model: answer.model ?? before.model,
        statusHistory: before.statusHistory,
      );
    }
    Object from(ChatMessage a) => _madeFrom(a, TurnsService._shownError(a));
    if (from(answer) == from(before)) return;
    _finishCompanion(session, turn, id, answer, again: true);
  }

  /// Whether a Stop left [turn], over with [answer], nothing to show in any of
  /// its answers, not even why one failed.
  bool _stoppedEmpty(_ChatSession session, _Turn turn, ChatMessage? answer) =>
      session.stoppedWordless(turn, answer) &&
      [
        turn.told?.end,
        for (final other in turn.companions.values) other.end,
      ].every((end) => end?.blocks?.blocks.isEmpty ?? true);

  /// Its session ended, and with it each answer still being written: told
  /// with the words it had. One already over was told.
  void _tellExpired(_Turn turn) {
    void failed(String id, String text) => _events.emit(
      ConduitEventSpecs.turnFailed,
      TurnFailed(
        chatId: turn.chatId,
        messageId: id,
        code: ConduitErrorCodes.sessionExpired,
        partialText: text,
      ),
      scope: turn.chatId,
    );
    if (turn.told == null) failed(turn.messageId, turn.text);
    for (final MapEntry(key: id, value: companion) in turn.companions.entries) {
      if (!companion.finished) failed(id, companion.text);
      companion.finished = true;
    }
  }

  /// Whether the Hermes whose chat [chatId] is runs on this computer, by the
  /// address its connection is saved with now: another one's than that in use,
  /// too.
  bool _hermesIsHere(String chatId) {
    final session = hermesSessionOf(chatId);
    final owner = session == null
        ? null
        : _hermes?.connection.elsewhere(session);
    return owner == null
        ? _container.read(hermesIsHereProvider)
        : _hermes!.connection.isHere(owner);
  }

  /// The blocks [end] ended with, with what a click on them does now, and the
  /// chat's task list as it is now: an empty one when it had one then and has
  /// none any more. A copy of the chat without one says nothing else: another
  /// device may have made one since.
  TurnBlocks? _blocksOf(_ChatSession session, _Ended end) {
    final readable =
        !session.scope.isDisposed && session.scope.conversation != null;
    final blocks = end.blocks;
    return blocks?.copyWith(
      blocks: _told(
        blocks.messageId,
        MessageBlocks.opened(
          blocks.blocks,
          _container.read(madeItemOpeningProvider),
          // As it was told when it ended.
          shown: null,
          hermesIsHere: _hermesIsHere(blocks.chatId),
        ),
      ),
      tasks:
          _tasksOf(session) ??
          (readable && end.hadTasks ? const <ChatTaskDto>[] : null),
    );
  }

  void _tellOwnEnd(_ChatSession session, _Turn turn, _Ended ended) {
    final scope = turn.chatId;
    _events.emit(
      ConduitEventSpecs.turnBlocks,
      _blocksOf(session, ended)!,
      scope: scope,
    );
    if (ended.failed case final payload?) {
      _events.emit(ConduitEventSpecs.turnFailed, payload, scope: scope);
    }
    if (ended.completed case final payload?) {
      _events.emit(ConduitEventSpecs.turnCompleted, payload, scope: scope);
    }
  }

  /// An answer's last blocks and its end, as they went out but for the chat's
  /// task list ([_blocksOf]), to a window that subscribes later.
  void _emitEndTo(
    String sessionId,
    String chatId,
    bool Function(String event) wants,
    _Ended end,
  ) {
    final blocks = _blocksOf(_sessionOf(chatId)!, end);
    if (blocks != null && wants(ConduitEvents.turnBlocks)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnBlocks,
        blocks,
        scope: chatId,
      );
    }
    if (end.completed case final completed?
        when wants(ConduitEvents.turnCompleted)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnCompleted,
        completed,
        scope: chatId,
      );
    }
    if (end.failed case final failed? when wants(ConduitEvents.turnFailed)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnFailed,
        failed,
        scope: chatId,
      );
    }
  }

  bool _thoughtsShown(String chatId) => hermesThoughtsShown(
    _container.read(hermesApiServiceProvider),
    chatId,
  );

  /// [answer]'s words as the windows of chat [chatId] get them. Once its turn is
  /// [over] no more come, also where it was not stored as finished.
  String _wordsOf(ChatMessage answer, String chatId, {bool over = false}) =>
      answerWithThoughts(
        answer.content,
        shown: _thoughtsShown(chatId),
        chatId: chatId,
        model: answer.model,
        metadata: answer.metadata,
        streaming: answer.isStreaming && !over,
      );

  /// The same of what [turn]'s answer has [written] so far, made anew only once
  /// more is.
  String? _liveWords(String? written, _Turn turn) {
    // Those that came stay the turn's last ([_lastWords]).
    if (written == null) return null;
    final thoughts = turn.metadata?[kHermesThoughtsKey];
    if (written == turn.written && identical(thoughts, turn.liveThoughts)) {
      return turn.live;
    }
    turn
      ..written = written
      ..liveThoughts = thoughts;
    return turn.live = answerWithThoughts(
      written,
      shown: _thoughtsShown(turn.chatId),
      chatId: turn.chatId,
      model: turn.model,
      metadata: turn.metadata,
      streaming: true,
    );
  }

  /// What came of [turn]'s answer, now that no more does.
  String _lastWords(_Turn turn) => turn.written == null
      ? turn.text
      : answerWithThoughts(
          turn.written!,
          shown: _thoughtsShown(turn.chatId),
          chatId: turn.chatId,
          model: turn.model,
          metadata: turn.metadata,
        );
}

/// The metadata of a message with the name an answer's version was kept under.
Map<String, dynamic>? _keptName(String? modelName) =>
    modelName == null ? null : <String, dynamic>{'modelName': modelName};
