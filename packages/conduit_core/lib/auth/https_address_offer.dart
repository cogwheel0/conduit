import 'package:riverpod/riverpod.dart';

import '../models/openwebui_registry.dart';
import '../models/server_config.dart';
import '../providers/app_providers.dart' show optimizedStorageServiceProvider;
import '../providers/openwebui_route_resolver.dart';
import '../services/api_service.dart';
import '../utils/debug_logger.dart';
import 'openwebui_address_check.dart';
import 'openwebui_server_address.dart';

/// The https address to offer for [address], an http one whose server
/// redirects to https on the same host and default port, once Open WebUI
/// answered there; else null. Over http each request sends the session and
/// the headers in the clear before the redirect, and only a read follows it:
/// whatever is sent (a sign-in, a message) fails, and pictures, which carry
/// headers to one origin only, don't load.
///
/// Nothing is saved: the UI asks, and an accepted address goes through the
/// same check and save as one typed.
///
/// [savedAs] is the address as saved, when [address] is one of [serverId]'s
/// ([endpointId]). While it is in use, https has to know its account too: the
/// session goes there with every request's redirect anyway. No other session
/// is sent; saving asks for that one.
Future<String?> httpsAddressToOffer(
  ProviderContainer container,
  ServerConfig address, {
  String? serverId,
  String? endpointId,
  OpenWebUiEndpoint? savedAs,
}) async {
  AddressCheckRoute routeAt(String url) => addressCheckRoute(
    container,
    url,
    serverId: serverId,
    endpointId: endpointId,
    editedFrom: savedAs,
    routing: address.tailscaleRouting,
  );
  ApiService? api;
  try {
    // Not even asked: no redirect of it is one to take. A port too large to
    // be one throws as it is read.
    final typed = Uri.parse(address.url);
    if (!typed.isScheme('http') || typed.port != 80) return null;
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
    final config = address.copyWith(
      url: secure,
      // A proxy's cookie was issued to the http address.
      customHeaders: {
        for (final entry in address.customHeaders.entries)
          if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
      },
    );
    final check = api = buildAddressCheckApi(
      container,
      config,
      route: routeAt(secure),
    );
    if (await check.verifyAndGetConfig() == null) return null;
    if (serverId == null || endpointId == null || savedAs == null) {
      return secure;
    }

    final storage = container.read(optimizedStorageServiceProvider);
    final registry = await storage.getOpenWebUiRegistryStrict();
    final offered = openWebUiServerIdentityUrl(secure);
    if (registry.servers
        .expand((server) => server.endpoints)
        .any((saved) => openWebUiServerIdentityUrl(saved.url) == offered)) {
      return null;
    }
    if (openWebUiServerIdentityUrl(savedAs.url) !=
            openWebUiServerIdentityUrl(address.url) ||
        !isServerAddressInUse(
          container.read(openWebUiRouteResolverProvider),
          serverId: serverId,
          endpointId: endpointId,
        )) {
      return secure;
    }
    final (:found, activeAccountId: _) = await checkSavedServerAddress(
      container,
      registry: registry,
      serverId: serverId,
      address: secure,
      onlyAccountId: await storage.getEffectiveActiveServerId(),
      confirmSendingSession: (_) async => true,
      userAt: (_, token) async {
        final signedIn = buildAddressCheckApi(
          container,
          config,
          authToken: token,
          route: routeAt(secure),
        );
        try {
          final user = await signedIn.getCurrentUser(
            suppressAuthFailureNotification: true,
          );
          return user.id;
        } finally {
          signedIn.dispose();
        }
      },
    );
    return switch (found.result) {
      OpenWebUiAddressCheck.sameServer ||
      OpenWebUiAddressCheck.nothingToProtect => secure,
      _ => null,
    };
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
