part of 'turns_service.dart';

/// How a turn's own answer ends: with the turn, or, as the first column of a
/// comparison, by itself while the others are still being written.
extension _TurnColumns on TurnsService {
  /// The first column ended, others run on: it says so as each of them will,
  /// and `turn.finished` still waits for the last.
  void _endOwnColumn(_ChatSession session, _Turn turn, ChatMessage answer) {
    if (turn.ownEnd != null || turn.finished || turn.expiring) return;
    _tellOwnEnd(turn, _ownEndOf(session, turn, answer));
  }

  /// How [turn]'s own answer ended, its whole text parsed: as it was told,
  /// or taken now from [answer] and [failure].
  _Ended _ownEndOf(
    _ChatSession session,
    _Turn turn,
    ChatMessage? answer, {
    String? failure,
  }) {
    if (turn.ownEnd case final ended?) return ended;
    turn.blocksEpoch++;
    _blockParser.releaseStream(turn.streamId);
    if (answer != null) turn.text = answer.content;
    if (answer != null && !answer.isStreaming) turn.settled.add(answer.id);
    // The whole answer, parsed reusing the worker's closed prefix.
    final blocks = _blocksSync(session, turn, finished: true);
    final error = failure ?? answer?.error?.content;
    return turn.ownEnd = error != null || answer?.error != null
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
    TurnCompleted? completed,
    TurnFailed? failed,
  ) {
    if (completed != null && wants(ConduitEvents.turnCompleted)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnCompleted,
        completed,
        scope: chatId,
      );
    }
    if (failed != null && wants(ConduitEvents.turnFailed)) {
      _events.emitTo(
        sessionId,
        ConduitEventSpecs.turnFailed,
        failed,
        scope: chatId,
      );
    }
  }
}
