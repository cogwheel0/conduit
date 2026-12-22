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

  /// Makes [change], a pin or archive of Open WebUI chat [id], and notes it,
  /// under the chat's lock: a pull that read the server before then writes
  /// nothing over the chat. Noted even when the request fails, which may be
  /// after the server took it.
  ///
  /// It goes as the account that asked, by its auth session, through the
  /// client in use once the chat is free: one that another account replaced
  /// while the chat was busy is refused. [taken] then writes, still under
  /// the lock, what the server took to that account's database, which a
  /// lease keeps open through an account switch until it has.
  ///
  /// Gives the id the chat went by, its server's by now perhaps. [before]
  /// ends the log line of one refused.
  Future<String> _onServer(
    String id,
    String before,
    Future<void> Function(ApiService api, String id) change, {
    Future<void> Function(AppDatabase database, String id)? taken,
  }) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    _refuseSignedOut();
    DatabaseLifetimeLease? lease;
    try {
      return await _asSession(before, () async {
        final chatId = _container.read(apiServiceProvider) == null
            ? await untilOpenWebUiClientBack(_container, session, id)
            : id;
        final database = _container.read(appDatabaseProvider);
        if (database != null) {
          lease = _container
              .read(databaseManagerProvider)
              .tryAcquireLease(database);
        }
        Future<void> send(ApiService api) async {
          try {
            await change(api, chatId);
            if (database != null) await taken?.call(database, chatId);
          } finally {
            database?.chatsDao.noteEnvelopeChanged(chatId);
          }
        }

        await _container
            .read(chatLocksProvider)
            .runExclusive(
              chatId,
              () => sendInOpenWebUiSession(_container, session, send),
            );
        return chatId;
      });
    } finally {
      await lease?.release();
    }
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
