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

  /// Whether [answer] ends before [turn] does. The first column with a tool
  /// call in it ends with the turn: one that waits for the user, or was just
  /// answered, is written on by the server though it does not look so.
  bool _endsAlone(_Turn turn, ChatMessage answer) =>
      _isOver(turn, answer) &&
      (answer.id != turn.messageId ||
          !(answer.output ?? const []).any(
            (item) => item['type'] == 'function_call',
          ));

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
  );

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

  /// An answer's last blocks and its end, as they went out, to a window that
  /// subscribes later.
  void _emitEndTo(
    String sessionId,
    String chatId,
    bool Function(String event) wants,
    _Ended end,
  ) {
    if (end.blocks case final blocks? when wants(ConduitEvents.turnBlocks)) {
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
}
