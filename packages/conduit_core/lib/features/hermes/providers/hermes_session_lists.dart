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

/// Notes [change], confirmed by the gateway of session [id], on each of the
/// two lists read, for as long as no newer read replaces it. [change] says
/// only that, over what was confirmed before; it answers null for a deleted
/// one. A session neither lists is added only where [session], its row, is
/// given.
void _noteConfirmedChange(
  HermesBackendService service,
  String id,
  HermesSessionSummary? Function(HermesSessionSummary row) change, {
  required AsyncValue<List<HermesSessionSummary>> sessions,
  required AsyncValue<List<HermesSessionSummary>> archived,
  HermesSessionSummary? session,
}) {
  final listed = hermesListedSession(
    id,
    service,
    sessions: sessions,
    archived: archived,
  );
  for (final list in [
    ?hermesStillRead(service, sessions),
    ?hermesStillRead(service, archived),
  ]) {
    final changes = _hermesConfirmedChanges[list] ??= {};
    if (changes.containsKey(id) && changes[id] == null) continue;
    final row =
        changes[id] ??
        list.where((row) => row.id == id).firstOrNull ??
        listed ??
        session;
    if (row != null) changes[id] = change(row);
  }
}

/// Session [id] as either list still has it for [service], with the changes
/// confirmed since ([hermesSessionRowsOf]); null while neither lists it.
HermesSessionSummary? hermesListedSession(
  String id,
  HermesBackendService? service, {
  required AsyncValue<List<HermesSessionSummary>> sessions,
  required AsyncValue<List<HermesSessionSummary>> archived,
}) => [
  ...hermesSessionRowsOf(service, sessions),
  ...hermesSessionRowsOf(service, archived, archived: true),
].where((session) => session.id == id).firstOrNull;
