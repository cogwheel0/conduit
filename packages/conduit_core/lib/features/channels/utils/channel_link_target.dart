import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/openwebui_channel_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'channel_refusal.dart';

/// The channel or the message a link names is not there for this account:
/// deleted, or not open to it.
final class ChannelLinkUnavailableException implements Exception {
  const ChannelLinkUnavailableException();

  @override
  String toString() => 'The linked channel or message is not available';
}

/// Every address saved for the server of account [accountId]: a link can name
/// one the account is not using now, such as its public address at home.
Future<List<String>> savedOpenWebUiAddresses(
  dynamic ref,
  String accountId,
) async {
  try {
    final accounts = await ref.read(
      openWebUiAccountsProvider.future,
    ) as List<OpenWebUiAccountEntry>;
    return [
      for (final account in accounts)
        if (account.id == accountId)
          for (final endpoint in account.server.endpoints) endpoint.url,
    ];
  } on Object {
    return const [];
  }
}

/// The server of the client in use, or the last one known while there is none.
ServerConfig? openWebUiServerInCharge(dynamic ref) {
  final api = ref.read(apiServiceProvider) as ApiService?;
  final AsyncValue<ServerConfig?> active = ref.read(activeServerProvider);
  return api?.serverConfig ?? active.value;
}

/// The channel, and the thread in it, that a tapped link opens; null for a
/// link that opens as any other ([openWebUiChannelLink]).
///
/// Asks the server first whether the account in charge may read what the link
/// names, and changes nothing there. Throws [ChannelLinkUnavailableException]
/// when the server says no, and [OpenWebUiAccountChangedException] when
/// another account took charge meanwhile, or this one is being signed in or
/// out. When the server can't say, such as offline or once the sign-in ran out,
/// the channel is given all the same: its page shows its own state.
Future<OpenWebUiChannelLink?> readChannelLink(dynamic ref, String url) async {
  if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat ||
      !url.contains('/channels/')) {
    return null;
  }
  // While the account's client is made again its server is still known, so
  // only a link to that server waits for the next one ([sendInOpenWebUiSession]).
  final server = openWebUiServerInCharge(ref);
  if (server == null) return null;
  final Object session = ref.read(openWebUiAuthSessionEpochProvider);
  // In a switch the session can be the next account's while the server is
  // still the one before: the link was compared with that one.
  void requireAccount() {
    if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider)) ||
        openWebUiServerInCharge(ref)?.id != server.id) {
      throw const OpenWebUiAccountChangedException();
    }
  }

  final link =
      openWebUiChannelLink(url, serverUrls: [server.url]) ??
      openWebUiChannelLink(
        url,
        serverUrls: await savedOpenWebUiAddresses(ref, server.id),
      );
  requireAccount();
  if (link == null) return null;
  // The client outlives a sign-out: asked for nobody, the server refuses every
  // channel.
  if (!(ref.read(isAuthenticatedProvider2) as bool)) {
    if (ref.read(isAuthLoadingProvider2) as bool) {
      throw const OpenWebUiAccountChangedException();
    }
    // A session refused but kept for Retry is still an account's. Asked now,
    // the server would refuse the session, not the channel.
    return ref.read(authTokenProvider3) == null ? null : link;
  }

  var there = true;
  try {
    there = await sendInOpenWebUiSession(ref, session, (api) async {
      requireAccount();
      // The read of a message checks its channel too.
      if (link.threadId case final thread?) {
        return await api.getChannelMessage(link.channelId, thread) != null;
      }
      await api.getChannel(link.channelId);
      return true;
    });
  } on OpenWebUiAccountChangedException {
    rethrow;
  } on DioException catch (error) {
    requireAccount();
    if (refusesChannel(error) && error.response?.statusCode == 401) {
      // Only the account's permissions tell why, and they may be on their way.
      await (ref.read(userPermissionsProvider.future) as Future<Object?>)
          .timeout(const Duration(seconds: 5))
          .then((_) {}, onError: (_) {});
    }
    there = !channelRefused(<T>(p) => ref.read(p) as T, error);
  } on Object {
    // No client, or an answer that is not Open WebUI's.
  }
  requireAccount();
  if (!there) throw const ChannelLinkUnavailableException();
  return link;
}
