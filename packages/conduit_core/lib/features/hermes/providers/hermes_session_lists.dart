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
  return hermesReadFrom(service, [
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
    return hermesReadFrom(
      service,
      await _hermesSetAsideSessions(service, HermesSetAsideKind.archived),
    );
  }
  return hermesReadFrom(service, [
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

/// The changes the gateway confirmed since a list was read, by session: as it
/// is now, or null once deleted. They go with the list: one read later has
/// them itself.
final Expando<Map<String, HermesSessionSummary?>> _hermesConfirmedChanges =
    Expando('hermes-confirmed-session-changes');

/// The rows [list] still has for [service] ([hermesStillRead]), with the
/// changes confirmed since. [archived] says which of the two lists it is.
List<HermesSessionSummary> hermesSessionRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list, {
  bool archived = false,
}) {
  final rows = hermesStillRead(service, list);
  if (rows == null) return const [];
  final changes = _hermesConfirmedChanges[rows];
  if (changes == null) return rows;
  return _newestFirst([
    for (final row in rows)
      if (!changes.containsKey(row.id)) row,
    for (final now in changes.values)
      if (now != null && !now.hidden && now.archived == archived) now,
  ]);
}

/// Session rows as the gateway last confirmed a change to them, by its
/// client: only for [hermesOpenSession], never for a list.
final Expando<Map<String, HermesSessionSummary?>> _hermesLastConfirmed =
    Expando('hermes-last-confirmed-sessions');

/// Notes [change], confirmed by the gateway of session [id], on each of the
/// two lists read, for as long as no newer read replaces it. [change] says
/// only that, over the newest row known ([hermesListedSession]); it answers
/// null for a deleted one. A session neither lists is added only where
/// [session], its row, is given.
void _noteConfirmedChange(
  HermesBackendService service,
  String id,
  HermesSessionSummary? Function(HermesSessionSummary row) change, {
  required AsyncValue<List<HermesSessionSummary>> sessions,
  required AsyncValue<List<HermesSessionSummary>> archived,
  HermesSessionSummary? session,
}) {
  final row =
      hermesListedSession(id, service, sessions: sessions, archived: archived) ??
      session;
  final confirmed = _hermesLastConfirmed[service] ??= {};
  if (row ?? confirmed[id] case final known?) confirmed[id] = change(known);
  if (row == null) return;
  for (final list in [
    ?hermesStillRead(service, sessions),
    ?hermesStillRead(service, archived),
  ]) {
    final changes = _hermesConfirmedChanges[list] ??= {};
    if (changes.containsKey(id) && changes[id] == null) continue;
    changes[id] = change(row);
  }
}

/// Session [id] as either list still has it for [service], with the changes
/// confirmed since ([hermesSessionRowsOf]); null while neither lists it. A
/// list that could be read has newer rows than one that could not.
HermesSessionSummary? hermesListedSession(
  String id,
  HermesBackendService? service, {
  required AsyncValue<List<HermesSessionSummary>> sessions,
  required AsyncValue<List<HermesSessionSummary>> archived,
}) {
  final active = hermesSessionRowsOf(service, sessions);
  final setAside = hermesSessionRowsOf(service, archived, archived: true);
  return (sessions.hasError && !archived.hasError
          ? [...setAside, ...active]
          : [...active, ...setAside])
      .where((session) => session.id == id)
      .firstOrNull;
}

/// The open chat's session [id], for its own menu: as listed, or, while a
/// list that may have it could not be read, as the gateway last confirmed a
/// change to it.
HermesSessionSummary? hermesOpenSession(
  String id,
  HermesBackendService? service, {
  required AsyncValue<List<HermesSessionSummary>> sessions,
  required AsyncValue<List<HermesSessionSummary>> archived,
}) {
  final listed = hermesListedSession(
    id,
    service,
    sessions: sessions,
    archived: archived,
  );
  if (listed != null || service == null) return listed;
  if (!sessions.hasError && !archived.hasError) return null;
  final confirmed = _hermesLastConfirmed[service];
  return confirmed == null ? null : confirmed[id];
}
