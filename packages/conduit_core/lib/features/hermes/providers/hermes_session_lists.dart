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

/// The rows [list] holds when [service], the connection in use, listed
/// them. A list that reloads for a new connection, or fails to, still holds
/// the last connection's; a refresh that fails keeps this one's.
List<HermesSessionSummary> hermesSessionRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list,
) {
  final rows = list.value;
  if (service == null || rows == null) return const [];
  return identical(hermesSessionListOwner(rows), service) ? rows : const [];
}
