part of 'turns_service.dart';

/// A temporary chat a Direct or Apple model was asked in last, asked a model
/// of the account's next.
extension EarlierMessagesTurns on TurnsService {
  /// Before a turn on [model] in [session] writes anything: refuses one that
  /// would take what was said before to the account's server, unless
  /// [agreement] is the person's yes to just that. After a yes the chat goes on
  /// as the account's ([takeEarlierMessagesToAccount]); the new chat's id, or
  /// null where there was nothing to ask. A chat deleted while this waits is not
  /// taken along, nor one whose call ended ([isWanted]).
  Future<String?> _agreedToEarlier(
    _ChatSession session,
    Model model,
    String? agreement, {
    bool Function()? isWanted,
  }) async {
    final scope = _actOn(session);
    var earlier = earlierMessagesNotSent(scope, model: model);
    if (earlier == null) return null;
    if (agreement == null) throw _notAgreed(earlier);
    // Settings on their way into the chat go along, as for Save Chat.
    await Future.wait([...session.changes]);
    final from = earlier.chatId;
    _refuseDeleted(from);
    earlier = earlierMessagesNotSent(scope, model: model);
    if (earlier == null || earlier.agreement != agreement) {
      throw earlier == null ? _chatChanged : _notAgreed(earlier);
    }
    final String to;
    try {
      to = await takeEarlierMessagesToAccount(
        scope,
        earlier,
        model: model,
        requireWanted: () {
          _refuseDeleted(from);
          if (isWanted?.call() == false) throw _callEnded;
        },
      );
    } on EarlierMessagesNotSent catch (error) {
      throw _notAgreed(error.earlier);
    } on ChatBackendNotReadyException catch (error) {
      throw backendRefusal(error.reason, model: model.id);
    } on TemporaryChatNeedsConnectionException {
      throw const RpcError(
        code: ConduitErrorCodes.offline,
        debugMessage: 'a temporary chat needs a live connection to its server',
      );
    } on ChatSendNotSent {
      throw _chatChanged;
    }
    // Deleted since it was taken along, before this could say where to.
    if (temporary.isDeleted(from)) {
      temporary.delete(to);
      throw TurnsService._gone(from);
    }
    // What still comes for the old chat finds it gone.
    temporary.goesOnAs(from, to);
    if (!session.root) {
      temporary.replace(
        to,
        session.scope.messages,
        chat: session.scope.conversation,
      );
    }
    return to;
  }

  RpcError _notAgreed(EarlierMessages earlier) => RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{
      'reason': 'earlierMessagesNotSent',
      'agreement': earlier.agreement,
      'server': earlier.server,
      'serverHost': ?earlier.serverHost,
      'model': earlier.model,
      if (earlier.hasDocuments) 'documents': 'true',
      if (_container.read(temporaryChatEnforcedProvider))
        'onlyTemporary': 'true',
    },
    debugMessage:
        'the chat\'s earlier messages have not been to the account\'s server',
  );

  static const _callEnded = RpcError(
    code: ConduitErrorCodes.cancelled,
    debugMessage: 'the call ended before it took the chat',
  );

  static const _chatChanged = RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'changed'},
    debugMessage: 'the chat or its account changed: nothing was sent',
  );
}
