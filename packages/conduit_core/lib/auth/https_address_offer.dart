import 'package:riverpod/riverpod.dart';

import '../models/server_config.dart';
import '../providers/app_providers.dart' show optimizedStorageServiceProvider;
import '../services/api_service.dart';
import '../utils/debug_logger.dart';
import 'openwebui_server_address.dart';

/// The https address to offer for [address], an http one whose server
/// redirects to https on the same host and default port, once Open WebUI
/// answered there; else null. Over http each request sends the session and
/// the headers in the clear before the redirect, and only a read follows it:
/// whatever is sent (a sign-in, a message) fails, and pictures, which carry
/// headers to one origin only, don't load.
///
/// Nothing of the user's goes out for it, no session, header or client
/// certificate, so a server that answers nobody without is offered nothing.
/// Nor is anything saved: the UI asks, and an accepted address goes through
/// the same check and save as one typed, which ask whose it is.
///
/// [serverId] is the saved server [address] is for, in place of its address
/// [endpointId] or as a new one. Without one a server is connected to: nothing
/// is offered for an address saved already, as the account would join a second
/// server at its https one. That address is changed where it is saved.
Future<String?> httpsAddressToOffer(
  ProviderContainer container,
  ServerConfig address, {
  String? serverId,
  String? endpointId,
}) async {
  AddressCheckRoute routeAt(String url) => addressCheckRoute(
    container,
    url,
    serverId: serverId,
    endpointId: endpointId,
    editedFrom: null,
    routing: address.tailscaleRouting,
  );
  ApiService? api;
  try {
    // Not even asked: no redirect of it is one to take. A port too large to
    // be one throws as it is read.
    final typed = Uri.parse(address.url);
    if (!typed.isScheme('http') || typed.port != 80) return null;
    final saved = serverId == null ? typed : typed.replace(scheme: 'https');
    if (await _isSaved(container, saved, but: (serverId, endpointId))) {
      return null;
    }
    final plain = routeAt(address.url);
    final secure = await upgradeSchemeLessServerUrl(
      address.url,
      routing: plain.routing,
      routerFor: plain.routerFor,
    );
    if (secure == address.url ||
        !isCredentialSafeRedirectTarget(typed, Uri.parse(secure))) {
      return null;
    }
    final check = api = buildAddressCheckApi(
      container,
      // Its trust and its routing alone.
      address.copyWith(
        url: secure,
        apiKey: null,
        customHeaders: const {},
        mtlsCertificateChainPem: null,
        mtlsPrivateKeyPem: null,
        mtlsPrivateKeyPassword: null,
      ),
      route: routeAt(secure),
    );
    return await check.verifyAndGetConfig() == null ? null : secure;
  } catch (error) {
    DebugLogger.log(
      'https-offer-skipped: ${error.runtimeType}',
      scope: 'auth/connection',
    );
    return null;
  } finally {
    api?.dispose();
  }
}

/// Whether [address] is one of a saved server's, [but] the one being edited.
Future<bool> _isSaved(
  ProviderContainer container,
  Uri address, {
  required (String?, String?) but,
}) async {
  // What a server is told apart by; a query or fragment is no part of it.
  (String, String, int, String) place(Uri uri) => (
    uri.scheme,
    uri.host.toLowerCase(),
    uri.port,
    uri.path.replaceFirst(RegExp(r'/+$'), ''),
  );
  final registry = await container
      .read(optimizedStorageServiceProvider)
      .getOpenWebUiRegistryStrict();
  return registry.servers
      .expand(
        (server) => server.endpoints.where(
          (endpoint) => (server.id, endpoint.id) != but,
        ),
      )
      .map((endpoint) => Uri.tryParse(endpoint.url))
      .any((saved) => saved != null && place(saved) == place(address));
}
