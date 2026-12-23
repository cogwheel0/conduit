part of 'turns_service.dart';

/// What a window was told of an answer's end, and what it was made from.
typedef _Told = ({_Ended end, Object from});

/// How a turn's own answer ends: with the turn, or, as the first column of a
/// comparison, by itself while the others are still being written. Whether it
/// is over, and how, is read from its message each time; only what the
/// windows were told last is kept ([_Turn.told]), so it is told once, and
/// again when its text or error has changed since.
extension _TurnColumns on TurnsService {
  /// Whether [turn]'s answer [id] is over, by its message as it is now
  /// ([answer]): asked here for every column, whoever asks. Nothing writes
  /// it, its send has settled, and no tool call of its is open; stopped here,
  /// it is over whatever its calls say. A single answer's open call ends its
  /// turn: answered, it goes on as a turn of its own.
  bool _isOver(_Turn turn, String id, ChatMessage answer) =>
      !answer.isStreaming &&
      // An Open WebUI answer is finished once the send that started it has
      // settled too; before that its placeholder can still be swapped for
      // the stored row while the request goes out.
      (turn.clientOwned || (turn.pending?.sendSettled ?? true)) &&
      (turn.companions.isEmpty ||
          turn.stopped ||
          turn.stoppedAnswers.contains(id) ||
          !_awaitsTool(answer));

  /// Whether a tool call of [answer] is open: to approve, or approved and
  /// running, by the statuses Open WebUI goes by (a stop leaves `rejected` or
  /// `incomplete`). Answered, the same message is written on, so it is not
  /// over, though nothing is being written.
  static bool _awaitsTool(ChatMessage answer) {
    final output = answer.output ?? const <Map<String, dynamic>>[];
    final results = {
      for (final item in output)
        if (item['type'] == 'function_call_output') item['call_id'],
    };
    return output.any(
      (item) =>
          item['type'] == 'function_call' &&
          const {
            'pending',
            'queued',
            'requires_approval',
          }.contains(item['status']) &&
          !results.contains(item['call_id'] ?? item['id']),
    );
  }

  /// Whether the answer [id] of [session]'s running turn waits for a tool,
  /// with nothing being written.
  bool _columnAwaitsTool(_ChatSession session, String id) {
    final turn = session.turn;
    if (turn == null || turn.finished || !turn.answers.contains(id)) {
      return false;
    }
    final answer = TurnsService._answerOf(session, turn, id);
    return answer != null && !answer.isStreaming && _awaitsTool(answer);
  }

  /// The first column is over while others run on: it says so as each of them
  /// will, and `turn.finished` still waits for the last.
  void _endOwnColumn(_ChatSession session, _Turn turn, ChatMessage answer) {
    if (turn.finished || turn.expiring) return;
    final before = turn.told;
    final told = _ownEnd(session, turn, answer);
    turn.told = told;
    if (!identical(told, before)) _tellOwnEnd(turn, told.end);
  }

  /// How [turn]'s own answer ends, by [answer] as it is now and [failure],
  /// its whole text parsed: what was told last, while that still holds.
  _Told _ownEnd(
    _ChatSession session,
    _Turn turn,
    ChatMessage? answer, {
    String? failure,
  }) {
    final told = turn.told;
    // Over by itself before the turn was: a stop or a loss is the others'.
    if (told != null && (answer == null || answer.isStreaming)) return told;
    final error = (told == null ? failure : null) ?? answer?.error?.content;
    final failed = error != null || answer?.error != null;
    final from = (
      answer?.content,
      error,
      failed,
      '${TurnsService._usageOf(answer?.usage)}',
      answer == null ? null : messageBlockInputsHash(answer),
    );
    if (told != null && told.from == from) return told;
    turn.blocksEpoch++;
    _blockParser.releaseStream(turn.streamId);
    if (answer != null) turn.text = answer.content;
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

  /// What the windows were told of the end of each of [turn]'s answers.
  Map<String, _Ended> _toldEnds(_Turn? turn) => turn == null
      ? const {}
      : {
          turn.messageId: ?turn.told?.end,
          for (final entry in turn.companions.entries)
            entry.key: ?entry.value.end,
        };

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

  void _tellOwnEnd(_Turn turn, _Ended ended) {
    final scope = turn.chatId;
    _events.emit(ConduitEventSpecs.turnBlocks, ended.blocks!, scope: scope);
    if (ended.failed case final payload?) {
      _events.emit(ConduitEventSpecs.turnFailed, payload, scope: scope);
    }
    if (ended.completed case final payload?) {
      _events.emit(ConduitEventSpecs.turnCompleted, payload, scope: scope);
    }
  }

  /// An answer's end, as it went out, to a window that subscribes later.
  void _emitEndTo(
    String sessionId,
    String chatId,
    bool Function(String event) wants,
    _Ended? end,
  ) {
    if (end?.completed case final completed?
        when wants(ConduitEvents.turnCompleted)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnCompleted,
        completed,
        scope: chatId,
      );
    }
    if (end?.failed case final failed? when wants(ConduitEvents.turnFailed)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnFailed,
        failed,
        scope: chatId,
      );
    }
  }
}
