part of 'chat_providers.dart';

/// Tells the Hermes push plugin that Conduit started a reply in [sessionId],
/// so it pushes when the reply finishes. Only an API server connection needs
/// this: the plugin pushes Hermes dashboard (`mobile`) sessions on its own.
/// A Hermes turn inside an Open WebUI chat is never watched: it belongs to
/// that chat, which Open WebUI notifies about, and is not announced here
/// either. Fire and forget; it never affects the turn. True when push is set
/// up for the connection and the watch was sent.
bool _watchHermesSessionForPush(
  dynamic ref,
  HermesBackendService service,
  String sessionId, {
  required bool usesOpenWebUiBackend,
}) {
  if (usesOpenWebUiBackend || service is! HermesApiService) return false;
  final connectionId = service.config.connectionId;
  if (connectionId == null || connectionId.isEmpty) return false;
  try {
    final watch = ref.read(pushHermesSessionWatchProvider);
    return watch is PushHermesSessionWatch && watch(connectionId, sessionId);
  } catch (_) {
    // Push is best effort.
    return false;
  }
}
