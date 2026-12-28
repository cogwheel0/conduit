part of 'turns_service.dart';

/// [TemporaryChatCannotGoOnException], as the windows are told.
const _cannotGoOn = RpcError(
  code: ConduitErrorCodes.unsupported,
  args: <String, String>{'reason': 'temporaryChatCannotGoOn'},
  debugMessage: 'the account may not have temporary chats',
);

/// A temporary chat a Direct or Apple model was asked in last, asked a model
/// of the account's next.
extension EarlierMessagesTurns on TurnsService {
  /// The session temporary chat [chatId] asks Hermes in ([hermesSessionAskedIn]).
  String? _hermesSessionAskedIn(String chatId) {
    final scope = _sessionOf(chatId)?.scope;
    final open = scope != null && !scope.isDisposed;
    return hermesSessionAskedIn(
      open ? scope.conversation : temporary.conversation(chatId),
      open ? scope.messages : temporary.transcript(chatId),
      _container.read(hermesConnectionIdentityInUseProvider),
    );
  }

  /// What a turn on [model] in [session] would take to the account's server
  /// unasked; null where there is nothing. Refuses it unless [agreement] is the
  /// person's yes to just that. It changes nothing.
  EarlierMessages? _agreedTo(
    _ChatSession session,
    Model model,
    String? agreement,
  ) {
    final scope = _actOn(session);
    final earlier = earlierMessagesNotSent(scope, model: model);
    if (earlier != null && !mayStartTemporaryChat(scope.read, model)) {
      throw _cannotGoOn;
    }
    if (earlier != null && earlier.agreement != agreement) {
      throw _notAgreed(earlier);
    }
    return earlier;
  }

  /// The yes to [earlier] (null where nothing was asked), for what starts next
  /// in [session] to hold: its own last step takes the chat
  /// ([takeAgreedEarlierMessages]), unless it was deleted by then or
  /// [requireWanted] throws. Settings on their way into the chat go along, as
  /// for Save Chat.
  Future<EarlierMessagesYes> _yesTo(
    EarlierMessages earlier,
    _ChatSession session, {
    void Function()? requireWanted,
  }) async {
    await Future.wait([...session.changes]);
    void require() {
      _refuseDeleted(earlier.chatId);
      requireWanted?.call();
    }

    require();
    return EarlierMessagesYes(earlier, requireWanted: require);
  }

  /// The temporary chat [from] goes on as [to]: everything the services keep
  /// under its id goes along, here and nowhere else.
  void _goesOnAs(_ChatSession? session, Conversation from, Conversation to) {
    if (!TemporaryChats.isUnstored(from)) return;
    temporary.goesOnAs(from.id, to.id);
    if (session != null && isTemporaryChat(to.id)) {
      temporary.replace(to.id, session.scope.messages, chat: to);
    }
    _directFiles?.goesOnAs(from.id, to.id);
    _removedDrafts.updateAll(
      (_, kept) => kept.chatId == from.id ? kept.inChat(to.id) : kept,
    );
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
      if (earlier.sendsDocuments) 'documentsSent': 'true',
      if (earlier.hermesKeeps) 'hermesKeeps': 'true',
      if (!earlier.goAlong) 'staysHere': 'true',
      if (_container.read(temporaryChatEnforcedProvider))
        'onlyTemporary': 'true',
    },
    debugMessage:
        'the chat\'s earlier messages have not been to where the turn goes',
  );
}
