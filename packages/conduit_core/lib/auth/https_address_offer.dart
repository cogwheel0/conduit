import 'package:riverpod/riverpod.dart';

import '../features/tailscale/models/tailscale_models.dart'
    show ServerTailscaleRouting;
import '../models/openwebui_registry.dart';
import '../models/server_config.dart';
import '../models/server_names.dart';
import '../network/network_address.dart';
import '../network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins;
import '../providers/app_providers.dart' show optimizedStorageServiceProvider;
import '../providers/openwebui_route_resolver.dart';
import '../services/api_service.dart';
import '../services/optimized_storage_service.dart';
import '../utils/debug_logger.dart';
import 'openwebui_server_address.dart';

/// The https address to offer for [address], an http one whose server
/// redirects to https on the same host, at whatever port, once Open WebUI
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
/// [address] is moved first ([moveSavedAddressToHttps]). One typed without a
/// scheme ([typedScheme]) is offered none that it is taken to by itself
/// ([resolveServerAddressInput]).
Future<String?> httpsAddressToOffer(
  ProviderContainer container,
  ServerConfig address, {
  String? serverId,
  String? endpointId,
  bool typedScheme = true,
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
    final typed = Uri.parse(address.url);
    if (!typed.isScheme('http')) return null;
    final registry = serverId == null
        ? null
        : await container
              .read(optimizedStorageServiceProvider)
              .getOpenWebUiRegistryStrict();
    bool isSaved(Uri secure) =>
        registry != null &&
        _savedAt(registry, secure, but: (serverId, endpointId)) != null;
    if (_mayRedirect(address.url) && isSaved(typed.replace(scheme: 'https'))) {
      return null;
    }
    final secure = await _redirectTarget(address.url, routeAt(address.url));
    if (secure == null || isSaved(Uri.parse(secure))) return null;
    if (!typedScheme &&
        isCredentialSafeRedirectTarget(typed, Uri.parse(secure))) {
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

/// The server a password is for, as [httpsSignInAddressProvider] asks it.
typedef HttpsSignInServer = ({
  String url,
  ServerTailscaleRouting routing,
  bool selfSigned,
  bool headers,
  bool ldap,
});

/// The https address a password has to go to, where the http one of a server
/// redirects there; else null. The same answer as the client's own as a
/// password is sent ([ApiService.httpsForSignIn]), so the fields are there
/// exactly when it would send one. Nobody asked for anything yet, so the
/// server's headers stay here ([HttpsSignInServer.headers] says there are
/// some), and whether https can be used is found as the address is moved
/// there, over https ([moveSavedAddressToHttps]).
final httpsSignInAddressProvider = FutureProvider.autoDispose
    .family<String?, HttpsSignInServer>((ref, server) async {
      ApiService? api;
      try {
        if (!Uri.parse(server.url).isScheme('http')) return null;
        final asking = api = buildAddressCheckApi(
          ref.container,
          ServerConfig(
            id: '',
            name: '',
            // A query or fragment is no part of a server's address.
            url: server.url.split(RegExp('[?#]')).first,
            allowSelfSignedCertificates: server.selfSigned,
          ),
          route: addressCheckRoute(
            ref.container,
            server.url,
            serverId: null,
            endpointId: null,
            editedFrom: null,
            routing: server.routing,
          ),
        );
        return await asking.httpsForSignIn(
          ldap: server.ldap,
          hasHeaders: server.headers,
        );
      } catch (error) {
        DebugLogger.log(
          'https-sign-in-skipped: ${error.runtimeType}',
          scope: 'auth/connection',
        );
        return null;
      } finally {
        api?.dispose();
      }
    }, retry: (_, _) => null);

/// A move to https as it began: see [beginHttpsMove].
final class HttpsMove {
  const HttpsMove._(this.server, this.joining, this.from);

  final ServerConfig server;
  final bool joining;

  /// The saved address that moves; null when there is none.
  final AddressAtStart? from;
}

/// Begins to move the saved address that [server] is reached at, an http one,
/// to https. Before anything is asked, the user or the server: only this
/// address moves, for this account, as it is now.
///
/// [server] is an account's connection, or with [joining] that of one being
/// added, which is saved nowhere: then it is the saved address reached exactly
/// so, headers included, as two servers can share a URL.
Future<HttpsMove> beginHttpsMove(
  ProviderContainer container, {
  required ServerConfig server,
  required bool joining,
}) async {
  final storage = container.read(optimizedStorageServiceProvider);
  final registry = await storage.getOpenWebUiRegistryStrict();
  final inUse = storage.endpointSelection;
  final account = registry.account(server.id);
  final reached = account == null && !joining
      ? null
      : _reachedAs(
          registry.servers.where(
            (saved) => account == null || saved.id == account.serverId,
          ),
          server,
          inUse,
        );
  return HttpsMove._(server, joining, switch (reached) {
    (final saved, final endpoint) => AddressAtStart(
      serverId: saved.id,
      endpoint: endpoint,
      inUse: saved.selectedEndpoint(inUse[saved.id]).id == endpoint.id,
      accountId: account?.id,
    ),
    null => null,
  });
}

/// Moves the address [move] began with to [to], its https one, checked and
/// saved as an address changed in Settings is. Returns why it stayed as it was;
/// null once it is there. With no address saved for an account being added,
/// nothing moves.
///
/// Where that server is reached at [to] too, with the same settings, it is used
/// there from now on, once that was checked. Where another one is reached there
/// exactly so, an account being added joins that one, and nothing moves.
///
/// It is written at once, or nothing is: with the account gone, another address
/// in use, or the one that moves reached otherwise since [move] began, that is a
/// [ServerAddressProblem.serverMissing].
///
/// The headers and client certificate of the address go along as [to] is
/// checked, so one that may not have them ([isCredentialSafeRedirectTarget]) is
/// asked about before that, not only before the session goes there
/// ([confirmSendingSession]).
///
/// A reply arriving through the address in use ([replyArrives]) is asked about
/// first, and again when one began before the write. Throws [HttpsMoveDeclined]
/// when the user said no to one of the questions, or left.
Future<ServerAddressFailure?> moveSavedAddressToHttps(
  ProviderContainer container,
  HttpsMove move, {
  required String to,
  required Future<bool> Function(Uri address) confirmSendingSession,
  required Future<bool> Function() confirmChangingInUse,
  required bool Function() replyArrives,
  required bool Function() stillWanted,
}) async {
  const changed = ServerAddressProblemFailure(
    ServerAddressProblem.serverMissing,
  );
  final HttpsMove(:server, :joining, from: start) = move;
  final storage = container.read(optimizedStorageServiceProvider);
  final registry = await storage.getOpenWebUiRegistryStrict();
  if (!stillWanted()) throw const HttpsMoveDeclined();
  if (start == null) return joining ? null : changed;
  final inUse = storage.endpointSelection;
  final saved = registry.server(start.serverId);
  if (saved == null || !start.holdsIn(registry, inUse)) return changed;
  final endpoint = start.endpoint;
  final atHttps = server.copyWith(url: to);
  if (_reachedAs([saved], atHttps, inUse) case (_, final there)?) {
    final check = await checkServerAddressDraft(
      container,
      serverId: saved.id,
      endpointId: there.id,
      draft: ServerAddressDraft.of(there),
      accountId: server.id,
    );
    switch (check) {
      case ServerAddressUnusable(:final failure):
        return failure;
      case ServerAddressBehindProxy():
        return const ServerAddressProblemFailure(
          ServerAddressProblem.needsSignIn,
        );
      case ServerAddressAnswered():
    }
    final used = await _untilNoReplyIsCut(
      () => _useInstead(
        container,
        start,
        there,
        confirmChangingInUse: confirmChangingInUse,
        replyArrives: replyArrives,
        stillWanted: stillWanted,
      ),
    );
    return used ? null : changed;
  }
  if (_allReachedAs(registry.servers, atHttps).firstOrNull case (
    final other,
    _,
  )?) {
    return joining
        ? null
        : ServerAddressProblemFailure(
            ServerAddressProblem.savedOnAnotherServer,
            savedAs: serverDisplayName(other, others: registry.servers),
          );
  }
  final draft = ServerAddressDraft.of(endpoint)..url = to;
  var maySend = false;
  Future<bool> maySendTo(Uri address) async =>
      maySend = maySend || await confirmSendingSession(address);
  if (draft.headers.isNotEmpty || draft.hasMutualTlsInput) {
    final address = Uri.parse(to);
    if (!isCredentialSafeRedirectTarget(Uri.parse(endpoint.url), address)) {
      if (!await maySendTo(address) || !stillWanted()) {
        throw const HttpsMoveDeclined();
      }
    }
  }
  final check = await checkServerAddressDraft(
    container,
    serverId: saved.id,
    endpointId: endpoint.id,
    draft: draft,
  );
  switch (check) {
    case ServerAddressUnusable(:final failure):
      return failure;
    case ServerAddressBehindProxy():
      return const ServerAddressProblemFailure(
        ServerAddressProblem.needsSignIn,
      );
    case ServerAddressAnswered(:final config, :final sessionRevision):
      final outcome = await _untilNoReplyIsCut(
        () => saveVerifiedServerAddress(
          container,
          serverId: saved.id,
          endpointId: endpoint.id,
          addedEndpointId: endpoint.id,
          label: draft.label,
          verified: config,
          editedFrom: endpoint,
          sessionRevision: sessionRevision,
          confirmSendingSession: maySendTo,
          confirmChangingInUse: confirmChangingInUse,
          replyArrives: replyArrives,
          stillWanted: stillWanted,
          start: start,
          servesRedirect: true,
        ),
      );
      return switch (outcome) {
        ServerAddressSaved() => null,
        ServerAddressNotSaved(problem: null) => throw const HttpsMoveDeclined(),
        ServerAddressNotSaved(:final problem?, :final savedAs) =>
          ServerAddressProblemFailure(problem, savedAs: savedAs),
      };
  }
}

/// The https address saved beside the http one [move] began with, on its host
/// and with the same settings; null when there is none. One at the default port
/// comes before others.
Future<String?> savedHttpsAddress(
  ProviderContainer container,
  HttpsMove move,
) async {
  final HttpsMove(:server, :from) = move;
  final http = Uri.parse(server.url);
  if (from == null || !http.isScheme('http')) return null;
  final storage = container.read(optimizedStorageServiceProvider);
  final registry = await storage.getOpenWebUiRegistryStrict();
  final saved = registry.server(from.serverId);
  if (saved == null) return null;
  final secure = '${http.replace(scheme: 'https', port: 443)}';
  final beside = [
    for (final endpoint in saved.endpoints)
      if (Uri.tryParse(endpoint.url) case final url?
          when url.isScheme('https') &&
              sameServerAddress('${url.replace(port: 443)}', secure) &&
              endpoint.carries(server.copyWith(url: endpoint.url)))
        endpoint.url,
  ];
  return beside.where((url) => Uri.parse(url).port == 443).firstOrNull ??
      beside.firstOrNull;
}

/// Where the http address [move] began with sends its requests on, at https on
/// its host and whatever port, or else where it did last, or where it sends a
/// sign-in; null when none of them says so. Asked now, with nothing of the
/// user's. [moveSavedAddressToHttps] asks before anything of theirs goes to
/// another port.
Future<String?> httpsAddressSentOnTo(
  ProviderContainer container,
  HttpsMove move,
) async {
  final HttpsMove(:server, :from) = move;
  if (from == null || !Uri.parse(server.url).isScheme('http')) return null;
  final url = server.url.split(RegExp('[?#]')).first;
  final (:routing, :routerFor) = addressCheckRoute(
    container,
    url,
    serverId: from.serverId,
    endpointId: from.endpoint.id,
    editedFrom: from.endpoint,
    routing: server.tailscaleRouting,
  );
  final to = await upgradeSchemeLessServerUrl(
    url,
    routing: routing,
    routerFor: routerFor,
  );
  if (to != url) return to;
  if (HttpsOnlyOrigins.httpsOf(url) case final last?) return last;
  for (final ldap in [false, true]) {
    final asking = httpsSignInAddressProvider((
      url: url,
      routing: server.tailscaleRouting,
      selfSigned: server.allowSelfSignedCertificates,
      headers: server.customHeaders.isNotEmpty,
      ldap: ldap,
    ));
    final kept = container.listen(asking, (_, _) {});
    try {
      if (await container.read(asking.future) case final there?) return there;
    } finally {
      kept.close();
    }
  }
  return null;
}

/// The https address to use in place of the http one [move] began with: the one
/// saved beside it, or where its server sends requests on to; null with neither.
Future<String?> httpsAddressInItsPlace(
  ProviderContainer container,
  HttpsMove move,
) async =>
    await savedHttpsAddress(container, move) ??
    await httpsAddressSentOnTo(container, move);

/// Uses the server of [start] at its address [there] from now on, and puts that
/// first. False, with nothing changed, when either is another by now.
Future<bool> _useInstead(
  ProviderContainer container,
  AddressAtStart start,
  OpenWebUiEndpoint there, {
  required Future<bool> Function() confirmChangingInUse,
  required bool Function() replyArrives,
  required bool Function() stillWanted,
}) async {
  bool leavesAddressInUse() {
    final route = container.read(openWebUiRouteResolverProvider);
    return route.serverId == start.serverId && route.endpointId != there.id;
  }

  if (leavesAddressInUse() && !await confirmChangingInUse()) {
    throw const HttpsMoveDeclined();
  }
  final outcome = await container
      .read(optimizedStorageServiceProvider)
      .moveServerAddress(
        start,
        use: there,
        edit: (endpoints) => serverAddressesInOrder(endpoints, [there.id]),
        // Asked in the write, with nothing awaited between.
        atWrite: (_, _) {
          if (!stillWanted()) throw const HttpsMoveDeclined();
          if (leavesAddressInUse() && replyArrives()) {
            throw const ServerAddressReplyArriving();
          }
        },
      );
  if (outcome != AddressMoveOutcome.moved) return false;
  await reloadAfterRoutesEdited(
    container,
    start.serverId,
    endpointId: there.id,
  );
  return true;
}

/// [save], from its questions on again when a reply began before it wrote.
Future<T> _untilNoReplyIsCut<T>(Future<T> Function() save) async {
  while (true) {
    try {
      return await save();
    } on ServerAddressReplyArriving {
      continue;
    }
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

/// Where [typed] redirects on its host, at https.
Future<String?> _redirectTarget(String typed, AddressCheckRoute route) async {
  // A query or fragment is no part of a server's address.
  final url = typed.split(RegExp('[?#]')).first;
  final secure = await upgradeSchemeLessServerUrl(
    url,
    routing: route.routing,
    routerFor: route.routerFor,
  );
  return secure == url ? null : secure;
}

/// The saved server, and its address, at [address], [but] the one being
/// edited.
(OpenWebUiServer, OpenWebUiEndpoint)? _savedAt(
  OpenWebUiRegistry registry,
  Uri address, {
  (String?, String?)? but,
}) {
  for (final server in registry.servers) {
    for (final endpoint in server.endpoints) {
      if ((server.id, endpoint.id) == but) continue;
      if (sameServerAddress(endpoint.url, '$address')) {
        return (server, endpoint);
      }
    }
  }
  return null;
}

/// The one of [_allReachedAs]; null when it is none, or not clear of which
/// server. One that is saved twice for a server is the one [inUse], by server,
/// or else the first.
(OpenWebUiServer, OpenWebUiEndpoint)? _reachedAs(
  Iterable<OpenWebUiServer> servers,
  ServerConfig config,
  Map<String, String> inUse,
) {
  final all = _allReachedAs(servers, config);
  if (all.map((one) => one.$1.id).toSet().length != 1) return null;
  final server = all.first.$1;
  final used = server.selectedEndpoint(inUse[server.id]).id;
  return all.firstWhere((one) => one.$2.id == used, orElse: () => all.first);
}

/// Those of [servers], and their addresses, that [config] reaches: at the same
/// place, with the same headers, trust, client certificate and routing.
List<(OpenWebUiServer, OpenWebUiEndpoint)> _allReachedAs(
  Iterable<OpenWebUiServer> servers,
  ServerConfig config,
) => [
  for (final server in servers)
    for (final endpoint in server.endpoints)
      if (sameServerAddress(endpoint.url, config.url) &&
          endpoint.carries(config.copyWith(url: endpoint.url)))
        (server, endpoint),
];

/// Whether both are one address of a server, however written, an international
/// name included; a query or fragment is no part of it.
bool sameServerAddress(String url, String other) {
  (String, String, int, String) place(Uri uri) => (
    uri.scheme,
    networkHost(uri.host).toLowerCase(),
    uri.port,
    uri.path.replaceFirst(RegExp(r'/+$'), ''),
  );
  final (one, two) = (Uri.tryParse(url), Uri.tryParse(other));
  return one != null && two != null && place(one) == place(two);
}
