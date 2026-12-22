import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/oidc/oidc.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/oauth_login_probe.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

/// The Open WebUI OAuth providers a browser sign-in works with: those whose
/// token exchange takes an access token issued to Conduit's own client.
/// GitHub and Feishu stay with the in-app sign-in.
typedef _RotationKey = ({String issuer, String clientId, String refreshToken});

const Set<String> browserSignInProviders = {'oidc', 'microsoft', 'google'};

/// The client ID the settings start with: the one the admin guide suggests
/// registering for Conduit.
const String browserSignInDefaultClientId = 'conduit';

/// The settings a server being added gets when browser sign-in is turned on
/// before its first sign-in: [clientId] (or the default) under the first of
/// [backendConfig]'s providers that can sign in through the browser. Null
/// when browser sign-in can't be set up there ([browserSignInAvailabilityFor]).
BrowserSignInConfig? browserSignInConfigForNewServer({
  required BrowserAuthPort port,
  required BackendConfig backendConfig,
  String clientId = '',
}) {
  final availability = browserSignInAvailabilityFor(
    port: port,
    backendConfig: backendConfig,
  );
  if (!availability.browserSupported ||
      !availability.serverSupported ||
      availability.providers.isEmpty) {
    return null;
  }
  final id = clientId.trim();
  return BrowserSignInConfig(
    provider: availability.providers.first,
    clientId: id.isEmpty ? browserSignInDefaultClientId : id,
  );
}

/// The first Open WebUI release with token exchange.
const String browserSignInMinimumServerVersion = '0.8.0';

/// Which of [providers] can sign in through the system browser, in the order
/// the server lists them.
List<String> browserSignInEligibleProviders(OAuthProviders providers) => [
  for (final provider in providers.enabledProviders)
    if (browserSignInProviders.contains(provider)) provider,
];

/// Whether a server reporting [version] has token exchange. An unknown
/// version counts as one that has.
bool browserSignInServerSupported(String? version) =>
    ServerVersionCompat.isAtLeast(version, browserSignInMinimumServerVersion);

/// Whether a browser sign-in can be set up for a server: [port] has a system
/// browser, and [backendConfig], when known, is recent enough and has an
/// eligible provider ([browserSignInEligibleProviders]).
typedef BrowserSignInAvailability = ({
  bool browserSupported,
  bool serverSupported,
  List<String> providers,
});

BrowserSignInAvailability browserSignInAvailabilityFor({
  required BrowserAuthPort port,
  BackendConfig? backendConfig,
}) => (
  browserSupported: port.isSupported,
  serverSupported: browserSignInServerSupported(backendConfig?.version),
  providers: backendConfig == null
      ? const <String>[]
      : browserSignInEligibleProviders(backendConfig.oauthProviders),
);

/// Whether an Open WebUI session [token] should be renewed before it is
/// used again: it expires within ten minutes, or within the last tenth of
/// its lifetime. A token that does not say when it expires is left alone.
bool browserSessionNeedsRenewal(String token, {DateTime? now}) {
  final claims = jwtClaims(token);
  final exp = claims?['exp'];
  if (exp is! num) return false;
  final current = (now ?? clock.now()).millisecondsSinceEpoch / 1000;
  final remaining = exp - current;
  if (remaining <= 600) return true;
  final iat = claims?['iat'];
  if (iat is num && exp > iat) return remaining <= (exp - iat) / 10;
  return false;
}

/// Whether an Open WebUI session [token] has expired. One that does not say
/// when it expires has not.
bool browserSessionExpired(String token, {DateTime? now}) {
  final exp = jwtClaims(token)?['exp'];
  if (exp is! num) return false;
  return exp <= (now ?? clock.now()).millisecondsSinceEpoch / 1000;
}

