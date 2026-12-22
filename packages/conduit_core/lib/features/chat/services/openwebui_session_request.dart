import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';

/// A change to an Open WebUI chat that waited while another account (or
/// another session of it) took charge, or the account lost its server: made
/// for no account.
final class OpenWebUiAccountChangedException implements Exception {
  const OpenWebUiAccountChangedException();

  @override
  String toString() => 'The Open WebUI account changed';
}

const _reloadWait = Duration(seconds: 5);
const _reloads = 2;

/// Makes [request] as the account of [session], the
/// [openWebUiAuthSessionEpochProvider] of when it was asked for, through the
/// client in use now: a new route or new proxy cookies rebuild the client
/// within one session.
///
/// Such a change reads the server's configuration again, and there is no
/// client until it has: the request waits for the next one. Throws
/// [OpenWebUiAccountChangedException], with nothing sent, when the session
/// has changed or no client comes. The session is checked and the client read
/// in the turn that makes the request.
Future<T> sendInOpenWebUiSession<T>(
  dynamic ref,
  Object session,
  Future<T> Function(ApiService api) request,
) async {
  for (var reloads = 0; ; reloads++) {
    if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
      throw const OpenWebUiAccountChangedException();
    }
    final api = ref.read(apiServiceProvider) as ApiService?;
    if (api != null) return request(api);
    final AsyncValue<ServerConfig?> server = ref.read(activeServerProvider);
    if (reloads == _reloads || !server.isLoading) {
      throw const OpenWebUiAccountChangedException();
    }
    try {
      final Future<Object?> reload = ref.read(activeServerProvider.future);
      await reload.timeout(_reloadWait);
    } catch (_) {
      throw const OpenWebUiAccountChangedException();
    }
  }
}
