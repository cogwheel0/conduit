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

  /// The gateway's last page ([_onPage]) with each row as [_known] has it
  /// now: a session deleted or hidden since is gone, and one archived or
  /// brought back is in its new list. Null when no list was read from the
  /// connection in use.
  HermesSessions? _lastListed() {
    final archivedFailed = _archivedFailed;
    if (archivedFailed == null) return null;
    final rows = [
      for (final id in _onPage)
        if (_known[id] case final session? when !session.hidden) session,
    ];
    return _listed((
      sessions: [
        for (final session in rows)
          if (!session.archived) session,
      ],
      archived: [
        for (final session in rows)
          if (session.archived) session,
      ],
      archivedFailed: archivedFailed,
    ));
  }
}
