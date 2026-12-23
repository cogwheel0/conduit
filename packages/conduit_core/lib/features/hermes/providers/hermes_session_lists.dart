part of 'hermes_providers.dart';

/// The conversations [service] lists (archived and hidden ones left out),
/// as the sessions list reads them, of that client alone: for work that
/// must ask one connection and no other, where a provider would read
/// whichever client is in use when it settles.
Future<List<HermesSessionSummary>> hermesSessionsListedBy(
  HermesBackendService service, {
  required bool showScheduled,
}) async {
  final raw = await service.listSessions(excludeScheduledRuns: !showScheduled);
  return _hermesListedBy(service, [
    for (final session in _hermesSessionSummaries(raw))
      if (!session.archived && !session.hidden) session,
  ]);
}

/// The archived sessions [service] lists, as Archived reads them, of that
/// client alone ([hermesSessionsListedBy]).
Future<List<HermesSessionSummary>> hermesArchivedSessionsListedBy(
  HermesBackendService service,
) async {
  final raw = await service.listArchivedSessions();
  if (raw == null) {
    return _hermesListedBy(
      service,
      await _hermesSetAsideSessions(service, HermesSetAsideKind.archived),
    );
  }
  return _hermesListedBy(service, [
    for (final session in _hermesSessionSummaries(raw))
      if (session.archived && !session.hidden) session,
  ]);
}

/// [raw] session rows as summaries, newest first. Rows without an id go.
List<HermesSessionSummary> _hermesSessionSummaries(
  Iterable<Map<String, dynamic>> raw,
) => _newestFirst([
  for (final item in raw) ?HermesSessionSummary.fromJson(item),
]);

List<HermesSessionSummary> _newestFirst(List<HermesSessionSummary> sessions) {
  final epoch = DateTime.fromMillisecondsSinceEpoch(0);
  return sessions
    ..sort((a, b) => (b.updatedAt ?? epoch).compareTo(a.updatedAt ?? epoch));
}
