import 'package:dio/dio.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';

/// What checking an address for a LibreChat server found.
@immutable
sealed class LibreChatProbeResult {
  const LibreChatProbeResult();
}

/// A LibreChat server answered.
final class LibreChatProbeFound extends LibreChatProbeResult {
  const LibreChatProbeFound(this.server, this.info);

  final LibreChatServer server;
  final LibreChatServerInfo info;
}

/// The http address asked leads to [address], its https one at another port,
/// where a LibreChat server answered. That was asked without what the server
/// asked is reached with: it goes there once the user has agreed to [address].
final class LibreChatProbeNeedsHttps extends LibreChatProbeResult {
  const LibreChatProbeNeedsHttps(this.address);

  final String address;
}

/// Something answered, but not LibreChat. [looksLikeOpenWebUi] says when it
/// was Open WebUI, which the app can point the user to instead.
final class LibreChatProbeNotLibreChat extends LibreChatProbeResult {
  const LibreChatProbeNotLibreChat({this.looksLikeOpenWebUi = false});

  final bool looksLikeOpenWebUi;
}

/// Nothing answered, or the address is not usable.
final class LibreChatProbeUnreachable extends LibreChatProbeResult {
  const LibreChatProbeUnreachable(this.error);

  final LibreChatApiException error;
}

/// Checks whether [server] is a LibreChat server and reads how to sign in to
/// it, from its public startup config. [routerFor] as in
/// [LibreChatHttpClient].
///
/// With [toHttps], for a server about to be signed in to, an http address
/// whose server sends the check on to https on the same host, both ports the
/// default, is checked there instead, and the server found is the one at
/// https. Nothing works at such an http address: no sign-in or renewal
/// follows the redirect, and a password would go out before it. [toHttps]
/// is given [server] at https and says how to reach it there: as it is saved
/// at that address (`LibreChatRegistry.asSaved`), or as given. One sent on to
/// another port is not checked there but offered
/// ([LibreChatProbeNeedsHttps]).
Future<LibreChatProbeResult> probeLibreChatServer(
  LibreChatServer server, {
  HttpClientAdapter? adapter,
  CancelToken? cancelToken,
  TailscaleRouter Function()? routerFor,
  Future<LibreChatServer> Function(LibreChatServer atHttps)? toHttps,
}) async {
  final client = LibreChatHttpClient(
    server: server,
    adapter: adapter,
    routerFor: routerFor,
  );
  try {
    final response = await client.dio.get<dynamic>(
      '/api/config',
      cancelToken: cancelToken,
      options: Options(
        extra: const {LibreChatRequestExtra.authenticate: false},
        receiveTimeout: const Duration(seconds: 20),
      ),
    );
    final data = response.data;
    final info = LibreChatServerInfo.fromJson(data);
    if (info != null) return LibreChatProbeFound(server, info);
    return LibreChatProbeNotLibreChat(
      looksLikeOpenWebUi:
          data is Map &&
          data.containsKey('version') &&
          (data['name'] is String || data['features'] is Map),
    );
  } on DioException catch (error) {
    if (toHttps != null && _wasSentOnToHttps(error.requestOptions)) {
      return await probeLibreChatServer(
        await toHttps(server.atHttps()),
        adapter: adapter,
        cancelToken: cancelToken,
        routerFor: routerFor,
      );
    }
    if (toHttps != null && sameAddressAtHttps(error.response)) {
      final to = Uri.parse(error.response!.headers.value('location')!);
      final address = Uri.parse(server.baseUrl)
          .replace(scheme: 'https', port: to.port)
          .toString();
      final there = await probeLibreChatServer(
        LibreChatServer(
          baseUrl: address,
          allowSelfSignedCertificates: server.allowSelfSignedCertificates,
          tailscaleRouting: server.tailscaleRouting,
        ),
        adapter: adapter,
        cancelToken: cancelToken,
        routerFor: routerFor,
      );
      return there is LibreChatProbeFound
          ? LibreChatProbeNeedsHttps(address)
          : there;
    }
    final status = error.response?.statusCode;
    // A busy or failing server says nothing about what it is.
    if (status != null && (status >= 500 || status == 429)) {
      return LibreChatProbeUnreachable(libreChatErrorOf(error));
    }
    if (error.response != null) return const LibreChatProbeNotLibreChat();
    return LibreChatProbeUnreachable(libreChatErrorOf(error));
  } finally {
    client.close();
  }
}

/// Whether [options] is what an http request became as its server sent it on
/// to the same place at https. The client refuses that one.
bool _wasSentOnToHttps(RequestOptions options) {
  final asked = sameOriginRedirectStart(options);
  final to = options.uri;
  return asked.isScheme('http') &&
      to.isScheme('https') &&
      isCredentialSafeRedirectTarget(asked, to) &&
      to.path == asked.path &&
      to.query == asked.query;
}
