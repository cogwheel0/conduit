part of 'chats_service.dart';

/// An archive of an Open WebUI chat, made on its server.
extension _ChatsServiceOnServer on ChatsService {
  /// Archives Open WebUI chat [id], or brings it back, which this daemon
  /// does not write to the chat's row, and notes it, under the chat's lock:
  /// a pull that read the server before then writes nothing over the chat.
  /// Noted even when the request fails, which may be after the server took
  /// it.
  ///
  /// It goes as the account that asked, by its auth session, through the
  /// client in use once the chat is free, and is noted in that account's
  /// database, which a lease keeps open through an account switch until it
  /// has. One that another account replaced while the chat was busy is
  /// refused.
  Future<void> _archiveOnServer(String id, bool archived) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    _refuseSignedOut();
    DatabaseLifetimeLease? lease;
    try {
      if (_container.read(apiServiceProvider) == null) {
        id = await untilOpenWebUiClientBack(_container, session, id);
      }
      final database = _container.read(appDatabaseProvider);
      if (database != null) {
        lease = _container
            .read(databaseManagerProvider)
            .tryAcquireLease(database);
      }
      await _container
          .read(chatLocksProvider)
          .runExclusive(
            id,
            () => sendInOpenWebUiSession(_container, session, (api) async {
              try {
                await api.archiveConversation(id, archived);
              } finally {
                database?.chatsDao.noteEnvelopeChanged(id);
              }
            }),
          );
    } on OpenWebUiAccountChangedException {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed before the chat was archived',
      );
    } finally {
      await lease?.release();
    }
  }
}
