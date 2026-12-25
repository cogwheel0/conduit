import 'package:riverpod/riverpod.dart';

import '../features/tailscale/models/tailscale_models.dart'
    show ServerTailscaleRouting;
import '../models/openwebui_registry.dart';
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
/// [endpointId] or as a new one; nothing is offered when the https address is
/// saved elsewhere. Without one a server is connected to, and one saved at
/// [address] is moved first ([moveSavedAddressToHttps]).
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
    if (!_mayRedirect(address.url)) return null;
    if (serverId != null) {
      final secure = Uri.parse(address.url).replace(scheme: 'https');
      final registry = await container
          .read(optimizedStorageServiceProvider)
          .getOpenWebUiRegistryStrict();
      if (_savedAt(registry, secure, but: (serverId, endpointId)) != null) {
        return null;
      }
    }
    final secure = await _redirectTarget(address.url, routeAt(address.url));
    if (secure == null) return null;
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

/// The server a password is for, as [httpsSignInAddressProvider] asks it.
typedef HttpsSignInServer = ({
  String url,
  ServerTailscaleRouting routing,
  bool selfSigned,
  bool headers,
});

/// The https address a password has to go to, where the http one of a server
/// redirects there; else null. With [HttpsSignInServer.headers] the redirect
/// may be a proxy's, to a page the headers pass: the address is named only once
/// Open WebUI answered there ([httpsAddressToOffer]).
final httpsSignInAddressProvider = FutureProvider.autoDispose
    .family<String?, HttpsSignInServer>((
      ref,
      server,
    ) async {
      try {
        if (!_mayRedirect(server.url)) return null;
        if (server.headers) {
          return await httpsAddressToOffer(
            ref.container,
            ServerConfig(
              id: '',
              name: '',
              url: server.url,
              tailscaleRouting: server.routing,
              allowSelfSignedCertificates: server.selfSigned,
            ),
          );
        }
        return await _redirectTarget(
          server.url,
          addressCheckRoute(
            ref.container,
            server.url,
            serverId: null,
            endpointId: null,
            editedFrom: null,
            routing: server.routing,
          ),
        );
      } catch (error) {
        DebugLogger.log(
          'https-sign-in-skipped: ${error.runtimeType}',
          scope: 'auth/connection',
        );
        return null;
      }
    }, retry: (_, _) => null);

/// Moves the saved server at [from], an http address, to [to], its https one,
/// checked and saved as an address changed in Settings is. Returns why it
/// stayed as it was; null once it is there.
///
/// Where that server has [to] too, it is asked there first. Where another one
/// has it, an account being added ([joining]) joins that one, and nothing
/// moves. Nor does it when [from] isn't saved.
///
/// Throws [HttpsMoveDeclined] when the user said no to one of the questions.
Future<ServerAddressFailure?> moveSavedAddressToHttps(
  ProviderContainer container, {
  required String from,
  required String to,
  required bool joining,
  required Future<bool> Function(Uri address) confirmSendingSession,
  required Future<bool> Function() confirmChangingInUse,
  required bool Function() stillWanted,
}) async {
  final registry = await container
      .read(optimizedStorageServiceProvider)
      .getOpenWebUiRegistryStrict();
  final saved = _savedAt(registry, Uri.parse(from));
  if (saved == null) return null;
  final (server, endpoint) = saved;
  if (_savedAt(registry, Uri.parse(to)) case (final other, final there)?) {
    if (other.id == server.id) {
      await editServerAddresses(
        container,
        server.id,
        (endpoints) => serverAddressesInOrder(endpoints, [there.id]),
      );
      return null;
    }
    return joining
        ? null
        : const ServerAddressProblemFailure(
            ServerAddressProblem.differentServer,
          );
  }
  final draft = ServerAddressDraft.of(endpoint)..url = to;
  switch (await checkServerAddressDraft(
    container,
    serverId: server.id,
    endpointId: endpoint.id,
    draft: draft,
  )) {
    case ServerAddressUnusable(:final failure):
      return failure;
    case ServerAddressBehindProxy():
      return const ServerAddressProblemFailure(
        ServerAddressProblem.needsSignIn,
      );
    case ServerAddressAnswered(:final config, :final sessionRevision):
      return switch (await saveVerifiedServerAddress(
        container,
        serverId: server.id,
        endpointId: endpoint.id,
        addedEndpointId: endpoint.id,
        label: draft.label,
        verified: config,
        editedFrom: endpoint,
        sessionRevision: sessionRevision,
        confirmSendingSession: confirmSendingSession,
        confirmChangingInUse: confirmChangingInUse,
        stillWanted: stillWanted,
        servesRedirect: true,
      )) {
        ServerAddressSaved() => null,
        ServerAddressNotSaved(problem: null) => throw const HttpsMoveDeclined(),
        ServerAddressNotSaved(:final problem?) => ServerAddressProblemFailure(
          problem,
        ),
      };
  }
}

/// The user kept a saved server at its http address.
final class HttpsMoveDeclined implements Exception {
  const HttpsMoveDeclined();
}

/// Whether [url] is one whose redirect to https is one to take: http, at the
/// default port. A port too large to be one throws as it is read.
bool _mayRedirect(String url) {
  final typed = Uri.parse(url);
  return typed.isScheme('http') && typed.port == 80;
}

/// Where [url] redirects on its host, at https and its default port.
Future<String?> _redirectTarget(String typed, AddressCheckRoute route) async {
  // A query or fragment is no part of a server's address.
  final url = typed.split(RegExp('[?#]')).first;
  final secure = await upgradeSchemeLessServerUrl(
    url,
    routing: route.routing,
    routerFor: route.routerFor,
  );
  return secure != url &&
          isCredentialSafeRedirectTarget(Uri.parse(url), Uri.parse(secure))
      ? secure
      : null;
}

/// The saved server, and its address, at [address], [but] the one being
/// edited.
(OpenWebUiServer, OpenWebUiEndpoint)? _savedAt(
  OpenWebUiRegistry registry,
  Uri address, {
  (String?, String?)? but,
}) {
  // What a server is told apart by; a query or fragment is no part of it.
  (String, String, int, String) place(Uri uri) => (
    uri.scheme,
    uri.host.toLowerCase(),
    uri.port,
    uri.path.replaceFirst(RegExp(r'/+$'), ''),
  );
  for (final server in registry.servers) {
    for (final endpoint in server.endpoints) {
      if ((server.id, endpoint.id) == but) continue;
      final saved = Uri.tryParse(endpoint.url);
      if (saved != null && place(saved) == place(address)) {
        return (server, endpoint);
      }
    }
  }
  return null;
}
