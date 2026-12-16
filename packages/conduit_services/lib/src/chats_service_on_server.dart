part of 'chats_service.dart';

/// A pin or archive of an Open WebUI chat, made on its server.
extension _ChatsServiceOnServer on ChatsService {
  /// Makes [change], a pin or archive of Open WebUI chat [id] that this
  /// daemon does not write to the chat's row, and notes it, under the
  /// chat's lock: a pull that read the server before then writes nothing
  /// over the chat. Noted even when the request fails, which may be after
  /// the server took it.
  ///
  /// It goes as the account that asked, to its server and its database: one
  /// that another account replaced while the chat was busy is refused.
  /// [taken] then writes, still under the lock, what the server took to
  /// that database, which a lease keeps open through an account switch
  /// until it has.
  Future<void> _onServer(
    String id,
    Future<void> Function(ApiService api) change, {
    Future<void> Function(AppDatabase database)? taken,
  }) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _api;
    final database = _container.read(appDatabaseProvider);
    final lease = database == null
        ? null
        : _container.read(databaseManagerProvider).tryAcquireLease(database);
    try {
      await _container.read(chatLocksProvider).runExclusive(id, () async {
        if (!identical(
          session,
          _container.read(openWebUiAuthSessionEpochProvider),
        )) {
          throw const RpcError(
            code: ConduitErrorCodes.sessionExpired,
            debugMessage: 'the account changed',
          );
        }
        try {
          await change(api);
          if (database != null) await taken?.call(database);
        } finally {
          database?.chatsDao.noteEnvelopeChanged(id);
        }
      });
    } finally {
      await lease?.release();
    }
  }
}
