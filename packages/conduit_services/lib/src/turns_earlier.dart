part of 'turns_service.dart';

/// A temporary chat a Direct or Apple model was asked in last, asked a model
/// of the account's next.
extension EarlierMessagesTurns on TurnsService {
  /// Before a turn on [model] in [session] writes anything: refuses one that
  /// would take what was said before to the account's server, unless
  /// [agreement] is the person's yes to just that. After a yes the chat goes on
  /// as the account's ([takeEarlierMessagesToAccount]); the new chat's id, or
  /// null where there was nothing to ask.
  Future<String?> _agreedToEarlier(
    _ChatSession session,
    Model model,
    String? agreement,
  ) async {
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
      to = await takeEarlierMessagesToAccount(scope, earlier, model: model);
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
    // What still comes for the old chat finds it gone.
    temporary.delete(from);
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

  static const _chatChanged = RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'changed'},
    debugMessage: 'the chat or its account changed: nothing was sent',
  );
}
