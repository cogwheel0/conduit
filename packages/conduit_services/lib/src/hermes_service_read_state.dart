part of 'hermes_service.dart';

/// Marking sessions read or unread on the gateway: Mark as Read and Mark
/// as Unread ([HermesService.update]) and Mark All as Read.
extension HermesServiceReadState on HermesService {
  /// The session read in chat [chatId]: its own, or the one a temporary chat
  /// asks in.
  String? _sessionReadIn(String? chatId) => chatId == null
      ? null
      : hermesSessionOf(chatId) ?? sessionAskedIn?.call(chatId);

  /// Whether session [id] is read in a view. A temporary chat may have asked in
  /// it only since it is shown.
  bool _isOnScreen(String id) =>
      _shown.containsValue(id) ||
      _container
          .read(shownTemporaryChatsProvider)
          .values
          .any((chatId) => sessionAskedIn?.call(chatId) == id);

  /// Mark All as Read: each listed session with news (archived ones
  /// too) marked read on the gateway as Mark as Read marks one; one the
  /// gateway refuses keeps its mark and is counted, and the rest go on.
  /// Only the sessions listed: the gateway's one page. It belongs to the
  /// connection [began] names (the one in use when it is called, by
  /// default): another coming into use stops it before its next request,
  /// and what it marked stays marked. A notification that arrives while it
  /// runs stays, whichever session it is of; [first], what is marked before
  /// the sessions for that connection, is part of it.
  Future<HermesMarkedAllRead> markAllRead({
    String? began,
    Future<void> Function(String connection)? first,
  }) => HermesService._guard(() async {
    final key = began ?? connection.current;
    connection.stillCurrent(key);
    final shown = notificationsDeliveredNow(_container);
    await first?.call(key);
    // Counted from here: the rooms are the connection's, whichever account's
    // server is in use.
    final generation = _serverGeneration;
    final listed = await _listedFor(key, generation);
    // Unlisted archived sessions would go unasked, and the answer say
    // nothing was refused.
    if (listed.archivedFailed) {
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        retryable: true,
        debugMessage: 'the archived sessions could not be read',
      );
    }
    var notMarked = 0;
    for (final listedSession in [...listed.sessions, ...listed.archived]) {
      if (listedSession.unread != true) continue;
      final id = listedSession.id;
      connection.stillCurrent(key);
      try {
        await _changingRow(id, () async {
          final session = await _summary(id);
          _stillServer(generation);
          final marked = await _setUnread(session, false, shown: shown);
          _stillServer(generation);
          if (!_deleted.contains(id)) _known[id] = marked;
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
    HermesSessions after;
    try {
      after = await _listedFor(key, generation);
    } on Object {
      // The marks are made: answered as made, as a change to one
      // session is ([_sessionsAfterChange]).
      final last = connection.current == key && generation == _serverGeneration
          ? _lastListed()
          : null;
      if (last == null) rethrow;
      after = last;
    }
    return HermesMarkedAllRead(sessions: after, notMarked: notMarked);
  });

  /// The lists, read of the connection [key] names and the server
  /// [generation] counts, through its own client and no other: refused, with
  /// nothing more asked, once another is in use (where
  /// [HermesService.sessions] would read the new one's instead).
  Future<HermesSessions> _listedFor(String key, int generation) async {
    void still() {
      connection.stillCurrent(key);
      _stillServer(generation);
    }

    still();
    final api = _container.read(hermesApiServiceProvider);
    if (api == null) return const HermesSessions();
    final began = _listBegins();
    final showScheduled = _container
        .read(appSettingsProvider)
        .hermesShowScheduledSessions;
    final sessions = await hermesSessionsListedBy(
      api,
      showScheduled: showScheduled,
    );
    still();
    var archived = const <HermesSessionSummary>[];
    var archivedFailed = false;
    try {
      archived = await hermesArchivedSessionsListedBy(api);
    } on Object {
      archivedFailed = true;
    }
    still();
    return _listed((
      sessions: sessions,
      archived: archived,
      archivedFailed: archivedFailed,
    ), began);
  }

  /// Mark as Read or Mark as Unread of [session] on the gateway, as
  /// [update] makes it, or as one of several. [shown] is what the system
  /// showed as it was asked for ([HermesSessionsController.setUnread]).
  Future<HermesSessionSummary> _setUnread(
    HermesSessionSummary session,
    bool unread, {
    Future<List<DeliveredNotification>>? shown,
  }) async {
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
    if (unread && _isOnScreen(session.id)) {
      _unreadHere.add(session.id);
    } else if (!unread) {
      _unreadHere.remove(session.id);
    }
    try {
      // An automatic read still out lands first, or it would undo a
      // Mark as Unread made after it.
      await _reading[session.id];
      connection.stillCurrent(began);
      await controller.setUnread(session, unread, shown: shown);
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
