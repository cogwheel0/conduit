part of 'chats_service.dart';

/// Changes of an Open WebUI chat made on its server.
extension _ChatsServiceOnServer on ChatsService {
  /// Refuses while signed out. An account that is only without a client goes
  /// on: the core waits for that one, or says there is no connection.
  void _refuseSignedOut() {
    if (openWebUiAccountGone(_container)) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in before changing a conversation',
      );
    }
  }

  /// The account's client, for a request that does not wait for one.
  ApiService get _api {
    _refuseSignedOut();
    return _container.read(apiServiceProvider) ??
        (throw const RpcError(
          code: ConduitErrorCodes.connectionFailed,
          debugMessage: 'the account has no connection',
        ));
  }

  /// The account in charge as a request comes in that reads its folders
  /// first. They are away with its client, so it waits for one on its way:
  /// the server's address is that one's then. [before] ends the log line of
  /// one refused.
  Future<AccountScope> _connectedAccount(String before) async {
    if (_container.read(apiServiceProvider) == null) {
      _refuseSignedOut();
      final session = _container.read(openWebUiAuthSessionEpochProvider);
      await _asSession(before, () async {
        await sendInOpenWebUiSession(_container, session, (_) async {});
      });
      if (!identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      )) {
        await _asSession(
          before,
          () => throw const OpenWebUiAccountChangedException(),
        );
      }
    }
    return AccountScope.capture(_container);
  }

  /// [changeOpenWebUiChatOnServer], with its refusals as the windows read
  /// them. [before] ends the log line of one refused.
  Future<({String id, T answer})> _onServer<T>(
    String id,
    String before,
    Future<T> Function(ApiService api, String id) change, {
    Future<void> Function(AppDatabase database, String id)? taken,
  }) async {
    _refuseSignedOut();
    return _asSession(
      before,
      () => changeOpenWebUiChatOnServer(_container, id, change, taken: taken),
    );
  }

  /// Makes [change] to the tags of Open WebUI chat [id], which answers with
  /// the chat's tags after it.
  Future<TagList> _changeTags(
    String id,
    Future<List<Map<String, dynamic>>> Function(ApiService api, String id)
    change,
  ) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final sent = await _onServer(id, 'the tags were changed', change);
    await _afterEnvelopeChange(sent.id, madeIn: session);
    return TagList(tags: ChatsService._tagsFrom(sent.answer));
  }

  /// Runs [change], which goes by the session that asked for it, and refuses
  /// as the windows tell the two apart: another account is in charge, whose
  /// it is not to hear of, or this one has no connection. [before] ends the
  /// log line.
  Future<T> _asSession<T>(String before, Future<T> Function() change) async {
    try {
      return await change();
    } on OpenWebUiAccountChangedException {
      throw RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: const <String, String>{'reason': 'account'},
        debugMessage: 'the account changed before $before',
      );
    } on OpenWebUiNotConnectedException {
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the account had no connection before $before',
      );
    }
  }
}
