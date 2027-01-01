part of 'turns_service.dart';

/// Words for an answer of Hermes's that is being written ([TurnsService.steer]).
extension _TurnSteer on TurnsService {
  Future<SteerResult> _steerWithWords(SteerTurn request) async {
    // Hermes reads no Open WebUI markup: `mentions` stay the names typed.
    final text = request.text.trim();
    if (text.isEmpty) return const SteerResult(accepted: false);
    // Not taken: the window gives the words back.
    final sessionId = hermesSessionOf(request.chatId);
    if (sessionId != null &&
        (_hermes?.connection.isElsewhere(sessionId) ?? false)) {
      return const SteerResult(accepted: false);
    }
    if (_hermes case final hermes? when sessionId != null) {
      return sendHermesWords(
        HermesConnectionThen(_container, hermes.connection),
        keepsWords?.call(request.chatId, text, request.mentions),
        () => _steer(request, text),
        took: (result) => result.accepted,
      );
    }
    return _steer(request, text);
  }

  Future<SteerResult> _steer(SteerTurn request, String text) async {
    final account = AccountScope.capture(_container);
    final session = await _sessionFor(request.chatId, account: account);
    try {
      account.require('the words were handed to the running answer');
      // Taken is what Hermes took, also where the connection is left by its answer.
      var taken = false;
      await _actOn(session)
          .read(hermesBusyTurnControllerProvider)
          .submit(
            action: request.redirect
                ? HermesBusyTurnAction.redirect
                : request.steer
                ? HermesBusyTurnAction.steer
                : HermesBusyTurnAction.sendNext,
            text: text,
            // A question can be on its way with no answer's place yet.
            localStreaming: session.scope.isStreaming || session.claims > 0,
            onTaken: () => taken = true,
          );
      return SteerResult(accepted: taken);
    } on HermesSteerUncertain {
      return const SteerResult(accepted: false, uncertain: true);
    } finally {
      _release(session);
    }
  }
}
