import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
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
/// Either reads the server's configuration again. Until it has, there is no
/// client, or only the one with the old cookies: the request waits for the
/// next one, for a bounded time. When none comes it goes through the client
/// there. Throws [OpenWebUiAccountChangedException], with nothing sent, when
/// there is none, or once the session has changed. The session is checked
/// and the client read in the turn that makes the request.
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
    final AsyncValue<ServerConfig?> server = ref.read(activeServerProvider);
    if (reloads == _reloads || !server.isLoading) {
      if (api == null) throw const OpenWebUiAccountChangedException();
      return request(api);
    }
    try {
      final Future<Object?> reload = ref.read(activeServerProvider.future);
      await reload.timeout(_reloadWait);
    } catch (_) {
      // Not read, or not in time: what is there now decides.
    }
  }
}

/// Waits, as a request would, for the client that a reload of the server's
/// configuration brings back. The account's database is gone for that moment
/// too, so a change started then waits before it reads either. Waits for
/// nothing when there is a client, or none is on its way.
///
/// Gives the raw id chat [rawId] goes by then: a chat made here may have its
/// server's id by now, which only that database tells ([currentChatId]).
/// Throws [OpenWebUiAccountChangedException] once [session] has changed.
Future<String> untilOpenWebUiClientBack(
  dynamic ref,
  Object session,
  String rawId,
) async {
  final AsyncValue<ServerConfig?> server = ref.read(activeServerProvider);
  if (ref.read(apiServiceProvider) == null && server.isLoading) {
    await sendInOpenWebUiSession(ref, session, (_) async {});
  }
  final id = await currentChatId(ref, rawId);
  if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
    throw const OpenWebUiAccountChangedException();
  }
  return id;
}

/// [sendInOpenWebUiSession] for a [request] bound to the client's
/// authorization, which is read in that same turn. Another account's token
/// follows the end of this session, so it is never that account's; and the
/// client drops the request if the token is replaced before it goes out.
Future<T> sendAuthorizedInOpenWebUiSession<T>(
  dynamic ref,
  Object session,
  Future<T> Function(ApiService api, ApiAuthSnapshot authSnapshot) request,
) => sendInOpenWebUiSession(
  ref,
  session,
  (api) => request(api, api.captureAuthSnapshot()),
);
