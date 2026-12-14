import 'package:conduit_core/models/openwebui_registry.dart';

/// Signals that a staged session could not be returned to a known durable
/// server/token pair after its forward commit had started.
///
/// Callers must treat durable ownership as indeterminate and clear in-memory
/// credentials rather than republishing either the previous or candidate
/// token. The underlying errors are retained for diagnostics but deliberately
/// omitted from [toString] so platform storage details are not exposed to UI.
final class ServerConfigSessionRollbackException implements Exception {
  const ServerConfigSessionRollbackException({
    required this.commitError,
    required this.rollbackError,
  });

  final Object commitError;
  final Object rollbackError;

  @override
  String toString() => 'Server config session rollback did not complete';
}

/// Thrown by a save of a server's routes that would give one of them the
/// connection of a route of [serverId], another saved server: the same URL,
/// headers, certificate policy and client identity
/// ([OpenWebUiEndpoint.sameConnection]). Two saved servers never reach Open
/// WebUI the same way, or an account added on one of them would be filed
/// under whichever matched first. Nothing is saved.
final class ServerConnectionTaken implements Exception {
  const ServerConnectionTaken(this.serverId);

  /// The saved server whose connection it is.
  final String serverId;

  @override
  String toString() => 'ServerConnectionTaken($serverId)';
}

/// The saved servers or accounts changed after a caller read them: what it
/// was about to stage was made from what was saved before.
final class ServerConfigsChangedException implements Exception {
  const ServerConfigsChangedException();

  @override
  String toString() => 'The saved servers changed meanwhile.';
}
