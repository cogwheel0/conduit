import 'dart:io' show HttpClient;

import 'package:dio/dio.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:riverpod/riverpod.dart';

import '../features/tailscale/models/tailscale_models.dart';
import '../features/tailscale/providers/tailscale_overrides_sync.dart'
    show readOpenWebUiSavedAddresses, routerOnceSaved;
import '../features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter, applyTailscaleProxyToHttpClient;
import '../models/server_config.dart';
import '../network/conduit_user_agent.dart';
import '../providers/openwebui_route_resolver.dart'
    show logoutFenceSuppressesCookies;
import '../providers/storage_providers.dart';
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
/// other client, and a check can outlast the editor into one.
///
/// [routerFor] routes it ([addressCheckRouters]).
ApiService buildAddressCheckApi(
  ProviderContainer container,
  ServerConfig config, {
  String? authToken,
  TailscaleRouter Function()? routerFor,
}) => ApiService(
  routerFor: routerFor,
  serverConfig: config,
  workerManager: container.read(workerManagerProvider),
  authToken: authToken,
  shouldSuppressCookieCustomHeader: logoutFenceSuppressesCookies(
    container.read,
  ),
);

/// What routes the check of an address of [serverId] about to be saved with
/// [routing], in place of [endpointId] or as a new one, by the URL it is
/// checked at: the app's router as if it were saved already
/// ([routerOnceSaved]). The app's own follows an Automatic address as it is
/// saved now. Without a [serverId] a new server is being signed in to, by the
/// app's own router (null). Throws when the saved addresses cannot be read.
Future<TailscaleRouter Function()? Function(String url)> addressCheckRouters(
  ProviderContainer container, {
  required String? serverId,
  required String? endpointId,
  required ServerTailscaleRouting routing,
}) async {
  if (serverId == null) return (_) => null;
  // Not the provider's future: with nothing listening, it may never answer.
  final addresses = await readOpenWebUiSavedAddresses(
    container.read(optimizedStorageServiceProvider),
  );
  return (url) =>
      () => routerOnceSaved(
        container.read,
        serverId: serverId,
        endpointId: endpointId,
        url: url,
        routing: routing,
        addresses: addresses,
      );
}

/// [url], typed without a scheme and so tried over http first, as the https
/// address its server redirects to on the same host; else [url] itself. The
/// probe carries no custom header, which may hold credentials. [routerFor] is
/// the check's own ([addressCheckRouters]).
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
  if (redirect.scheme != 'https' ||
      redirect.host.toLowerCase() != original.host.toLowerCase()) {
    return null;
  }
  final path = original.path == '/'
      ? ''
      : original.path.replaceFirst(RegExp(r'/+$'), '');
  return Uri(
    scheme: 'https',
    host: redirect.host,
    port: redirect.hasPort && redirect.port != 443 ? redirect.port : null,
    path: path,
  ).toString();
}
