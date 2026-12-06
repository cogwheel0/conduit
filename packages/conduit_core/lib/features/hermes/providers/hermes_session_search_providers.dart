import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';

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

/// The gateway's own search for a query: its hits, or why it gave none.
typedef _GatewayAnswer = ({
  HermesSessionSearchKind kind,
  List<HermesSessionSearchHit> hits,
});

final _hermesGatewaySessionSearchProvider = FutureProvider.autoDispose
    .family<_GatewayAnswer, String>((ref, query) async {
      const noSearch = (
        kind: HermesSessionSearchKind.titlesNoServerSearch,
        hits: <HermesSessionSearchHit>[],
      );
      const unreachable = (
        kind: HermesSessionSearchKind.titlesUnreachable,
        hits: <HermesSessionSearchHit>[],
      );
      final service = ref.watch(hermesApiServiceProvider);
      if (service is! HermesDesktopApiService) return noSearch;
      if (!ref.watch(isOnlineProvider)) return unreachable;
      try {
        final hits = await service.searchSessions(
          query,
          limit: kHermesSessionSearchLimit,
        );
        return (kind: HermesSessionSearchKind.fullText, hits: hits);
      } on HermesSessionSearchUnavailable {
        return noSearch;
      } catch (_) {
        return unreachable;
      }
    });

/// The Hermes chats a search for [query] finds. The gateway's full-text
/// search answers when the connection has one; otherwise the chats already
/// listed are matched by title, and [HermesSessionSearchResult.kind] says
/// which.
///
/// Each query and each connection is a search of its own: an answer for a
/// query no longer asked, or from a connection replaced since, is never
/// shown.
final hermesSessionSearchProvider = Provider.autoDispose
    .family<AsyncValue<HermesSessionSearchResult>, String>((ref, query) {
      final listed = [
        ...?ref.watch(hermesSessionsProvider).value,
        ...?ref.watch(hermesArchivedSessionsProvider).value,
      ];
      return ref
          .watch(_hermesGatewaySessionSearchProvider(query.trim()))
          .whenData((answer) {
            if (answer.kind != HermesSessionSearchKind.fullText) {
              return HermesSessionSearchResult(
                kind: answer.kind,
                sessions: hermesSessionsMatchingTitle(listed, query),
              );
            }
            final byId = {for (final session in listed) session.id: session};
            return HermesSessionSearchResult(
              kind: HermesSessionSearchKind.fullText,
              sessions: [
                for (final hit in answer.hits)
                  byId[hit.sessionId] ??
                      HermesSessionSummary(
                        id: hit.sessionId,
                        title: hit.title,
                        updatedAt: hit.updatedAt,
                      ),
              ],
            );
          });
    });