/// Whether [a] and [b] are the same browser sign-in settings, the issuer
/// compared as [normalizeBrowserSignInIssuer] puts it.
bool browserSignInConfigsMatch(BrowserSignInConfig a, BrowserSignInConfig? b) {
  if (b == null || a.provider != b.provider || a.clientId != b.clientId) {
    return false;
  }
  final issuerA = a.issuer;
  final issuerB = b.issuer;
  if (issuerA == null || issuerB == null) return issuerA == issuerB;
  return normalizeBrowserSignInIssuer(issuerA) ==
      normalizeBrowserSignInIssuer(issuerB);
}

/// What a browser sign-in got from the identity provider, for Open WebUI's
/// token exchange: the access token, held in memory only, and what the
/// account keeps to renew the sign-in later.
@immutable
final class BrowserSignInGrant {
  const BrowserSignInGrant({
    required this.serverId,
    required this.provider,
    required this.clientId,
    required this.issuer,
    this.enteredIssuer,
    required this.tokenEndpoint,
    this.revocationEndpoint,
    required this.accessToken,
    this.refreshToken,
    this.scope = '',
    this.subject,
  });

  /// The registry server of the account signing in.
  final String serverId;
  final String provider;
  final String clientId;
  final String issuer;

  /// The issuer the settings named, as entered
  /// ([BrowserSignInSession.enteredIssuer]).
  final String? enteredIssuer;
  final Uri tokenEndpoint;
  final Uri? revocationEndpoint;

  /// For Open WebUI's token exchange, and nothing else. Never stored.
  final String accessToken;

  /// Null when the identity provider issued none: the sign-in then cannot
  /// be renewed, and is saved as a plain SSO sign-in.
  final String? refreshToken;
  final String scope;

  /// The identity provider's user, when its ID token named one.
  final String? subject;

  /// What the account keeps once Open WebUI signed it in as [owuiUserId];
  /// null without a refresh token.
  BrowserSignInSession? session({required String owuiUserId}) {
    final refresh = refreshToken;
    if (refresh == null || refresh.isEmpty) return null;
    return BrowserSignInSession(
      serverId: serverId,
      provider: provider,
      clientId: clientId,
      issuer: issuer,
      enteredIssuer: enteredIssuer,
      tokenEndpoint: tokenEndpoint.toString(),
      revocationEndpoint: revocationEndpoint?.toString(),
      refreshToken: refresh,
      scope: scope,
      owuiUserId: owuiUserId,
      subject: subject,
    );
  }

  @override
  String toString() => 'BrowserSignInGrant($provider, <redacted>)';
}

/// Open WebUI's answer to a token exchange that did not fail: a session, or
/// a second step to take before one (Open WebUI 0.12 two-step verification).
sealed class BrowserSignInAnswer {
  const BrowserSignInAnswer();
}

final class BrowserSignInSessionToken extends BrowserSignInAnswer {
  const BrowserSignInSessionToken(this.token);

  final String token;

  @override
  String toString() => 'BrowserSignInSessionToken(<redacted>)';
}

final class BrowserSignInSecondStep extends BrowserSignInAnswer {
  const BrowserSignInSecondStep(this.challenge);

  final OpenWebUiTwoStepChallenge challenge;

  @override
  String toString() => 'BrowserSignInSecondStep(${challenge.kind.name})';
}

/// A renewed Open WebUI session, and the account's session it was renewed
/// with, its refresh token already saved if the provider rotated it.
typedef BrowserSignInRenewal = ({String token, BrowserSignInSession session});

/// What the Test button found out about a server's browser sign-in settings.
@immutable
final class BrowserSignInDiagnosis {
  const BrowserSignInDiagnosis({
    this.issuer,
    this.discoveryFailure,
    this.exchangeFailure,
  });

  /// The identity provider found, when one was.
  final String? issuer;

  /// Why the identity provider was not found; null when it was.
  final BrowserSignInFailure? discoveryFailure;

  /// Why Open WebUI's token exchange would refuse a sign-in; null when it is
  /// on and checks tokens with the provider.
  /// [BrowserSignInFailure.cannotDetermineClient] means it only trusts listed
  /// clients, and this provider has no introspection to tell its tokens
  /// apart with. With a provider that has one, whether the list lets Conduit
  /// in shows only at a real sign-in.
  final BrowserSignInFailure? exchangeFailure;

