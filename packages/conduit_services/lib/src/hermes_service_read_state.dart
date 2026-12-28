part of 'hermes_service.dart';

/// Marking sessions read or unread on the gateway: Mark as Read and Mark
/// as Unread ([HermesService.update]) and Mark All as Read.
extension HermesServiceReadState on HermesService {
  /// [chatId] is what view [view] shows now (null: no chat, or not a
  /// Hermes one). A session coming on screen is read, as Hermes Desktop
  /// reads a session it opens, and while on screen it stays read: a turn
  /// that lands in it is read too.
  void setShown(String view, String? chatId) {
    final own = chatId == null ? null : hermesSessionOf(chatId);
    final shown = own ?? (isTemporaryChat(chatId) ? chatId : null);
    if (_shown[view] == shown) return;
    if (shown == null) {
      _shown.remove(view);
      return;
    }
    _shown[view] = shown;
    final sessionId = own ?? sessionAskedIn?.call(shown);
    if (sessionId == null) return;
    // Shown again: a mark of unread made while it was on screen is spent.
    _marks.shownAgain([sessionId]);
    final known = _known[sessionId];
    if (known != null && _onPage.containsKey(sessionId)) {
      _readOnScreen(known);
    } else if (!connection.isElsewhere(sessionId)) {
      // Not on the gateway's page (never listed, kept past it, or pushed
      // off it since), where no list read refreshes it: its row is read
      // from the gateway now, and it is listed from then on.
      final reading = _adoptOpened(sessionId);
      _adopting[sessionId] = reading;
      unawaited(
        reading.whenComplete(() {
          if (identical(_adopting[sessionId], reading)) {
            _adopting.remove(sessionId);
          }
        }),
      );
    }
  }

  /// Whether session [id] is read in a view. A temporary chat may have asked in
  /// it only since it is shown.
  bool _isOnScreen(String id) => _shown.values.any(
    (shown) => shown == id || sessionAskedIn?.call(shown) == id,
  );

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
    final marks = _marks;
    final asOf = marks.now;
    await first?.call(key);
    // A mark still on its way is older than this.
    await marks.settled();
    connection.stillCurrent(key);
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
          final deletes = _deletes;
          final session = await _summary(id);
          _stillServer(generation);
          final marked = await _setUnread(
            session,
            false,
            shown: shown,
            asOf: asOf,
          );
          _stillServer(generation);
          if (!_deleted.contains(id) && !_deletedSince(id, deletes)) {
            _known[id] = marked;
          }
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
    _container
      ..invalidate(hermesArchivedSessionsProvider)
      ..invalidate(hermesHiddenSessionsProvider);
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
  /// showed as it was asked for, and [asOf] when that was for several
  /// ([HermesSessionsController.setUnread]): one marked by itself since stays
  /// as it is.
  Future<HermesSessionSummary> _setUnread(
    HermesSessionSummary session,
    bool unread, {
    Future<List<DeliveredNotification>>? shown,
    int? asOf,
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
    final bool marked;
    try {
      marked = await controller.setUnread(
        session,
        unread,
        shown: shown,
        asOf: asOf,
      );
    } finally {
      connection.stillCurrent(began);
    }
    return marked ? session.copyWith(unread: unread) : session;
  }
}
