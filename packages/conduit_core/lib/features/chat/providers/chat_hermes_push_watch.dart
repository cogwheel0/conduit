part of 'chat_providers.dart';

/// Tells the Hermes push plugin that Conduit started a reply in [sessionId],
/// so it pushes when the reply finishes. Only an API server connection needs
/// this: the plugin pushes Hermes dashboard (`mobile`) sessions on its own.
/// A Hermes turn inside an Open WebUI chat is never watched: it belongs to
/// that chat, which Open WebUI notifies about, and is not announced here
/// either. Fire and forget; it never affects the turn.
void _watchHermesSessionForPush(
  dynamic ref,
  HermesBackendService service,
  String sessionId, {
  required bool usesOpenWebUiBackend,
}) {
  if (usesOpenWebUiBackend || service is! HermesApiService) return;
  final connectionId = service.config.connectionId;
  if (connectionId == null || connectionId.isEmpty) return;
  try {
    final watch = ref.read(pushHermesSessionWatchProvider);
    if (watch is PushHermesSessionWatch) watch(connectionId, sessionId);
  } catch (_) {
    // Push is best effort.
  }
}

/// Hermes runs the turns asked for in [requested] in [runsIn] (a compressed
/// chat goes on in a new session), and its push plugin reports that one: it
/// is watched too, and the app's own alert for [requested] waits on that
/// watch, not on [requested]'s.
void _followHermesSessionForPush(
  dynamic ref,
  HermesBackendService service,
  String requested,
  String runsIn, {
  required bool usesOpenWebUiBackend,
}) {
  if (usesOpenWebUiBackend || service is! HermesApiService) return;
  final connectionId = service.config.connectionId;
  if (connectionId == null || connectionId.isEmpty) return;
  (ref.read(hermesPushWatchesProvider) as HermesPushWatches).follow(
    connectionId,
    requested,
    runsIn,
  );
  if (runsIn != requested) {
    _watchHermesSessionForPush(
      ref,
      service,
      runsIn,
      usesOpenWebUiBackend: usesOpenWebUiBackend,
    );
  }
}