  bool get ready => discoveryFailure == null && exchangeFailure == null;

  @override
  String toString() =>
      'BrowserSignInDiagnosis(discovery: ${discoveryFailure?.name ?? 'ok'}, '
      'exchange: ${exchangeFailure?.name ?? 'ok'})';
}

/// A browser sign-in session to revoke, and the address its account was
/// reached through, whose TLS settings an identity provider on exactly that
/// origin shares.
typedef BrowserSessionRevocation = ({
  BrowserSignInSession session,
  ServerConfig? route,
});

/// Builds the client for one sign-in's requests to its identity provider;
/// [route] is the Open WebUI address in use, whose TLS settings an identity
/// provider on exactly its origin shares.
typedef OidcHttpFactory = OidcHttp Function(ServerConfig? route);

/// Signs in through the system browser: Conduit's own authorization-code
/// sign-in with PKCE at the identity provider Open WebUI uses, whose access
/// token Open WebUI's token exchange (0.8 and later) trades for a session.
/// The refresh token it comes with renews that session later, without the
/// browser.
///
/// Holds no auth state: the auth state manager decides which account signs
/// in, and commits what this returns.
class BrowserSignInService {
  BrowserSignInService({
    required BrowserAuthPort port,
    OidcHttpFactory? http,
    Random? random,
    this.revocationTimeout = const Duration(seconds: 4),
  }) : _port = port,
       _http = http ?? ((route) => OidcHttp(route: route)),
       _random = random;

  final BrowserAuthPort _port;
  final OidcHttpFactory _http;
  final Random? _random;
  final Duration revocationTimeout;

  /// Renewals in flight, by account: a second caller joins the first rather
  /// than spending the refresh token again.
  final Map<String, Future<BrowserSignInRenewal>> _renewals = {};

  /// Renewals past every hold, by account, until they end: what a hold
  /// waits for. One still waiting for a hold is not (each would wait on the
  /// other).
  final Map<String, Future<void>> _runningFor = {};

  /// Holds on renewals not yet let go, by account ([holdRenewals]): each
  /// counts, however they overlap, a bounded one let go first included.
  final Map<String, Set<Future<void>>> _holds = {};

  /// Every hold of [accountId] now, ended; null when there is none.
  Future<void>? _heldBy(String accountId) {
    final held = _holds[accountId];
    return held == null ? null : Future.wait(held);
  }

  /// Rotations the identity provider made that could not be saved, by the
  /// refresh token each spent: the session that stores that one renews with
  /// the rotation's now. By token, not account, so the rotation goes where
  /// a merge moves its session, and ends where the session ends
  /// ([revokeEnded]).
  final Map<_RotationKey, BrowserSignInSession> _unsavedRotations = {};

  /// [_unsavedRotations]' key for the rotation of [spent]: a refresh token
  /// means something only to the client and provider that issued it, as
  /// its provider's own document named the provider.
  static _RotationKey _rotationKey(BrowserSignInSession spent) => (
    issuer: spent.issuer,
    clientId: spent.clientId,
    refreshToken: spent.refreshToken,
  );

  bool get isSupported => _port.isSupported;

  /// Ends the browser sign-in in progress, if any, as cancelled: the
  /// [authorize] waiting on it returns null.
  Future<void> cancel() => _port.cancel();

  /// Runs [action] while no renewal of [accountIds] runs.
  ///
  /// Waits for the renewals of those accounts already running, which have
  /// spent their refresh tokens and save the rotated ones before they end;
  /// a renewal asked for meanwhile waits until [action] is done, and then
  /// finds whatever [action] left. For anything that reads an account's
  /// session to move, replace or revoke it.
  ///
  /// [action] must not wait for a renewal of those accounts, which would
  /// wait for it in turn.
  Future<T> holdRenewals<T>(
    Iterable<String> accountIds,
    Future<T> Function() action,
  ) async {
    final release = await holdRenewalsOf(accountIds);
    try {
      return await action();
    } finally {
      release();
    }
  }

