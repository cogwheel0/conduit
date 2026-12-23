import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/network/openwebui_channel_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart';

/// The channel or the message a link names is not there for this account:
/// deleted, or not open to it.
final class ChannelLinkUnavailableException implements Exception {
  const ChannelLinkUnavailableException();

  @override
  String toString() => 'The linked channel or message is not available';
}

/// Every address saved for the server of [api]'s account: a link can name one
/// the account is not using now, such as its public address at home.
Future<List<String>> savedOpenWebUiAddresses(
  dynamic ref,
  ApiService api,
) async {
  try {
    final accounts = await ref.read(
      openWebUiAccountsProvider.future,
    ) as List<OpenWebUiAccountEntry>;
    return [
      for (final account in accounts)
        if (account.id == api.serverConfig.id)
          for (final endpoint in account.server.endpoints) endpoint.url,
    ];
  } on Object {
    return const [];
  }
}

/// The channel, and the thread in it, that a tapped link opens; null for a
/// link that opens as any other ([openWebUiChannelLink]).
///
/// Asks the server first whether the account in charge may read what the link
/// names, and changes nothing there. Throws [ChannelLinkUnavailableException]
/// when the server says no, and [OpenWebUiAccountChangedException] when
/// another account took charge meanwhile. When the server can't say, such as
/// offline, the channel is given all the same: its page shows its own state.
Future<OpenWebUiChannelLink?> readChannelLink(dynamic ref, String url) async {
  final api = ref.read(apiServiceProvider) as ApiService?;
  if (api == null ||
      ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat ||
      !url.contains('/channels/')) {
    return null;
  }
  final Object session = ref.read(openWebUiAuthSessionEpochProvider);
  void requireAccount() {
    if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
      throw const OpenWebUiAccountChangedException();
    }
  }

  final link =
      openWebUiChannelLink(url, serverUrls: [api.serverConfig.url]) ??
      openWebUiChannelLink(
        url,
        serverUrls: await savedOpenWebUiAddresses(ref, api),
      );
  requireAccount();
  if (link == null) return null;

  var there = true;
  try {
    there = await sendInOpenWebUiSession(ref, session, (api) async {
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
    // 400: the message is another channel's. 401: no permission for channels.
    there = !const {400, 401, 403, 404}.contains(error.response?.statusCode);
  } on Object {
    // No client, or an answer that is not Open WebUI's.
  }
  requireAccount();
  if (!there) throw const ChannelLinkUnavailableException();
  return link;
}
