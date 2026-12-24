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
/// them itself. Under the connection's client they stand for a list it never
/// gave.
final Expando<Map<String, HermesSessionSummary?>> _hermesConfirmedChanges =
    Expando('hermes-confirmed-session-changes');

/// The rows [list] still has for [service] ([hermesStillRead]), with the
/// changes confirmed since. [archived] says which of the two lists it is.
List<HermesSessionSummary> hermesSessionRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list, {
  bool archived = false,
}) {
  if (service == null) return const [];
  final rows = hermesStillRead(service, list);
  final changes = _hermesConfirmedChanges[rows ?? service];
  if (changes == null) return rows ?? const [];
  return _newestFirst([
    for (final row in rows ?? const <HermesSessionSummary>[])
      if (!changes.containsKey(row.id)) row,
    for (final now in changes.values)
      if (now != null && !now.hidden && now.archived == archived) now,
  ]);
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
