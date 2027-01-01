part of 'hermes_providers.dart';

/// Where [config]'s set-aside chats are kept: its saved connection (none
/// for one saved before connections had ids), its endpoint, and on the
/// Desktop Gateway its profile. Session ids belong to one server and
/// profile, so an endpoint edited or a profile switched looks up none of the
/// other's chats, and finds them again when switched back.
String hermesSetAsideScope(HermesConfig config) => jsonEncode([
  config.connectionId ?? '',
  HermesConfigController.connectionEndpoint(config.baseUrl) ?? config.baseUrl,
  if (config.mode == HermesBackendMode.desktopGateway) config.desktopProfile,
]);

/// Whether set-aside [scope] belongs to saved connection [connectionId].
bool hermesSetAsideScopeOfConnection(String scope, String connectionId) {
  try {
    final parts = jsonDecode(scope);
    return parts is List && parts.isNotEmpty && parts.first == connectionId;
  } catch (_) {
    return false;
  }
}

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

/// Archived Hermes sessions, newest first. Hermes lists them on the
/// dashboard and a gateway's Webapp listener; on the API server, which
/// cannot, they are the ones archived from this device.
final hermesArchivedSessionsProvider =
    FutureProvider<List<HermesSessionSummary>>((ref) async {
      final service = ref.watch(hermesApiServiceProvider);
      if (service == null) return const [];
      var replaced = false;
      ref.onDispose(() => replaced = true);
      final read = _beginListRead(service, archived: true);
      final sessions = await hermesArchivedSessionsListedBy(service);
      if (!replaced) {
        read();
        for (final session in sessions) {
          _noteHermesSessionTitle(service, session.id, session.title);
        }
      }
      return sessions;
    }, retry: doNotRetryHermesListRead);

/// Hermes sessions hidden from this device that are still hidden, newest
/// first. Hermes lists no hidden sessions (Bot Mode keeps its own chats
/// hidden), so only those hidden here are offered back.
final hermesHiddenSessionsProvider =
    FutureProvider.autoDispose<List<HermesSessionSummary>>((ref) async {
      final service = ref.watch(hermesApiServiceProvider);
      if (service == null) return const [];
      final readAt = _hidingsConfirmed;
      final rows = await _hermesSetAsideSessions(
        service,
        HermesSetAsideKind.hidden,
      );
      _hiddenReadAt[rows] = readAt;
      return rows;
    });

/// The changes the gateway confirmed since a list was read, by session: as it
/// is now, or null once deleted. They go with the list: one read later has
/// them itself.
final Expando<Map<String, HermesSessionSummary?>> _hermesConfirmedChanges =
    Expando('hermes-confirmed-session-changes');

/// The rows [list] still has for [service] ([hermesStillRead]), with the
/// changes confirmed since, and those asked for ([hermesRowsAsAsked]). [archived]
/// says which of the two lists it is.
List<HermesSessionSummary> hermesSessionRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list, {
  bool archived = false,
}) => hermesRowsAsAsked(
  service,
  _hermesConfirmedRowsOf(service, list, archived: archived),
  archived: archived,
);

List<HermesSessionSummary> _hermesConfirmedRowsOf(
  HermesBackendService? service,
  AsyncValue<List<HermesSessionSummary>> list, {
  required bool archived,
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
/// client: only for [hermesOpenSession], never for a list. With each, which
/// lists (archived or not) were read since: once both were, they alone say
/// what became of it.
final Expando<Map<String, ({HermesSessionSummary? row, Set<bool> readSince})>>
_hermesLastConfirmed = Expando('hermes-last-confirmed-sessions');

/// Begins a read of one of the two lists; the answer is to be called once it
/// has been read, unless a newer read replaced it: its rows are shown nowhere.
/// A change confirmed meanwhile is newer than the read.
void Function() _beginListRead(
  HermesBackendService service, {
  required bool archived,
}) {
  final before = [
    for (final known in (_hermesLastConfirmed[service] ??= {}).values)
      known.readSince,
  ];
  final listRead = archived ? null : beginHermesSessionsRead(service);
  return () {
    listRead?.call();
    for (final readSince in before) {
      readSince.add(archived);
    }
    _hermesLastConfirmed[service]?.removeWhere(
      (_, known) => known.readSince.length == 2,
    );
  };
}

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
      _hermesSessionIn(
        id,
        _hermesConfirmedRowsOf(service, sessions, archived: false),
        _hermesConfirmedRowsOf(service, archived, archived: true),
        archivedFirst: sessions.hasError && !archived.hasError,
      ) ??
      session;
  final confirmed = _hermesLastConfirmed[service] ??= {};
  if (row ?? confirmed[id]?.row case final known?) {
    confirmed[id] = (row: change(known), readSince: {});
  }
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
}) => _hermesSessionIn(
  id,
  hermesSessionRowsOf(service, sessions),
  hermesSessionRowsOf(service, archived, archived: true),
  archivedFirst: sessions.hasError && !archived.hasError,
);

HermesSessionSummary? _hermesSessionIn(
  String id,
  List<HermesSessionSummary> active,
  List<HermesSessionSummary> setAside, {
  required bool archivedFirst,
}) => (archivedFirst ? [...setAside, ...active] : [...active, ...setAside])
    .where((session) => session.id == id)
    .firstOrNull;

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
  return (_hermesLastConfirmed[service] ?? const {})[id]?.row;
}