  /// [holdRenewals], for a hold that outlives one call: holds renewals of
  /// [accountIds] from now until the function it completes with is called.
  /// The hold is taken at once; what it completes with only waits for the
  /// renewals already running, and holds taken before it, to end, or for
  /// [waitLimit] when given: it can always be let go.
  Future<void Function()> holdRenewalsOf(
    Iterable<String> accountIds, {
    Duration? waitLimit,
  }) async {
    final ids = accountIds.toSet();
    final released = Completer<void>();
    // Taken before anything is awaited: a renewal asked for from here on
    // waits for this hold, and is not one this hold waits for.
    final before = <Future<void>>[
      for (final id in ids) ...?_holds[id],
      for (final id in ids) ?_runningFor[id],
    ];
    for (final id in ids) {
      (_holds[id] ??= {}).add(released.future);
    }
    void release() {
      if (released.isCompleted) return;
      released.complete();
      for (final id in ids) {
        final held = _holds[id];
        if (held != null && held.remove(released.future) && held.isEmpty) {
          _holds.remove(id);
        }
      }
    }

    try {
      final waiting = Future.wait(before);
      await (waitLimit == null
          ? waiting
          : waiting.timeout(waitLimit, onTimeout: () => const []));
    } catch (_) {
      // A renewal's failure is its caller's to handle.
    }
    return release;
  }

  /// Steps 1 to 5 of a sign-in, through [api], the account's client on the
  /// address in use: asks Open WebUI where [config]'s provider signs in,
  /// finds that identity provider, signs in to it in the browser, and
  /// redeems the code.
  ///
  /// [prompt] and [loginHint] go to the identity provider as given.
  ///
  /// Returns null when the user closed the browser, or [stopped] says the
  /// sign-in was called off before the browser opened. Throws
  /// [BrowserSignInException] for anything else that stops it.
  Future<BrowserSignInGrant?> authorize({
    required ApiService api,
    required BrowserSignInConfig config,
    required String serverId,
    String? prompt,
    String? loginHint,
    bool Function()? stopped,
  }) async {
    if (!_port.isSupported) {
      throw const BrowserSignInException(
        BrowserSignInFailure.browserUnavailable,
      );
    }
    final redirectUri = oidcRedirectUriFor(
      provider: config.provider,
      clientId: config.clientId,
    );
    if (redirectUri == null) {
      throw const BrowserSignInException(BrowserSignInFailure.invalidClientId);
    }

    final probe = await _probe(api, config.provider);
    final http = _http(api.serverConfig);
    try {
      final metadata = await _discover(http, config, probe);
      final request = OidcAuthorizationRequest.create(
        metadata: metadata,
        provider: config.provider,
        clientId: config.clientId,
        redirectUri: redirectUri,
        audience: probe.audience,
        prompt: prompt,
        loginHint: loginHint,
        random: _random,
      );
      if (stopped?.call() ?? false) return null;
      final result = await _port.authorize(
        request.url,
        redirectUri: redirectUri,
      );
      final failure = browserSignInFailureForResult(result);
      if (failure == BrowserSignInFailure.cancelled) {
        DebugLogger.auth(
          'browser-sign-in-cancelled',
          scope: 'auth/browser-sign-in',
        );
        return null;
      }
      if (failure != null) {
        DebugLogger.warning(
          'browser-sign-in-browser-failed',
          scope: 'auth/browser-sign-in',
          data: {'failure': failure.name, 'channel': result.channel},
        );
        throw BrowserSignInException(failure);
      }
      final code = request.codeFromCallback(result.callbackUri!);
      final tokens = await OidcTokenClient(http).exchangeCode(request, code);
      return BrowserSignInGrant(
        serverId: serverId,
        provider: config.provider,
        clientId: config.clientId,
        issuer: metadata.issuer,
        enteredIssuer: config.issuer,
        tokenEndpoint: metadata.tokenEndpoint,
        revocationEndpoint: metadata.revocationEndpoint,
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken,
        scope: tokens.scope ?? request.scope,
        subject: tokens.subject,
      );
    } on OidcException catch (error) {
      throw _oidcFailure(error, step: 'authorize');
    } finally {
      http.close();
    }
  }

