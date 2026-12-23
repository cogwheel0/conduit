import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_set_aside_session_store.dart';
import 'package:conduit_core/services/settings_service.dart';

/// How a search of the Hermes chats was answered.
enum HermesSessionSearchKind {
  /// The gateway searched its chats' text.
  fullText,

  /// The connection has no chat search (the API server, or a gateway
  /// before it had one): the loaded chats' titles were searched instead.
  titlesNoServerSearch,

  /// The gateway's search could not be reached (offline, or it failed):
  /// the loaded chats' titles were searched instead.
  titlesUnreachable,
}

/// What a search of the Hermes chats found, as rows of the chat list.
final class HermesSessionSearchResult {
  const HermesSessionSearchResult({required this.kind, required this.sessions});

  final HermesSessionSearchKind kind;

  /// The gateway's hits in its order, or the loaded chats whose titles
  /// match, in the list's order.
  final List<HermesSessionSummary> sessions;
}

/// The most hits the gateway is asked for.
const int kHermesSessionSearchLimit = 50;

/// [sessions] whose title holds [query], ignoring case.
List<HermesSessionSummary> hermesSessionsMatchingTitle(
  Iterable<HermesSessionSummary> sessions,
  String query,
) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return const [];
  final seen = <String>{};
  return [
    for (final session in sessions)
      if (session.title.toLowerCase().contains(needle) && seen.add(session.id))
        session,
  ];
}

/// The sessions this device hid from the lists of [service]'s connection:
/// no Hermes list shows them, and neither the gateway's search nor a list
/// read while one was being hidden leaves them out.
Set<String> hermesSessionsHiddenHere(HermesBackendService? service) {
  if (service == null) return const {};
  final scope = hermesSetAsideScope(service.config);
  return {
    for (final record in HermesSetAsideSessionStore.forScope(scope))
      if (record.kind == HermesSetAsideKind.hidden) record.sessionId,
  };
}

/// What a search of titles finds where the gateway cannot search: the
/// [listed] chats (its list and archived ones) whose titles hold [query],
/// leaving out [hiddenHere] and, unless [showScheduled], scheduled runs.
List<HermesSessionSummary> hermesSessionTitleMatches(
  Iterable<HermesSessionSummary> listed,
  String query, {
  required bool showScheduled,
  required Set<String> hiddenHere,
}) => hermesSessionsMatchingTitle(
  hermesListedSessions([
    for (final session in listed)
      if (!hiddenHere.contains(session.id)) session,
  ], showScheduled: showScheduled),
  query,
);

/// The gateway's own search for a query, from [service]: its hits, or why
/// it gave none.
typedef _GatewayAnswer = ({
  HermesBackendService? service,
  HermesSessionSearchKind kind,
  List<HermesSessionSearchHit> hits,
});

final _hermesGatewaySessionSearchProvider = FutureProvider.autoDispose
    .family<_GatewayAnswer, String>((ref, query) async {
      final service = ref.watch(hermesApiServiceProvider);
      // Asked again whenever the list changes: a refresh, or a chat deleted
      // there, reaches the hits too.
      ref.watch(hermesSessionsProvider.select((list) => list.value));
      _GatewayAnswer titles(HermesSessionSearchKind kind) =>
          (service: service, kind: kind, hits: const []);
      if (service is! HermesDesktopApiService) {
        return titles(HermesSessionSearchKind.titlesNoServerSearch);
      }
      try {
        final hits = await service.searchSessions(
          query,
          limit: kHermesSessionSearchLimit,
        );
        return (
          service: service,
          kind: HermesSessionSearchKind.fullText,
          hits: hits,
        );
      } on HermesSessionSearchUnavailable {
        return titles(HermesSessionSearchKind.titlesNoServerSearch);
      } catch (_) {
        // Offline, or the gateway failed: the request is the only check that
        // says whether this gateway is reachable.
        return titles(HermesSessionSearchKind.titlesUnreachable);
      }
    });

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

/// The Hermes chats a search for [query] finds. The gateway's full-text
/// search answers when the connection has one; otherwise the chats already
/// listed are matched by title, and [HermesSessionSearchResult.kind] says
/// which.
///
/// Each query and each connection is a search of its own: an answer for a
/// query no longer asked, or from a connection replaced since, is never
/// shown. Asked again for the same connection, the last answer stays until
/// the new one comes.
final hermesSessionSearchProvider = Provider.autoDispose
    .family<AsyncValue<HermesSessionSearchResult>, String>((ref, query) {
      final service = ref.watch(hermesApiServiceProvider);
      final showScheduled = ref.watch(
        appSettingsProvider.select((s) => s.hermesShowScheduledSessions),
      );
      final listed = [
        ...hermesSessionRowsOf(service, ref.watch(hermesSessionsProvider)),
        ...hermesSessionRowsOf(
          service,
          ref.watch(hermesArchivedSessionsProvider),
        ),
      ];
      final answer = ref.watch(
        _hermesGatewaySessionSearchProvider(query.trim()),
      );
      final value = answer.value;
      if (value == null || !identical(value.service, service)) {
        return answer.hasError && !answer.isLoading
            ? AsyncError(answer.error!, answer.stackTrace!)
            : const AsyncLoading();
      }
      final hiddenHere = hermesSessionsHiddenHere(service);
      bool hidden(String id) => hiddenHere.contains(id);
      if (value.kind != HermesSessionSearchKind.fullText) {
        return AsyncData(
          HermesSessionSearchResult(
            kind: value.kind,
            sessions: hermesSessionTitleMatches(
              listed,
              query,
              showScheduled: showScheduled,
              hiddenHere: hiddenHere,
            ),
          ),
        );
      }
      final byId = {for (final session in listed) session.id: session};
      return AsyncData(
        HermesSessionSearchResult(
          kind: HermesSessionSearchKind.fullText,
          sessions: [
            for (final hit in value.hits)
              if (!hidden(hit.sessionId))
                byId[hit.sessionId] ??
                    HermesSessionSummary(
                      id: hit.sessionId,
                      title: hit.title,
                      updatedAt: hit.updatedAt,
                      archived: hit.archived,
                    ),
          ],
        ),
      );
    });
