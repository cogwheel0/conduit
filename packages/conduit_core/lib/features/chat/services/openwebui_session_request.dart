import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/conversation.dart';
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

/// A change to an Open WebUI chat whose account, the same still, got no
/// client in time to send it: the server's configuration could not be read.
final class OpenWebUiNotConnectedException implements Exception {
  const OpenWebUiNotConnectedException();

  @override
  String toString() => 'No connection to the Open WebUI account';
}

/// Whether the Open WebUI account has no server any more: signed out of, or
/// another kind of account in its place. Without a client alone it may only be
/// out of reach: its server's configuration is being read, or could not be.
bool openWebUiAccountGone(dynamic ref) {
  if (ref.read(apiServiceProvider) != null) return false;
  final AsyncValue<ServerConfig?> server = ref.read(activeServerProvider);
  return !server.isLoading && !server.hasError && server.value == null;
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
/// there. With nothing sent, throws [OpenWebUiNotConnectedException] when there
/// is none, and [OpenWebUiAccountChangedException] when the account has no
/// server any more, or once the session has changed. The session is checked and
/// the client read in the turn that makes the request.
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
      if (api == null) {
        throw openWebUiAccountGone(ref)
            ? const OpenWebUiAccountChangedException()
            : const OpenWebUiNotConnectedException();
      }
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
/// configuration brings back: what a change that finds no client starts with.
/// The account's database is gone for that moment too, so the change waits
/// before it reads either.
///
/// Gives the raw id chat [rawId] goes by then: a chat made here may have its
/// server's id by now, which only that database tells ([currentChatId]).
/// Throws as a request would ([sendInOpenWebUiSession]), at once when no
/// client is on its way.
Future<String> untilOpenWebUiClientBack(
  dynamic ref,
  Object session,
  String rawId,
) async {
  await sendInOpenWebUiSession(ref, session, (_) async {});
  final id = await currentChatId(ref, rawId);
  if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
    throw const OpenWebUiAccountChangedException();
  }
  return id;
}

/// The open chat as it is now, when it is the Open WebUI chat a change was
/// asked for as [asked] and went by [now]: a chat made here may have got its
/// server's id since, on screen or only in the database. Null when another
/// chat is open, or once [session], the change's, has ended.
Conversation? openChatAskedFor(
  dynamic ref,
  Object session, {
  required String asked,
  required String now,
}) {
  final open = ref.read(activeConversationProvider) as Conversation?;
  if (open == null ||
      !identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
    return null;
  }
  bool shows(String rawId) => conversationMatchesScopedId(
    open,
    ChatStorageIdentity(
      rawId: rawId,
      storage: ChatStorageKind.openWebUi,
    ).scopedId,
  );
  final ids = {ChatStorageIdentity.parse(asked).rawId, now};
  if (ids.any(shows)) return open;
  final ActiveConversationInPlaceRemap? moved = ref.read(
    activeConversationInPlaceRemapProvider,
  );
  return moved != null &&
          moved.namespace == ActiveConversationRemapNamespace.openWebUi &&
          identical(moved.openWebUiAuthSessionEpoch, session) &&
          ids.contains(moved.fromId) &&
          shows(moved.toId)
      ? open
      : null;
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
