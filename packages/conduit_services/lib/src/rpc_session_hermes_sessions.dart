part of 'rpc_session.dart';

/// `hermes.*` for the session list: reading it, each session's own
/// changes, and Mark All as Read.
extension _HermesSessionHandlers on RpcSession {
  /// The Hermes service, for a change to a session of [asked], what its row
  /// named: another gateway can have a session of the same id, which is not
  /// the one that was meant.
  HermesService _hermesOf(String? asked) =>
      _requireHermes()..connection.requireRow(asked);

  void _registerHermesSessions() {
    _on(ConduitMethodSpecs.hermesSessions, (_) => _requireHermes().sessions());
    _on(
      ConduitMethodSpecs.hermesRenameSession,
      (p) => _hermesOf(p.connection).rename(p),
    );
    _on(
      ConduitMethodSpecs.hermesDeleteSession,
      (p) {
        if (p.connection == null) {
          throw const RpcError(
            code: ConduitErrorCodes.invalidParams,
            debugMessage: 'a delete names its Hermes connection',
          );
        }
        return _hermesOf(p.connection).delete(p.id);
      },
    );
    _on(
      ConduitMethodSpecs.hermesForkSession,
      (p) => _hermesOf(p.connection).fork(p.id),
    );
    _on(
      ConduitMethodSpecs.hermesSessionsUpdate,
      (p) => _hermesOf(p.connection).update(p),
    );
    // The rooms first: kept here, they are read at once, before the
    // gateway is asked about each session. Both belong to the connection in
    // use when it is asked: a switch meanwhile stops it before any session
    // is asked.
    _on(
      ConduitMethodSpecs.hermesMarkAllRead,
      (_) => _requireHermes().markAllRead(
        first: (connection) async =>
            _hermesRooms?.markAllSeen(began: connection),
      ),
    );
    _on(
      ConduitMethodSpecs.hermesSessionsContinue,
      (p) => _requireHermes().continueChat(p),
    );
    _on(ConduitMethodSpecs.hermesHiddenList, (_) => _requireHermes().hidden());
    _on(
      ConduitMethodSpecs.hermesSessionsSearch,
      (p) => _requireHermes().search(p),
    );
  }
}