  /// Step 7: trades [accessToken] for an Open WebUI session at [api], the
  /// account's client on the address in use now.
  ///
  /// Throws [BrowserSignInException]: for a refusal, by its reason, and
  /// [BrowserSignInFailure.accountPendingApproval] for an account awaiting
  /// approval.
  Future<BrowserSignInAnswer> exchange({
    required ApiService api,
    required String provider,
    required String accessToken,
    bool renewal = false,
  }) async {
    final Map<String, dynamic> answer;
    try {
      answer = await api.exchangeOAuthToken(provider, accessToken);
    } on DioException catch (error) {
      final failure = browserSignInFailureForExchange(error, renewal: renewal);
      DebugLogger.warning(
        'browser-sign-in-exchange-refused',
        scope: 'auth/browser-sign-in',
        data: {'status': error.response?.statusCode, 'failure': failure.name},
      );
      throw BrowserSignInException(failure);
    } on FormatException {
      throw const BrowserSignInException(BrowserSignInFailure.failed);
    }

    final token = answer['token'];
    if (token is String && token.isNotEmpty) {
      return BrowserSignInSessionToken(token);
    }
    if (answer['next_step'] == 'pending') {
      throw const BrowserSignInException(
        BrowserSignInFailure.accountPendingApproval,
      );
    }
    final challenge = OpenWebUiTwoStepChallenge.fromJson(answer);
    if (challenge != null) return BrowserSignInSecondStep(challenge);
    throw const BrowserSignInException(BrowserSignInFailure.failed);
  }

  /// Renews [accountId]'s Open WebUI session with its saved refresh token,
  /// through [api], a client for the account's server: refreshes at the
  /// identity provider, saves a rotated refresh token before using it, and
  /// trades the new access token at Open WebUI.
  ///
  /// One renewal per account at a time; a caller while one runs gets its
  /// result.
  ///
  /// Throws [BrowserSignInException]: [BrowserSignInFailure.refreshExpired]
  /// when the account has no session to renew with,
  /// [BrowserSignInFailure.configMismatch] when the server's settings
  /// changed since it signed in, [BrowserSignInFailure.accountChanged] when
  /// something replaced or ended the session meanwhile, and
  /// [BrowserSignInFailure.twoStepRequired] when Open WebUI asks for a code.
  Future<BrowserSignInRenewal> renew({
    required String accountId,
    required ApiService api,
    required OptimizedStorageService storage,
  }) {
    final running = _renewals[accountId];
    if (running != null) return running;
    final renewal = _afterHolds(
      accountId: accountId,
      api: api,
      storage: storage,
    );
    _renewals[accountId] = renewal;
    return renewal.whenComplete(() {
      if (identical(_renewals[accountId], renewal)) {
        _renewals.remove(accountId);
      }
    });
  }

  /// [stored], or the rotation of it an earlier renewal could not save,
  /// saved now: once rotated, [stored]'s refresh token is spent.
  Future<BrowserSignInSession> _takeUpUnsavedRotation(
    String accountId,
    BrowserSignInSession stored,
    OptimizedStorageService storage,
  ) async {
    final unsaved = _unsavedRotations[_rotationKey(stored)];
    if (unsaved == null) return stored;
    // The rest as stored now: a merge may have moved the session.
    final rotated = stored.copyWith(
      refreshToken: unsaved.refreshToken,
      scope: unsaved.scope,
    );
    if (!await storage.replaceBrowserSignInSessionIfCurrent(
      accountId,
      expected: stored,
      next: rotated,
    )) {
      throw const BrowserSignInException(BrowserSignInFailure.accountChanged);
    }
    _unsavedRotations.remove(_rotationKey(stored));
    return rotated;
  }

