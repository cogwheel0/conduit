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

/// The connection that listed [sessions], a list the chat or archived list
/// holds; null for one no connection listed. A list reloading for another
/// connection, or failing to, still holds the last connection's.
HermesBackendService? hermesSessionListOwner(
  List<HermesSessionSummary> sessions,
) => _hermesSessionListOwners[sessions];

final Expando<HermesBackendService> _hermesSessionListOwners = Expando(
  'hermes-session-list-owner',
);

List<HermesSessionSummary> _hermesListedBy(
  HermesBackendService service,
  List<HermesSessionSummary> sessions,
) {
  _hermesSessionListOwners[sessions] = service;
  return sessions;
}

/// The changes the gateway confirmed since a list was read, by session: as it
/// is now, or null once deleted. They go with the list: one read later has
/// them itself.
final Expando<Map<String, HermesSessionSummary?>> _hermesConfirmedChanges =
    Expando('hermes-confirmed-session-changes');

/// The rows [list] holds when [service], the connection in use, listed
/// them, with the changes confirmed since. A list that reloads for a new
/// connection, or fails to, still holds the last connection's; a refresh
/// that fails keeps this one's. [archived] says which of the two lists it is.
List<HermesSessionSummary> hermesSessionRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list, {
  bool archived = false,
}) {
  final rows = list.value;
  if (service == null || rows == null) return const [];
  if (!identical(hermesSessionListOwner(rows), service)) return const [];
  final changes = _hermesConfirmedChanges[rows];
  if (changes == null) return rows;
  return _newestFirst([
    for (final row in rows)
      if (!changes.containsKey(row.id)) row,
    for (final now in changes.values)
      if (now != null && !now.hidden && now.archived == archived) now,
  ]);
}
