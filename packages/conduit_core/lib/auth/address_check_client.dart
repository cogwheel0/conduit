import 'dart:io' show HttpClient;

import 'package:conduit_core/network/network_address.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:riverpod/riverpod.dart';

import '../features/tailscale/models/tailscale_models.dart';
import '../features/tailscale/providers/tailscale_overrides_sync.dart'
    show routerOnceSaved;
import '../features/tailscale/providers/tailscale_providers.dart'
    show tailscaleRouterProvider;
import '../features/tailscale/services/tailscale_host_key.dart';
import '../features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRefusalReason, TailscaleRouteRefused;
import '../features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter, applyTailscaleProxyToHttpClient;
import '../models/openwebui_registry.dart';
import '../models/server_config.dart';
import '../network/conduit_user_agent.dart';
import '../network/same_origin_redirect_interceptor.dart' show HttpsOnlyOrigins;
import '../providers/openwebui_route_resolver.dart'
    show logoutFenceSuppressesCookies;
import '../services/api_service.dart';
import '../services/worker_manager.dart';
import '../utils/debug_logger.dart';

/// Builds the deliberately credential-free client options used to discover
/// whether a scheme-less address redirects from HTTP to HTTPS.
///
/// This request is the only request sent before the user-selected scheme is
/// known. Custom headers can contain bearer tokens, cookies, or reverse-proxy
/// credentials, so they must not be exposed to the initial plaintext origin.
BaseOptions buildSchemeLessPlaintextHealthProbeOptions(String baseUrl) {
  return BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 2),
    receiveTimeout: const Duration(seconds: 2),
    followRedirects: false,
    validateStatus: (status) => true,
    headers: ConduitUserAgent.mergeHeaders(),
  );
}

/// A client for checking an address typed into an editor, through
/// [container]'s providers.
///
/// An address being edited is checked with the proxy cookie the server's
/// accounts keep there. An incomplete logout keeps that cookie off every
/// other client, and a check can outlast the editor into one. [cookieOf] is
/// the account that keeps it, when that isn't [config]'s own.
///
/// It goes out by [route] ([addressCheckRoute]).
ApiService buildAddressCheckApi(
  ProviderContainer container,
  ServerConfig config, {
  String? authToken,
  String? cookieOf,
  required AddressCheckRoute route,
}) => ApiService(
  routerFor: route.routerFor,
  serverConfig: config.copyWith(tailscaleRouting: route.routing),
  workerManager: container.read(workerManagerProvider),
  authToken: authToken,
  shouldSuppressCookieCustomHeader: logoutFenceSuppressesCookies(
    container.read,
    cookieOf ?? config.id,
  ),
);

/// How the check of an address goes out: the routing it names, and the
/// router that decides it (null: the app's own).
typedef AddressCheckRoute = ({
  ServerTailscaleRouting routing,
  TailscaleRouter Function()? routerFor,
});

/// How the check at [url] of an address of [serverId] goes out, edited from
/// [editedFrom] (none when added), to be saved with [routing].
///
/// An edit that changes neither the routing nor where the address is goes by
/// the app's own router, which knows what is saved at each request, whoever
/// saved it. Only an address the edit began from as Always is named so still:
/// its headers never go direct, even once another edit moved it away. One
/// left at Direct only is not held back for a list that can't be read, for
/// as long as it is saved so ([TailscaleRouter.forDirectOnly]). Any
/// other edit names its routing, by a router that has this address saved so
/// ([routerOnceSaved]). Without a [serverId] a new server is being signed in
/// to, by the app's own router.
AddressCheckRoute addressCheckRoute(
  ProviderContainer container,
  String url, {
  required String? serverId,
  required String? endpointId,
  required OpenWebUiEndpoint? editedFrom,
  required ServerTailscaleRouting routing,
}) {
  if (serverId == null) return (routing: routing, routerFor: null);
  if (editedFrom != null &&
      routing == editedFrom.tailscaleRouting &&
      openWebUiServerIdentityUrl(url) ==
          openWebUiServerIdentityUrl(editedFrom.url)) {
    return (
      routing: routing == ServerTailscaleRouting.always
          ? routing
          : ServerTailscaleRouting.auto,
      routerFor: routing == ServerTailscaleRouting.never
          ? () => container
                .read(tailscaleRouterProvider)
                .forDirectOnly(Uri.parse(url))
          : null,
    );
  }
  return (
    routing: routing,
    routerFor: () => routerOnceSaved(
      container.read,
      serverId: serverId,
      endpointId: endpointId,
      url: url,
      routing: routing,
    ),
  );
}

/// Throws the refusal that keeps a proxy's sign-in page at [url] shut: a web
/// view follows what is saved, never the edit being checked, and by host, so
/// beside any address saved as Always it opens only once Tailscale is
/// connected. [routing] is that of a server not saved yet, whose page is held
/// to it as if it were.
void refuseSignInPageOfAlways(
  ProviderContainer container,
  String url, {
  ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
}) {
  final uri = Uri.parse(url);
  final router = container.read(tailscaleRouterProvider);
  if (routing != ServerTailscaleRouting.always &&
      !router.alwaysHosts.contains(tailscaleHostKey(uri.host))) {
    return;
  }
  final reason = router.alwaysRefusalFor(
    uri,
    routing: ServerTailscaleRouting.always,
  );
  // A page turned away before may be let in now, and nothing else would ask.
  if (reason != null && reason != TailscaleRefusalReason.notAllowed) {
    throw TailscaleRouteRefused(reason, always: true, uri: uri);
  }
}

/// [url], typed without a scheme and so tried over http first, as the https
/// address its server redirects to on the same host; else [url] itself. The
/// probe carries no custom header, which may hold credentials. [routerFor] is
/// the check's own ([addressCheckRoute]).
Future<String> upgradeSchemeLessServerUrl(
  String url, {
  ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
  TailscaleRouter Function()? routerFor,
}) async {
  final original = Uri.parse(url);
  if (original.scheme != 'http') return url;
  final dio = Dio(buildSchemeLessPlaintextHealthProbeOptions(url));
  // The address is not saved yet, so its route is not among the router's.
  if (routing != ServerTailscaleRouting.auto || routerFor != null) {
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        applyTailscaleProxyToHttpClient(
          client,
          explicitOverride: routing,
          routerFor: routerFor,
        );
        return client;
      },
    );
  }
  try {
    final response = await dio.get('/health');
    HttpsOnlyOrigins.note(response);
    return _sameHostHttpsRedirect(
          original,
          statusCode: response.statusCode,
          location: response.headers.value('location'),
        ) ??
        url;
  } catch (error) {
    DebugLogger.log(
      'Scheme-less HTTPS canonicalization skipped: ${error.runtimeType}',
      scope: 'auth/connection',
    );
    return url;
  } finally {
    dio.close(force: true);
  }
}

String? _sameHostHttpsRedirect(
  Uri original, {
  required int? statusCode,
  required String? location,
}) {
  if (location == null || location.isEmpty) return null;
  if (!const {301, 302, 303, 307, 308}.contains(statusCode)) return null;
  final redirect = original.resolve(location);
  final host = networkHost(redirect.host.toLowerCase());
  if (redirect.scheme != 'https' || host != original.host.toLowerCase()) {
    return null;
  }
  final path = original.path == '/'
      ? ''
      : original.path.replaceFirst(RegExp(r'/+$'), '');
  return Uri(
    scheme: 'https',
    host: host,
    port: redirect.hasPort && redirect.port != 443 ? redirect.port : null,
    path: path,
  ).toString();
}