  /// Waits out every hold of [accountId], a hold taken while it waited
  /// included, then renews. The last look for a hold and the renewal's
  /// registration ([_runningFor]) are one synchronous step: a hold taken
  /// after it waits for this renewal, never one before.
  Future<BrowserSignInRenewal> _afterHolds({
    required String accountId,
    required ApiService api,
    required OptimizedStorageService storage,
  }) async {
    for (var held = _heldBy(accountId); held != null;) {
      // Something was moving, replacing or ending the session: whatever it
      // left is what renews, and none left means it ended on purpose.
      await held;
      if (await storage.browserSignInSessionFor(accountId) == null) {
        throw const BrowserSignInException(BrowserSignInFailure.accountChanged);
      }
      held = _heldBy(accountId);
    }
    final running = _renew(accountId: accountId, api: api, storage: storage);
    final ended = running.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _runningFor[accountId] = ended;
    ended.whenComplete(() {
      if (identical(_runningFor[accountId], ended)) {
        _runningFor.remove(accountId);
      }
    }).ignore();
    return running;
  }

  Future<BrowserSignInRenewal> _renew({
    required String accountId,
    required ApiService api,
    required OptimizedStorageService storage,
  }) async {
    final stored = await storage.browserSignInSessionFor(accountId);
    if (stored == null) {
      throw const BrowserSignInException(BrowserSignInFailure.refreshExpired);
    }
    final session = await _takeUpUnsavedRotation(accountId, stored, storage);
    final registry = await storage.getOpenWebUiRegistryStrict();
    final account = registry.account(accountId);
    final config = account == null
        ? null
        : registry.server(account.serverId)?.browserSignIn;
    if (account == null ||
        !session.matches(serverId: account.serverId, config: config)) {
      throw const BrowserSignInException(BrowserSignInFailure.configMismatch);
    }

    final tokenEndpoint = Uri.tryParse(session.tokenEndpoint);
    if (tokenEndpoint == null) {
      throw const BrowserSignInException(BrowserSignInFailure.configMismatch);
    }
    final http = _http(api.serverConfig);
    final OidcTokenSet tokens;
    try {
      tokens = await OidcTokenClient(http).refresh(
        tokenEndpoint: tokenEndpoint,
        clientId: session.clientId,
        refreshToken: session.refreshToken,
        scope: session.scope,
      );
    } on OidcException catch (error) {
      throw _oidcFailure(error, step: 'refresh', renewal: true);
    } finally {
      http.close();
    }

    // Saved before it is used: a rotating provider has already spent the old
    // one, and a renewal lost after this point must not strand the account.
    var current = session;
    final rotated = session.copyWith(
      refreshToken: tokens.refreshToken,
      scope: tokens.scope,
    );
    if (rotated != session) {
      final bool replaced;
      try {
        replaced = await storage.replaceBrowserSignInSessionIfCurrent(
          accountId,
          expected: session,
          next: rotated,
        );
      } catch (_) {
        // The stored refresh token is spent all the same: the next renewal
        // saves this one first, and refreshes with it.
        _unsavedRotations[_rotationKey(session)] = rotated;
        rethrow;
      }
      if (!replaced) {
        // Something replaced or ended the session meanwhile. The rotated
        // refresh token is in this renewal's hands only: revoke it, unless a
        // session still stored would go with it.
        if (rotated.refreshToken != session.refreshToken) {
          unawaited(
            revokeEnded([
              (session: rotated, route: api.serverConfig),
            ], storage: storage),
          );
        }
        throw const BrowserSignInException(BrowserSignInFailure.accountChanged);
      }
      current = rotated;
    }

    final answer = await exchange(
      api: api,
      provider: session.provider,
      accessToken: tokens.accessToken,
      renewal: true,
    );
    return switch (answer) {
      BrowserSignInSessionToken(:final token) => (
        token: token,
        session: current,
      ),
      BrowserSignInSecondStep() => throw const BrowserSignInException(
        BrowserSignInFailure.twoStepRequired,
      ),
    };
  }

