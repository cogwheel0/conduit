part of 'rpc_session.dart';

/// `hermes.*` for the session list: reading it, each session's own
/// changes, and Mark All as Read.
extension _HermesSessionHandlers on RpcSession {
  void _registerHermesSessions() {
    _on(ConduitMethodSpecs.hermesSessions, (_) => _requireHermes().sessions());
    _on(
      ConduitMethodSpecs.hermesRenameSession,
      (p) => _requireHermes().rename(p),
    );
    _on(
      ConduitMethodSpecs.hermesDeleteSession,
      (p) => _requireHermes().delete(p.id),
    );
    _on(
      ConduitMethodSpecs.hermesForkSession,
      (p) => _requireHermes().fork(p.id),
    );
    _on(
      ConduitMethodSpecs.hermesSessionsUpdate,
      (p) => _requireHermes().update(p),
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
