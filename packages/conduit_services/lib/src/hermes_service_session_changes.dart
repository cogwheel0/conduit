part of 'hermes_service.dart';

/// What a list read must not undo, taken as it begins: each session's count
/// of changes made here, the sessions shown again so far and the count of
/// shows then, the sessions archived, and the count of deletes.
typedef _ListBegan = ({
  Map<String, int> changes,
  Map<String, int> shownAgain,
  int shows,
  Set<String> archived,
  int deletes,
});

/// What a change to a session the gateway made answers with
/// ([HermesService.update], [HermesService.rename], [HermesService.delete],
/// [HermesService.fork] and Mark All as Read).
extension HermesServiceSessionChanges on HermesService {
  /// [_serverGeneration], with a change of connection that nobody has read
  /// yet counted: a row never names a connection it was not read from.
  int get _generationNow {
    connection.current;
    return _serverGeneration;
  }

  Future<HermesSessions> rename(HermesRename request) => HermesService._guard(
    () => _changingRow(request.id, () => _rename(request)),
  );

  Future<HermesSessions> _rename(HermesRename request) async {
    final generation = _serverGeneration;
    final title = hermesSessionRename(request.title);
    if (title == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a session needs a title',
      );
    }
    final deletes = _deletes;
    await _sessions().rename(request.id, title);
    _stillServer(generation);
    // A session opened past the list keeps its row here.
    if (_known[request.id] case final known?
        when !_deletedSince(request.id, deletes)) {
      _known[request.id] = known.copyWith(title: title);
      _rowChanged(request.id);
    }
    _announce();
    return _sessionsAfterChange(generation);
  }

  /// The sessions hidden from every list, newest first: Hidden Chats.
  Future<HermesSessions> hidden() => HermesService._guard(() async {
    if (_container.read(hermesApiServiceProvider) == null) {
      return const HermesSessions();
    }
    final generation = _generationNow;
    final deletes = _deletes;
    _container.invalidate(hermesHiddenSessionsProvider);
    final hidden = await readFirstAnswer(
      _container,
      hermesHiddenSessionsProvider,
    );
    if (generation != _generationNow) _stillServer(generation);
    return HermesSessions(
      sessions: <HermesSessionDto>[
        for (final session in hidden)
          if (!_deleted.contains(session.id) &&
              !_deletedSince(session.id, deletes))
            _sessionDto(_known[session.id] = session.copyWith(hidden: true)),
      ],
    );
  });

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
      final last = generation == _generationNow ? _lastListed() : null;
      if (last == null) rethrow;
      DebugLogger.warning(
        'list-after-change-failed',
        scope: 'hermes/sessions',
        data: {'errorType': error.runtimeType.toString()},
      );
      return last;
    }
  }

  /// The last list read's rows ([_onPage]) and the sessions shown again
  /// since, each row as [_known] has it now: a session deleted or hidden
  /// since is gone, and one archived or brought back is in its new list.
  /// One still in the list the gateway gave it in keeps its place there
  /// (hidden and shown again, too); any other goes where the gateway puts
  /// it, by when it was last active. Null when no list was read from the
  /// connection in use.
  HermesSessions? _lastListed() {
    final archivedFailed = _archivedFailed;
    if (archivedFailed == null) return null;
    final rows = [
      for (final id in {..._onPage.keys, ..._shownAgain.keys})
        // An opened one is listed by [_view] itself.
        if (!_opened.contains(id))
          if (_known[id] case final session? when !session.hidden) session,
    ];
    List<HermesSessionSummary> section(bool archived) {
      final listed = [
        for (final session in rows)
          if (session.archived == archived && _onPage[session.id] == archived)
            session,
      ];
      for (final session in rows) {
        if (session.archived != archived || _onPage[session.id] == archived) {
          continue;
        }
        listed.insert(
          _placeOf(listed.map((r) => r.updatedAt), session.updatedAt),
          session,
        );
      }
      return listed;
    }

    return _view(section(false), section(true), archivedFailed: archivedFailed);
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

  _ListBegan _listBegins() => (
    changes: Map.of(_rowChanges),
    shownAgain: Map.of(_shownAgain),
    shows: _shownAgainCount,
    archived: {
      for (final MapEntry(:key, :value) in _known.entries)
        if (value.archived) key,
    },
    deletes: _deletes,
  );

  /// The windows' lists from [read], the connection in use's: its rows,
  /// and the sessions opened past its page ([_opened]) as [_known] has
  /// them now, through the same filter. A session a change here landed on
  /// since the read [began] keeps the row the change left, listed once, and
  /// one deleted here since is not listed: what was read may be older.
  HermesSessions _listed(
    ({
      List<HermesSessionSummary> sessions,
      List<HermesSessionSummary> archived,
      bool archivedFailed,
    })
    read,
    _ListBegan began,
  ) {
    final (:sessions, :archived, :archivedFailed) = read;
    _archivedFailed = archivedFailed;
    _shownAgain.removeWhere((id, shown) => began.shownAgain[id] == shown);
    _onPage.clear();
    final active = <HermesSessionSummary>[];
    final archivedRows = <HermesSessionSummary>[];
    // Read one after the other, both pages can hold a session changed in
    // between: its own row stands for both.
    final kept = <String>{};
    for (final (rows, inArchived) in [(sessions, false), (archived, true)]) {
      for (final session in rows) {
        if (!_isBack(session.id, began.deletes)) continue;
        _onPage[session.id] = inArchived;
        // In the gateway's page now: listed as any other.
        _opened.remove(session.id);
        final known = _known[session.id];
        if (known != null &&
            (_rowChanges[session.id] ?? 0) !=
                (began.changes[session.id] ?? 0)) {
          if (kept.add(session.id) && !known.hidden) {
            (known.archived ? archivedRows : active).add(known);
          }
          _onPage[session.id] = known.archived;
          continue;
        }
        _known[session.id] = session;
        (inArchived ? archivedRows : active).add(session);
      }
    }
    // Neither page holds one brought back from the archive in between (the
    // conversations were read before, the archived after), nor one shown
    // again since the read began, whose own read may have come first.
    for (final id in {
      ...began.archived,
      for (final MapEntry(:key, :value) in _lastShown.entries)
        if (value > began.shows) key,
    }) {
      final known = _known[id];
      if (known == null ||
          // Still archived: the archived page, read after, has it.
          (known.archived && (_lastShown[id] ?? 0) <= began.shows) ||
          known.hidden ||
          _onPage.containsKey(id) ||
          _opened.contains(id) ||
          _deleted.contains(id) ||
          (_rowChanges[id] ?? 0) == (began.changes[id] ?? 0)) {
        continue;
      }
      _onPage[id] = null;
      // In its place: the gateway lists the most recent first.
      final rows = known.archived ? archivedRows : active;
      rows.insert(
        _placeOf(rows.map((r) => r.updatedAt), known.updatedAt),
        known,
      );
    }
    // Gone (deleted, or never this connection's): no longer listed.
    _opened.removeWhere((id) => !_known.containsKey(id));
    return _view(active, archivedRows, archivedFailed: archivedFailed);
  }

  /// Where a row last active [at] goes among rows last active [times],
  /// newest first: before the first older one (one with no time is older).
  static int _placeOf(Iterable<DateTime?> times, DateTime? at) {
    if (at == null) return times.length;
    final i = times.toList().indexWhere((t) => t == null || t.isBefore(at));
    return i < 0 ? times.length : i;
  }
}
