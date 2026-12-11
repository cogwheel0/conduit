part of 'hermes_service.dart';

/// Marking sessions read or unread on the gateway: Mark as Read and Mark
/// as Unread ([HermesService.update]) and Mark All as Read.
extension HermesServiceReadState on HermesService {
  /// Mark All as Read: each listed session with news (archived ones
  /// too) marked read on the gateway as Mark as Read marks one; one the
  /// gateway refuses keeps its mark and is counted, and the rest go on.
  /// Only the sessions listed: the gateway's one page. It belongs to the
  /// connection [began] names (the one in use when it is called, by
  /// default): another coming into use stops it before its next request,
  /// and what it marked stays marked.
  Future<HermesMarkedAllRead> markAllRead({String? began}) =>
      HermesService._guard(() async {
        final key = began ?? connection.current;
        connection.stillCurrent(key);
        final generation = _serverGeneration;
        final listed = await sessions();
        connection.stillCurrent(key);
        var notMarked = 0;
        for (final listedSession in [...listed.sessions, ...listed.archived]) {
          if (listedSession.unread != true) continue;
          final id = listedSession.id;
          connection.stillCurrent(key);
          try {
            await _changingRow(id, () async {
              final session = await _summary(id);
              _stillServer(generation);
              _known[id] = await _setUnread(session, false);
              _stillServer(generation);
            });
          } on Object catch (error) {
            connection.stillCurrent(key);
            _stillServer(generation);
            notMarked++;
            DebugLogger.warning(
              'mark-all-read-refused',
              scope: 'daemon/hermes',
              data: {'error': error.runtimeType.toString()},
            );
          }
        }
        _announce();
        final after = await sessions();
        connection.stillCurrent(key);
        _stillServer(generation);
        return HermesMarkedAllRead(sessions: after, notMarked: notMarked);
      });

  /// Mark as Read or Mark as Unread of [session] on the gateway, as
  /// [update] makes it.
  Future<HermesSessionSummary> _setUnread(
    HermesSessionSummary session,
    bool unread,
  ) async {
    final controller = _sessions();
    if (session.unread == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this Hermes server keeps no read state',
      );
    }
    // Asked of the connection in use now: after each wait, another
    // connection's gateway is never written to, nor its list filled.
    final began = connection.current;
    // A mark made on screen holds until the session is shown again;
    // a refused one puts back what was there.
    final markedBefore = _unreadHere.contains(session.id);
    if (unread && _shown.containsValue(session.id)) {
      _unreadHere.add(session.id);
    } else if (!unread) {
      _unreadHere.remove(session.id);
    }
    try {
      // An automatic read still out lands first, or it would undo a
      // Mark as Unread made after it.
      await _reading[session.id];
      connection.stillCurrent(began);
      await controller.setUnread(session, unread);
      connection.stillCurrent(began);
    } on Object {
      if (connection.current == began) {
        if (markedBefore) {
          _unreadHere.add(session.id);
        } else {
          _unreadHere.remove(session.id);
        }
      }
      rethrow;
    }
    return session.copyWith(unread: unread);
  }
}