  /// Checks [config] against the server [api] reaches, for the Test button:
  /// whether its identity provider is found, and whether Open WebUI's token
  /// exchange is on for it. Opens no browser, and signs nobody in.
  Future<BrowserSignInDiagnosis> diagnose({
    required ApiService api,
    required BrowserSignInConfig config,
  }) async {
    // Independent of each other, so asked at once.
    final (discovery, exchange) = await (
      _diagnoseDiscovery(api, config),
      _diagnoseExchange(api, config),
    ).wait;
    final (metadata, discoveryFailure) = discovery;
    // The token the exchange is asked with was never issued, so a provider
    // that can introspect calls it inactive, and Open WebUI answers as if it
    // could not introspect at all. Only a provider without the endpoint
    // settles it.
    final exchangeFailure =
        exchange == BrowserSignInFailure.cannotDetermineClient &&
            (metadata?.hasIntrospectionEndpoint ?? false)
        ? null
        : exchange;

    final diagnosis = BrowserSignInDiagnosis(
      issuer: metadata?.issuer,
      discoveryFailure: discoveryFailure,
      exchangeFailure: exchangeFailure,
    );
    DebugLogger.info(
      'browser-sign-in-diagnosed',
      scope: 'auth/browser-sign-in',
      data: {
        'discovery': discoveryFailure?.name ?? 'ok',
        'exchange': exchangeFailure?.name ?? 'ok',
      },
    );
    return diagnosis;
  }

  /// The identity provider [config] finds through [api]'s server, or why
  /// none is found.
  Future<(OidcProviderMetadata?, BrowserSignInFailure?)> _diagnoseDiscovery(
    ApiService api,
    BrowserSignInConfig config,
  ) async {
    if (oidcRedirectUriFor(
          provider: config.provider,
          clientId: config.clientId,
        ) ==
        null) {
      return (null, BrowserSignInFailure.invalidClientId);
    }
    try {
      final probe = await _probe(api, config.provider);
      final http = _http(api.serverConfig);
      try {
        return (await _discover(http, config, probe), null);
      } on OidcException catch (error) {
        return (null, browserSignInFailureForOidc(error));
      } finally {
        http.close();
      }
    } on BrowserSignInException catch (error) {
      return (null, error.failure);
    }
  }

  /// Why Open WebUI's token exchange would refuse [config]'s provider, or
  /// null when it is on and checks tokens with the provider.
  ///
  /// It is asked with a token no provider issued: an exchange that is on
  /// refuses it once the provider has, while one that is off, or only trusts
  /// listed clients, refuses it before asking.
  Future<BrowserSignInFailure?> _diagnoseExchange(
    ApiService api,
    BrowserSignInConfig config,
  ) async {
    try {
      await api.exchangeOAuthToken(
        config.provider,
        'conduit-browser-sign-in-check',
      );
    } on DioException catch (error) {
      final failure = browserSignInFailureForExchange(error);
      return failure == BrowserSignInFailure.tokenRejectedByServer
          ? null
          : failure;
    } on FormatException {
      return BrowserSignInFailure.failed;
    }
    // A working exchange refuses a token no provider issued: what took it
    // is no exchange a sign-in can use, as a sign-in would find.
    return BrowserSignInFailure.failed;
  }

