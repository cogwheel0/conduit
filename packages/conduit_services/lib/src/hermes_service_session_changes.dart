part of 'hermes_service.dart';

/// What a change to a session the gateway made answers with
/// ([HermesService.update], [HermesService.rename], [HermesService.delete],
/// [HermesService.fork] and Mark All as Read).
extension HermesServiceSessionChanges on HermesService {
  /// The lists to answer a change the gateway made with: read again, or,
  /// when that read fails, the last lists read with every change made here
  /// since. The change is answered as made, as asked again a rename or a
  /// pin would be made twice and a delete refused; the windows' own list
  /// read, which the change's announcement asks for, says the read failed.
  /// The windows take the answer as their whole list, so with no list read
  /// yet there is none to answer with, and the read's failure stands.
  Future<HermesSessions> _sessionsAfterChange(int generation) async {
    try {
      return await sessions();
    } on Object catch (error) {
      // Another connection's lists are never answered with this one's.
      final last = generation == _serverGeneration ? _lastListed() : null;
      if (last == null) rethrow;
      DebugLogger.warning(
        'list-after-change-failed',
        scope: 'hermes/sessions',
        data: {'errorType': error.runtimeType.toString()},
      );
      return last;
    }
  }

  /// The gateway's last page ([_onPage]) and the sessions shown again
  /// since, each row as [_known] has it now: a session deleted or hidden
  /// since is gone, and one archived or brought back is in its new list.
  /// The page is kept as read, so a session hidden and shown again keeps
  /// its place. Null when no list was read from the connection in use.
  HermesSessions? _lastListed() {
    final archivedFailed = _archivedFailed;
    if (archivedFailed == null) return null;
    final rows = [
      for (final id in {..._onPage, ..._shownAgain.keys})
        // An opened one is listed by [_view] itself.
        if (!_opened.contains(id))
          if (_known[id] case final session? when !session.hidden) session,
    ];
    return _view(
      [
        for (final session in rows)
          if (!session.archived) session,
      ],
      [
        for (final session in rows)
          if (session.archived) session,
      ],
      archivedFailed: archivedFailed,
    );
  }

  /// Session [changed]'s row as [_known] has it now (another change may
  /// have landed while [request] was out), with the flags [request] changed
  /// as [changed] has them.
  HermesSessionSummary _keptChange(
    HermesSessionUpdate request,
    HermesSessionSummary changed,
  ) {
    final unpinned = request.hidden == true || request.archived == true;
    return (_known[changed.id] ?? changed).copyWith(
      hidden: request.hidden == null ? null : changed.hidden,
      archived: request.archived == null ? null : changed.archived,
      pinned: request.pinned == null && !unpinned ? null : changed.pinned,
      unread: request.unread == null ? null : changed.unread,
    );
  }
}
