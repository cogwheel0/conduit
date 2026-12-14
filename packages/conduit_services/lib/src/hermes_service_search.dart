part of 'hermes_service.dart';

/// Searching a connection's sessions: the Desktop Gateway's full-text
/// search, or the listed sessions' titles where it has none.
extension HermesServiceSearch on HermesService {
  /// The Desktop Gateway's full-text search of its sessions. Not offered
  /// (`offered` false) without one, or when its gateway has no search; an
  /// answer from a connection no longer in use is dropped.
  ///
  /// Asked to [HermesSessionSearch.matchTitles], a connection that cannot
  /// search answers as the phone's list does: the listed sessions whose
  /// titles match, and why.
  Future<HermesSessionSearchResults> search(HermesSessionSearch request) =>
      HermesService._guard(() async {
        final service = _container.read(hermesApiServiceProvider);
        if (service is! HermesDesktopApiService) {
          return request.matchTitles && service != null
              ? _titleMatches(
                  service,
                  request.query,
                  HermesSearchTitlesOnly.noServerSearch,
                )
              : const HermesSessionSearchResults();
        }
        final generation = _serverGeneration;
        final List<HermesSessionSearchHit> hits;
        try {
          hits = await service.searchSessions(
            request.query,
            limit: request.limit,
          );
        } on HermesSessionSearchUnavailable {
          return request.matchTitles
              ? _titleMatches(
                  service,
                  request.query,
                  HermesSearchTitlesOnly.noServerSearch,
                )
              : const HermesSessionSearchResults();
        } on Object {
          if (!request.matchTitles) rethrow;
          return _titleMatches(
            service,
            request.query,
            HermesSearchTitlesOnly.unreachable,
          );
        }
        if (generation != _serverGeneration ||
            !identical(_container.read(hermesApiServiceProvider), service)) {
          return const HermesSessionSearchResults();
        }
        // The phone's list leaves out what this device hid, which Hermes's
        // search still finds.
        final hiddenHere = request.matchTitles
            ? hermesSessionsHiddenHere(service)
            : const <String>{};
        return HermesSessionSearchResults(
          offered: true,
          hits: [
            for (final hit in hits)
              if (!hiddenHere.contains(hit.sessionId))
                HermesSessionSearchHitDto(
                  sessionId: hit.sessionId,
                  chatId: hermesChatId(hit.sessionId),
                  title: hit.title,
                  snippet: hit.snippet,
                  updatedAtMs: hit.updatedAt?.millisecondsSinceEpoch,
                  archived: hit.archived,
                ),
          ],
        );
      });

  /// The listed sessions of [service]'s connection whose titles hold
  /// [query] ([hermesSessionTitleMatches]), as hits; none once another
  /// connection is in use.
  Future<HermesSessionSearchResults> _titleMatches(
    HermesBackendService service,
    String query,
    HermesSearchTitlesOnly why,
  ) async {
    final generation = _serverGeneration;
    final listed = <HermesSessionSummary>[];
    for (final (future, held) in [
      (
        hermesSessionsProvider.future,
        () => _container.read(hermesSessionsProvider).value,
      ),
      (
        hermesArchivedSessionsProvider.future,
        () => _container.read(hermesArchivedSessionsProvider).value,
      ),
    ]) {
      try {
        listed.addAll(await readSettled(_container, future));
      } on Object {
        // A read that failed (offline) leaves the rows the list last held,
        // which the windows still show: their titles match, while that
        // list was this connection's (`_rowsOf` on the phone).
        final rows = held();
        if (rows != null && identical(hermesSessionListOwner(rows), service)) {
          listed.addAll(rows);
        }
      }
    }
    if (generation != _serverGeneration ||
        !identical(_container.read(hermesApiServiceProvider), service)) {
      return const HermesSessionSearchResults();
    }
    final found = hermesSessionTitleMatches(
      listed,
      query,
      showScheduled: _container
          .read(appSettingsProvider)
          .hermesShowScheduledSessions,
      hiddenHere: hermesSessionsHiddenHere(service),
    );
    return HermesSessionSearchResults(
      titlesOnly: why,
      hits: [
        for (final session in found)
          HermesSessionSearchHitDto(
            sessionId: session.id,
            chatId: hermesChatId(session.id),
            title: session.title,
            updatedAtMs: session.updatedAt?.millisecondsSinceEpoch,
            archived: session.archived,
          ),
      ],
    );
  }
}