  /// Revokes [sessions], which this device no longer keeps, at their
  /// identity providers: best effort, never throws.
  ///
  /// One whose grant a session still stored shares
  /// ([BrowserSignInSession.sharesGrantWith]) is left alone: a provider that
  /// ends the whole grant would end that one too. So is everything when what
  /// is stored cannot be read.
  ///
  /// [stillWanted] is asked once that was read, right before they go: when
  /// it says no, none goes, and this returns false.
  Future<bool> revokeEnded(
    List<BrowserSessionRevocation> sessions, {
    required OptimizedStorageService storage,
    bool Function()? stillWanted,
  }) async {
    if (sessions.isEmpty) return true;
    final List<StoredBrowserSignInSession> stored;
    try {
      stored = await storage.browserSignInSessionsForRevocation();
    } catch (_) {
      DebugLogger.auth(
        'browser-session-revoke-skipped',
        scope: 'auth/browser-sign-in',
      );
      return true;
    }
    if (!(stillWanted?.call() ?? true)) return false;
    // A rotation of an ended session that could not be saved ends with it.
    final ended = [...sessions];
    for (final entry in sessions) {
      if (_unsavedRotations.remove(_rotationKey(entry.session))
          case final rotated?) {
        ended.add((session: rotated, route: entry.route));
      }
    }
    final revocable = [
      for (final entry in ended)
        if (!stored.any((kept) => kept.session.sharesGrantWith(entry.session)))
          entry,
    ];
    if (revocable.length < ended.length) {
      DebugLogger.auth(
        'browser-session-revoke-shared-grant-kept',
        scope: 'auth/browser-sign-in',
      );
    }
    await Future.wait([
      for (final entry in revocable)
        revokeBestEffort(entry.session, route: entry.route),
    ]);
    return true;
  }

  /// Asks the identity provider to revoke [session]'s refresh token, when it
  /// has a revocation endpoint. Best effort, within [revocationTimeout]:
  /// never throws. [route] is the address the account was reached through.
  ///
  /// Revokes whatever it is given: [revokeEnded] decides what may be.
  Future<void> revokeBestEffort(
    BrowserSignInSession session, {
    ServerConfig? route,
  }) async {
    final endpoint = switch (session.revocationEndpoint) {
      final String value => Uri.tryParse(value),
      null => null,
    };
    if (endpoint == null) return;
    OidcHttp? http;
    try {
      http = _http(route);
      final revoked = await OidcTokenClient(http)
          .revoke(
            revocationEndpoint: endpoint,
            clientId: session.clientId,
            token: session.refreshToken,
            timeout: revocationTimeout,
          )
          .timeout(revocationTimeout, onTimeout: () => false);
      DebugLogger.auth(
        revoked ? 'browser-session-revoked' : 'browser-session-revoke-failed',
        scope: 'auth/browser-sign-in',
      );
    } catch (_) {
      DebugLogger.auth(
        'browser-session-revoke-failed',
        scope: 'auth/browser-sign-in',
      );
    } finally {
      http?.close();
    }
  }

  Future<OAuthLoginProbe> _probe(ApiService api, String provider) async {
    try {
      return await api.probeOAuthLogin(provider);
    } catch (error) {
      final failure = browserSignInFailureForProbe(error);
      DebugLogger.warning(
        'browser-sign-in-probe-failed',
        scope: 'auth/browser-sign-in',
        data: {'failure': failure.name},
      );
      throw BrowserSignInException(failure);
    }
  }

  Future<OidcProviderMetadata> _discover(
    OidcHttp http,
    BrowserSignInConfig config,
    OAuthLoginProbe probe,
  ) => OidcDiscoveryClient(http).discover(
    provider: config.provider,
    authorizationEndpoint: probe.authorizationEndpoint,
    clientId: config.clientId,
    issuer: config.issuer,
  );

  BrowserSignInException _oidcFailure(
    OidcException error, {
    required String step,
    bool renewal = false,
  }) {
    final failure = browserSignInFailureForOidc(error, renewal: renewal);
    DebugLogger.warning(
      'browser-sign-in-idp-failed',
      scope: 'auth/browser-sign-in',
      data: {
        'step': step,
        'failure': failure.name,
        'kind': error.kind.name,
        'error': ?error.errorCode,
        'status': ?error.statusCode,
      },
    );
    return BrowserSignInException(failure);
  }
}

/// The browser sign-in service, kept for the app's lifetime so renewals of
/// one account coalesce.
final browserSignInServiceProvider = Provider<BrowserSignInService>(
  (ref) => BrowserSignInService(port: ref.watch(browserAuthPortProvider)),
);
