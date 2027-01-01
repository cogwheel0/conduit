import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_address_ranges.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_direct_connections.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_node_watch.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_not_allowed.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_patterns.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_routes.dart';
import 'package:conduit_core/network/network_address.dart';

export 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

/// Result of evaluating whether a URI should route through inbuilt Tailscale.
sealed class TailscaleRouteDecision {
  const TailscaleRouteDecision();
}

final class TailscaleDirectRoute extends TailscaleRouteDecision {
  const TailscaleDirectRoute();
}

final class TailscaleProxyRoute extends TailscaleRouteDecision {
  const TailscaleProxyRoute({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.always = false,
  });

  /// Whether its server is set to Always use Tailscale.
  final bool always;

  final String host;
  final int port;
  final String username;
  final String password;

  /// Carries the credentials: `HttpClient` sends a CONNECT tunnel's first
  /// request without asking `authenticateProxy`, and fails on its 407.
  String get findProxyDirective => 'PROXY $username:$password@$host:$port';
}

/// A request that must go through inbuilt Tailscale while the node is not
/// ready, or has no route to its address: it is not sent at all. [pending]
/// says waiting for the node may still let it through.
final class TailscaleRefusedRoute extends TailscaleRouteDecision {
  const TailscaleRefusedRoute(
    this.reason, {
    this.pending = false,
    this.always = false,
  });

  final TailscaleRefusalReason reason;
  final bool pending;

  /// Whether its server is set to Always use Tailscale.
  final bool always;
}

/// Evaluates whether outbound HTTP/WebSocket URIs should traverse Conduit's
/// embedded `tsnet` loopback proxy, honoring global routing mode, smart
/// Tailscale host detection, and per-server overrides.
final class TailscaleRouter {
  /// Process-wide singleton read by [TailscaleHttpOverrides] and
  /// `ServerTlsHttpClientFactory`.
  static final TailscaleRouter instance = TailscaleRouter();

  TailscaleConfig _config = const TailscaleConfig();
  TailscaleStatus _status = const TailscaleStatus();

  /// Whether [_config] is the saved one.
  bool _configLoaded = false;

  /// Whether the switch is known: read from storage, or turned on since.
  bool get _switchKnown => _configLoaded || _config.enabled;

  late final TailscaleRoutes _routes = TailscaleRoutes(
    onChanged: () => _changes.add(null),
    isWanted: (host) => alwaysHosts.contains(host),
    canAnswer: () => _status.hasProxyReady,
  );

  /// Tells the node's proxy the hosts it reaches over the tailnet or not at
  /// all, whoever asks; null for every host.
  void Function(Map<String, bool>? hosts)? _tellTailnetOnly;

  TailscaleNodeWatch? nodeWatch;
  final _throughNode = TailscaleDirectConnections();
  /// What runs through the node's proxy, ended with it.
  void endThroughNode() => _throughNode.endAll();
  /// The node [askNode] asks for routes, and [tellTailnetOnly] tells the
  /// hosts of servers set to Always. A web view's requests carry one set of
  /// credentials for every host, so the proxy knows those by host.
  void attachNode({
    required Future<TailscaleRouteAnswer> Function(String host, int port)
    askNode,
    required void Function(Map<String, bool>? hosts) tellTailnetOnly,
    TailscaleNodeWatch? watch,
  }) {
    nodeWatch = watch;
    _routes.askNode = askNode;
    _tellTailnetOnly = tellTailnetOnly;
    _tellHosts();
  }

  /// Before a rule that sends a web view to the node names them. A list still
  /// loading that holds none is no reason to name every host: an Automatic
  /// server's request may leave over the ordinary network.
  void _tellHosts() => _tellTailnetOnly?.call(
    _heldBack
        ? null
        : {
            for (final host in alwaysHosts)
              host: _hostOverrides[host] == ServerTailscaleRouting.always,
          },
  );

  /// The hosts of servers set to Always the node last had no route to.
  Set<String> get hostsWithoutRoute => _routes.without;

  late final _notAllowed = TailscaleNotAllowed(() => _changes.add(null));

  /// The addresses whose device last turned this one away.
  Set<String> get originsNotAllowed => _notAllowed.origins;

  /// Asks the node whether the tailnet reaches [uri].
  Future<TailscaleRouteAnswer> askForRoute(Uri uri) =>
      _routes.ask(uri.host, uri.port);

  /// Whether [findProxy]'s answer sends a request to the node's proxy for the
  /// tailnet only.
  bool _isTailnetOnly(String directive) {
    final username = _status.proxyTailnetUsername;
    return username != null && directive.startsWith('PROXY $username:');
  }

  /// Whether no saved-server list is still loading.
  bool _overridesLoaded = true;

  /// Whether no saved-server list is still loading: until then a request
  /// that names no routing waits ([decide]).
  bool get serversRead => _overridesLoaded;

  /// Whether it is read if inbuilt Tailscale is on. Unread is not off.
  bool get switchRead => _switchKnown;

  /// Whether a saved-server list that may hold a server set to Always is
  /// unread: failed, or still loading. A request that names no routing is
  /// then refused once it has waited ([decide]).
  bool _heldBack = false;

  /// Whether every web view host is held back: a saved-server list that
  /// may hold a server set to Always is unread, so no host is known to go
  /// direct. A web view rule then covers every host and leaves none out:
  /// its pages go through the node when it is ready, and are refused when
  /// it is not, until the list reads.
  bool get webViewsHeldBack => _heldBack;

  /// The saved-server lists still loading will not arrive (what read them
  /// is gone): requests stop waiting for them and follow the routes known,
  /// and what held them back for an unread list goes too.
  void stopWaitingForServers() {
    if (_overridesLoaded && !_heldBack) return;
    _overridesLoaded = true;
    _heldBack = false;
    _tellHosts();
    _changes.add(null);
  }

  final StreamController<void> _changes = StreamController<void>.broadcast();

  /// Fires when the node's state or the saved overrides change, so a request
  /// waiting for the node can decide again.
  Stream<void> get changes => _changes.stream;

  /// Normalized origin (`scheme://host:port` or `host`) -> per-server override.
  final Map<String, ServerTailscaleRouting> _originOverrides = {};
  final Map<String, ServerTailscaleRouting> _hostOverrides = {};

  /// Hosts with a server saved as Always on any port: a request to another
  /// port there needs the node too.
  final Set<String> _hostsWithAlways = {};

  /// Saved hosts that are addresses, not names: a name's key can read as
  /// an address (`100.64.0.1..` keys as `100.64.0.1`).
  final Set<String> _addressHosts = {};

  /// Every saved server's origin, Automatic ones included, with the
  /// routings saved there: each keeps its own setting beside a server set to
  /// Always on its host.
  final Map<String, List<ServerTailscaleRouting>> _savedOrigins = {};

  /// Lowercase peer hostnames, FQDNs, and Tailscale IPs for O(1) lookup.
  Set<String> _peerHosts = const <String>{};

  /// Peer MagicDNS names and Tailscale IPs (canonical form): the hosts the
  /// node resolves to a device itself.
  Set<String> _peerAddresses = const <String>{};

  TailscaleConfig get config => _config;
  TailscaleStatus get status => _status;

  void updateState({
    required TailscaleConfig config,
    required TailscaleStatus status,
    bool configLoaded = true,
  }) {
    final routesMayDiffer = status != _status;
    _config = config;
    _status = status;
    _configLoaded = configLoaded;
    if (!status.hasProxyReady) _notAllowed.clear();
    if (routesMayDiffer && status.hasProxyReady) {
      unawaited(_routes.askAgain());
    }
    final hosts = <String>{};
    final addresses = <String>{};
    for (final peer in status.peers) {
      final host = tailscaleHostKey(peer.hostName);
      if (host.isNotEmpty) hosts.add(host);
      final dns = tailscaleHostKey(peer.dnsName);
      if (dns.isNotEmpty) {
        hosts.add(dns);
        addresses.add(dns);
      }
      for (final ip in peer.tailscaleIps) {
        final cleanIp = tailscaleHostKey(ip);
        if (cleanIp.isNotEmpty) {
          hosts.add(cleanIp);
          addresses.add(cleanIp);
        }
      }
    }
    _peerHosts = Set.unmodifiable(hosts);
    _peerAddresses = Set.unmodifiable(addresses);
    _changes.add(null);
  }

  /// Replaces the set of known per-server routing overrides.
  ///
  /// Each entry is `(baseUrl, routing)`. Only non-[ServerTailscaleRouting.auto]
  /// overrides change routes; an `auto` entry only marks its origin saved.
  /// [complete] is false while a saved-server list is still loading.
  /// [heldBack] is true while one that may hold a server set to Always is
  /// unread, loading or failed.
  void setServerOverrides(
    Iterable<({String url, ServerTailscaleRouting routing})> entries, {
    bool complete = true,
    bool heldBack = false,
  }) {
    _overridesLoaded = complete;
    _heldBack = heldBack;
    _saved = List.unmodifiable(entries);
    _rebuild();
  }

  /// This router as it would be with [entries] saved instead: the same node,
  /// settings and unread lists, now. It is asked and let go, never kept, and
  /// changes nothing here.
  TailscaleRouter withSaved(
    Iterable<({String url, ServerTailscaleRouting routing})> entries,
  ) => TailscaleRouter()
    ..updateState(config: _config, status: _status, configLoaded: _configLoaded)
    ..setServerOverrides(
      entries,
      complete: _overridesLoaded,
      heldBack: _heldBack,
    )
    .._drafts.addAll(_drafts)
    .._directDrafts.addAll(_directDrafts);

  /// This router for checking [uri], which its form leaves at Direct only:
  /// while it is saved so, that neither waits for a list not read nor is held
  /// back for one, as when it is named. Now, as [withSaved].
  TailscaleRouter forDirectOnly(Uri uri) {
    final saved = savedRoutings(uri);
    return saved.contains(ServerTailscaleRouting.never) &&
            !saved.contains(ServerTailscaleRouting.always)
        ? (withSaved(_saved)..setServerOverrides(_saved))
        : this;
  }

  /// The saved servers' entries, as [setServerOverrides] last gave them.
  List<({String url, ServerTailscaleRouting routing})> _saved = const [];

  /// The hosts of servers set to Always that are being signed in to before
  /// they are saved, by the hold that keeps each ([holdDraft]).
  final Map<Object, String> _drafts = {};

  /// The addresses of servers set to Direct only being signed in to before
  /// they are saved, by their holds ([directOnlyHosts]; held back,
  /// [heldBackDirectHosts]). `literal` is [_addressHosts] for a draft.
  final Map<Object, ({String host, int port, bool secure, bool literal})>
  _directDrafts = {};

  /// Whether a server saved at [url] can be routed: it names a host, read
  /// as [setServerOverrides] reads it, which drops one that names none.
  static bool namesServerHost(String url) =>
      switch (tailscaleServerUri(url)?.host) {
        final host? => tailscaleHostKey(host).isNotEmpty,
        null => false,
      };

  /// Counts [url], a server not saved yet, as saved with [routing] in the
  /// web view rule until the returned function lets it go: a sign-in page
  /// for it set to Always is refused, or goes through the node, and one set
  /// to Direct only goes direct, as its own requests do. The rule covers
  /// every web view, so Always wins over any draft, and while every host is
  /// held back ([webViewsHeldBack]) a Direct only draft keeps its own origin
  /// alone direct ([heldBackDirectHosts]). Requests are routed by
  /// what is saved, never by a draft. Holding tells no change: what applies
  /// the rule asks for it again.
  void Function() holdDraft(String url, ServerTailscaleRouting routing) {
    final uri = tailscaleServerUri(url);
    if (uri == null || uri.host.isEmpty) return () {};
    final hold = Object();
    final host = tailscaleHostKey(uri.host);
    switch (routing) {
      case ServerTailscaleRouting.always:
        _drafts[hold] = host;
      case ServerTailscaleRouting.never:
        // Chromium refuses a whole rule list over one bad port, reads port 0
        // of an address as any, and a `*` or `,` in a host as more hosts.
        if (uri.port < 1 || uri.port > 65535 || !_plainHost.hasMatch(host)) {
          return () {};
        }
        _directDrafts[hold] = (
          host: host,
          port: uri.port,
          secure: uri.isScheme('https'),
          literal: tailscaleHostAddressBytes(uri.host) != null,
        );
      case ServerTailscaleRouting.auto:
        return () {};
    }
    _tellHosts();
    return () {
      _drafts.remove(hold);
      _directDrafts.remove(hold);
      _tellHosts();
    };
  }

  /// While [webViewsHeldBack], the origins a web view rule may leave out, each
  /// as Chromium's rules take one (`https://host:port`, and `wss` for its web
  /// sockets), never another scheme or port of the host nor the hosts under it
  /// (a server set to Always in the unread list may be there): those of drafts
  /// held as Direct only, unless one saved or held as Always is on that
  /// host. Empty otherwise. A rule whose excluded domains name every port
  /// and the hosts under them too (WebKit's) leaves none out.
  Set<String> get heldBackDirectHosts {
    if (!_heldBack) return const {};
    final always = alwaysHosts;
    return {
      for (final (:host, :port, :secure, literal: _)
          in _directDrafts.values)
        if (!always.contains(host))
          for (final scheme in secure ? ['https', 'wss'] : ['http', 'ws'])
            '$scheme://${host.contains(':') ? '[$host]' : host}:$port',
    };
  }

  /// Why a web view shows no page of [uri], reached by [routing], when that
  /// is a saved-server list that could not be read ([webViewsHeldBack]) and
  /// nothing else: not one still being read, nor a page the node carries, or
  /// that would need it all the same. [leavesOutDirect] is whether the rule
  /// in force leaves out [heldBackDirectHosts].
  TailscaleRefusalReason? webViewRefusalFor(
    Uri uri, {
    ServerTailscaleRouting? routing,
    bool leavesOutDirect = false,
  }) {
    if (!_heldBack || !_overridesLoaded) return null;
    if (_config.enabled && _status.hasProxyReady) return null;
    if (!uri.isScheme('http') && !uri.isScheme('https')) return null;
    bool isOwn(Uri direct) =>
        direct.isScheme(uri.scheme) &&
        sameNetworkHost(direct.host, uri.host) &&
        direct.port == uri.port;
    if (leavesOutDirect && heldBackDirectHosts.map(Uri.parse).any(isOwn)) {
      return null;
    }
    const unread = TailscaleRefusalReason.savedServersUnread;
    return switch (decide(uri, explicitOverride: routing, waited: true)) {
      // The rule is by host: one set to Always there needs the node.
      TailscaleRefusedRoute(reason: unread) || TailscaleDirectRoute()
          when !alwaysHosts.contains(tailscaleHostKey(uri.host)) =>
        unread,
      _ => null,
    };
  }

  /// Completes once no saved-server list is loading ([serversRead]), or
  /// after [kTailscaleNodeWait]: then what is known is all there is.
  Future<void> waitForServers() => _waitUntil(() => _overridesLoaded);

  /// Completes once a web view rule holds what is saved, or after
  /// [kTailscaleNodeWait]: the servers, a list a retry may still read
  /// included, and whether inbuilt Tailscale is on, which decides about the
  /// tailnet's names.
  Future<void> waitForWebViewRule() =>
      _waitUntil(() => _overridesLoaded && _switchKnown && !_heldBack);

  Future<void> _waitUntil(bool Function() met) async {
    if (met()) return;
    final done = Completer<void>();
    void complete() {
      if (!done.isCompleted) done.complete();
    }

    final changes = _changes.stream.listen((_) {
      if (met()) complete();
    });
    final timer = Timer(kTailscaleNodeWait, complete);
    try {
      await done.future;
    } finally {
      timer.cancel();
      unawaited(changes.cancel());
    }
  }

  final _direct = TailscaleDirectConnections();

  /// Counts the changes to the saved servers, and names the last one that
  /// took a way to go direct from each origin set to Always.
  int _savedChanges = 0;
  final Map<String, int> _lostDirect = {};

  bool _isAlways(Uri uri) =>
      _lookupServerOverride(uri) == ServerTailscaleRouting.always;

  /// How many of the servers saved at [uri]'s origin may be reached outside
  /// Tailscale: beside one set to Always, those on Direct only. Where none is
  /// saved, 1 unless its host has one set to Always.
  int _directWays(Uri uri) {
    final saved = _savedOrigins[tailscaleOriginKey(uri)];
    if (saved == null) return _isAlways(uri) ? 0 : 1;
    return _waysAmong(saved);
  }

  static int _waysAmong(List<ServerTailscaleRouting> saved) =>
      saved.contains(ServerTailscaleRouting.always)
      ? saved.where((it) => it == ServerTailscaleRouting.never).length
      : saved.length;

  /// Whether a client made before change [since], naming the routing its
  /// server had then, may not go straight to [uri] any more: none there may.
  bool _isOutdated(Uri uri, int since) =>
      (_lostDirect[tailscaleOriginKey(uri)] ?? 0) > since && _directWays(uri) == 0;

  void _rebuild() {
    final direct = [
      for (final connection in _direct.where((_) => true))
        (
          connection,
          wasAlways: _isAlways(connection.uri),
          ways: _directWays(connection.uri),
        ),
    ];
    final waysBefore = _savedOrigins.map(
      (origin, saved) => MapEntry(origin, _waysAmong(saved)),
    );
    _originOverrides.clear();
    _hostOverrides.clear();
    _hostsWithAlways.clear();
    _addressHosts.clear();
    _savedOrigins.clear();
    for (final entry in _saved) {
      final uri = tailscaleServerUri(entry.url);
      if (uri == null || uri.host.isEmpty) continue;
      final originKey = tailscaleOriginKey(uri);
      (_savedOrigins[originKey] ??= []).add(entry.routing);
      if (entry.routing == ServerTailscaleRouting.auto) continue;
      // When connections saved for one origin disagree, Always wins
      // (#1860): a request naming no routing never reaches an Always server
      // over the ordinary network. A connection's own requests name theirs.
      if (_originOverrides[originKey] != ServerTailscaleRouting.always) {
        _originOverrides[originKey] = entry.routing;
      }
      // Web view rules name hosts, not ports: on a host shared by an
      // Always server and a Direct only one, Always wins (#1860), so a web
      // view refuses both their pages while the node is not ready.
      final host = tailscaleHostKey(uri.host);
      if (tailscaleHostAddressBytes(uri.host) != null) _addressHosts.add(host);
      if (_hostOverrides[host] != ServerTailscaleRouting.always) {
        _hostOverrides[host] = entry.routing;
      }
      if (entry.routing == ServerTailscaleRouting.always) {
        _hostsWithAlways.add(host);
      }
    }
    _savedChanges++;
    _savedOrigins.forEach((origin, saved) {
      if (saved.contains(ServerTailscaleRouting.always) &&
          _waysAmong(saved) < (waysBefore[origin] ?? 1)) {
        _lostDirect[origin] = _savedChanges;
      }
    });
    // A connection does not say which server at its address it was made for,
    // or that it was made for none. So every one ends when the address becomes
    // Always, or when one there may not go direct any more: another server's
    // starts again, and none goes on that must not.
    for (final (connection, :wasAlways, :ways) in direct) {
      if (_endsDirect(connection.uri, wasAlways: wasAlways, ways: ways)) {
        connection.end();
      }
    }
    _tellHosts();
    _changes.add(null);
  }

  /// Whether the direct connections to [uri]'s address end now that this is
  /// what is saved, given what it was before.
  bool _endsDirect(Uri uri, {required bool wasAlways, required int ways}) =>
      _isAlways(uri) && (!wasAlways || _directWays(uri) < ways);

  /// The addresses of the direct connections open now that end once what
  /// [next] counts as saved ([withSaved]) is: every one at an address may go,
  /// whichever server there it was made for.
  List<Uri> directConnectionsEndedBy(TailscaleRouter next) => [
    for (final connection in _direct.where(
      (uri) => next._endsDirect(
        uri,
        wasAlways: _isAlways(uri),
        ways: _directWays(uri),
      ),
    ))
      connection.uri,
  ];

  /// Clears runtime state and overrides (for tests and sign-out).
  void reset() {
    _config = const TailscaleConfig();
    _status = const TailscaleStatus();
    _configLoaded = false;
    _overridesLoaded = true;
    _heldBack = false;
    _originOverrides.clear();
    _hostOverrides.clear();
    _hostsWithAlways.clear();
    _addressHosts.clear();
    _savedOrigins.clear();
    _saved = const [];
    _drafts.clear();
    _directDrafts.clear();
    _peerHosts = const <String>{};
    _peerAddresses = const <String>{};
    _routes.clear();
    _notAllowed.clear();
    _tellHosts();
    _routes.askNode = null;
    _tellTailnetOnly = null;
  }

  /// Why a request to [uri] naming [routing] is refused now, when that is
  /// its server being set to Always while the node is not ready, or had no
  /// route to it when last asked, or a list of saved servers that failed to
  /// read: what a screen says instead of waiting for the server. Null when it
  /// is not refused, or refused for anything else (a tailnet address set to
  /// Automatic, a refusal still pending, a list still loading).
  TailscaleRefusalReason? alwaysRefusalFor(
    Uri uri, {
    ServerTailscaleRouting? routing,
  }) => switch (decideByLastAnswer(
    uri,
    explicitOverride: routing,
    waited: false,
  )) {
    TailscaleRefusedRoute(:final reason, always: true, pending: false) ||
    TailscaleRefusedRoute(
      reason: TailscaleRefusalReason.notAllowed && final reason,
    ) => reason,
    TailscaleRefusedRoute(always: false) when _overridesLoaded =>
      switch (decide(uri, explicitOverride: routing, waited: true)) {
        TailscaleRefusedRoute(
          reason: TailscaleRefusalReason.savedServersUnread,
        ) =>
          TailscaleRefusalReason.savedServersUnread,
        _ => null,
      },
    _ => null,
  };

  /// What [decide] says, but a server set to Always the node last had no
  /// route to is refused, and one whose device last turned this one away: for
  /// what is told, or waits, without a request that would ask the node now.
  TailscaleRouteDecision decideByLastAnswer(
    Uri uri, {
    ServerTailscaleRouting? explicitOverride,
    bool? waited,
  }) => switch (decide(
    uri,
    explicitOverride: explicitOverride,
    waited: waited,
  )) {
    TailscaleProxyRoute(always: true) when _routes.lacks(uri.host) => _noRoute,
    TailscaleProxyRoute(:final always) when _notAllowed.names(uri) =>
      TailscaleRefusedRoute(TailscaleRefusalReason.notAllowed, always: always),
    final decision => decision,
  };

  static const _noRoute = TailscaleRefusedRoute(
    TailscaleRefusalReason.noRoute,
    always: true,
  );

  /// Decides whether [uri] goes direct, through the loopback `tsnet` proxy,
  /// or nowhere. An [explicitOverride] of Always or Direct only is the asking
  /// connection's own route. Automatic follows the route saved for the
  /// address, the one every client of it takes (sockets, images and web
  /// views too). Only the check of an address about to be saved asks a router
  /// that counts it as saved already ([withSaved]): an address going from
  /// Always to Automatic is then checked as Automatic, unless another saved
  /// connection keeps it at Always.
  ///
  /// A request that needs the node (Always, or a tailnet address while
  /// inbuilt Tailscale is on) is refused while the node is not ready, never
  /// sent on the ordinary network. The refusal is pending while the node is
  /// starting or the settings are unread; once [waited] for, Always and a
  /// tailnet address with the switch on stay refused, and a tailnet address
  /// whose switch never became known goes direct, as when it is off.
  ///
  /// Through a ready node, a server set to Always is reached over the tailnet
  /// or refused: the node hands an address it has no route to to the
  /// ordinary network otherwise (#1864). The waiting client asks for the
  /// route first ([askForRoute]), and the request it then opens is refused
  /// here when there is none, so the refusal says why. Any other, such as a
  /// redirect to another host or a web view's, goes by no earlier answer:
  /// the proxy refuses it.
  ///
  /// A request that names no routing waits while a saved-server list is
  /// still loading, since a server in it may be set to Always, and decides
  /// again when the lists arrive. Once [waited] for, it follows the
  /// overrides known so far, unless a list that may hold a server set to
  /// Always is unread, never loaded or failed: then one that would go
  /// direct is refused, since a server set to Always in it is not known
  /// here (#1864). That refusal is pending until the request has waited, so
  /// a list that loads meanwhile lets it go.
  ///
  /// [waited] defaults to whether the request is opening after its wait
  /// (the waiting client opens it so), so every rule it is asked through,
  /// a caller's own included, decides it as waited for. A caller that ran
  /// its own wait says so.
  TailscaleRouteDecision decide(
    Uri uri, {
    ServerTailscaleRouting? explicitOverride,
    bool? waited,
  }) {
    final hasWaited = waited ?? Zone.current[_waitedZoneKey] == true;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' &&
        scheme != 'https' &&
        scheme != 'ws' &&
        scheme != 'wss') {
      return const TailscaleDirectRoute();
    }

    final host = tailscaleHostKey(uri.host);
    if (host.isEmpty) return const TailscaleDirectRoute();

    final explicit =
        explicitOverride != null &&
            explicitOverride != ServerTailscaleRouting.auto
        ? explicitOverride
        : null;
    // A request naming no routing waits for the saved servers wherever it
    // goes: one on this device or at the coordination server may be set to
    // Always too.
    if (explicit == null && !_overridesLoaded && !hasWaited) {
      return const TailscaleRefusedRoute(
        TailscaleRefusalReason.starting,
        pending: true,
      );
    }
    // What would go direct could be a server set to Always in a list not
    // read; what goes through the node already goes as Always would.
    final direct = explicit == null && _heldBack
        ? _heldBackRoute(hasWaited: hasWaited)
        : const TailscaleDirectRoute();
    // This device, and the coordination server, are reached direct, unless
    // a server there is set to Always: Always wins (#1860). The node's own
    // control traffic never comes through here; the Go library makes it.
    if ((isLoopbackHost(uri.host) || _isControlPlaneHost(host)) &&
        (explicit ?? _lookupServerOverride(uri)) !=
            ServerTailscaleRouting.always) {
      return direct;
    }
    final routing = explicit ?? _lookupServerOverride(uri);
    if (routing == ServerTailscaleRouting.never) return direct;

    final bool needsNode;
    if (routing == ServerTailscaleRouting.always) {
      needsNode = true;
    } else if (!isTailscaleTargetHost(
      uri.host,
      magicDnsSuffix: _status.magicDnsSuffix,
      knownPeerHosts: _peerHosts,
    )) {
      needsNode = false;
    } else if (!_switchKnown) {
      if (!hasWaited) {
        return const TailscaleRefusedRoute(
          TailscaleRefusalReason.starting,
          pending: true,
        );
      }
      needsNode = false;
    } else {
      // Off, or not in this build: the system Tailscale app may carry it.
      needsNode =
          _config.enabled &&
          _status.state != TailscaleConnectionState.unavailable;
    }
    if (!needsNode) return direct;

    final always = routing == ServerTailscaleRouting.always;
    if (_config.enabled && _status.hasProxyReady) {
      if (always && Zone.current[_noRouteZoneKey] == host) return _noRoute;
      // Held back, this may be a server set to Always in a list not read.
      return _proxyDecision(
        tailnetOnly: always || (explicit == null && _heldBack),
        always: always,
      );
    }
    final reason = _notReadyReason();
    return TailscaleRefusedRoute(
      reason,
      pending: !hasWaited && reason == TailscaleRefusalReason.starting,
      always: always,
    );
  }

  /// The refusal of a request held back for a list not read: the list may
  /// still load while it waits, and is the reason once it has.
  static TailscaleRefusedRoute _heldBackRoute({required bool hasWaited}) =>
      hasWaited
      ? const TailscaleRefusedRoute(TailscaleRefusalReason.savedServersUnread)
      : const TailscaleRefusedRoute(
          TailscaleRefusalReason.starting,
          pending: true,
        );

  TailscaleRefusalReason _notReadyReason() {
    if (!_switchKnown) return TailscaleRefusalReason.starting;
    if (_status.state == TailscaleConnectionState.unavailable) {
      return TailscaleRefusalReason.notInBuild;
    }
    if (!_config.enabled) return TailscaleRefusalReason.off;
    return switch (_status.state) {
      TailscaleConnectionState.needsLogin => TailscaleRefusalReason.needsLogin,
      TailscaleConnectionState.error => TailscaleRefusalReason.error,
      _ => TailscaleRefusalReason.starting,
    };
  }

  /// The decision for [uri] when it is not the account's own server: what
  /// [decide] says, in every state, so a request it refuses is refused here
  /// too. The node carries it only to a device it resolves itself, named by
  /// its MagicDNS name or a Tailscale address, or to a server saved as
  /// Always; a short host name stays off it (the node may look it up in
  /// ordinary DNS, and so reach the local network).
  TailscaleRouteDecision peerDecision(Uri uri) {
    final decision = decide(uri);
    if (decision is! TailscaleProxyRoute) return decision;
    if (_isPeerAddress(uri.host) ||
        _lookupServerOverride(uri) == ServerTailscaleRouting.always) {
      return decision;
    }
    // Held back, a host off the node could be a server set to Always in a
    // list not read, as [decide] refuses what would go direct.
    if (_heldBack) {
      return _heldBackRoute(hasWaited: Zone.current[_waitedZoneKey] == true);
    }
    return const TailscaleDirectRoute();
  }

  /// Whether [uri] names a device the node lists, by MagicDNS name or
  /// Tailscale address: one the node resolves itself.
  bool isTailnetPeer(Uri uri) => _isPeerAddress(uri.host);

  /// Whether [rawHost] is a listed device's MagicDNS name or address. A
  /// device's address is matched only by an address, never by a name whose
  /// key reads like one (`100.64.1.20..`), which the node would look up.
  bool _isPeerAddress(String rawHost) {
    final key = tailscaleHostKey(rawHost);
    if (!_peerAddresses.contains(key)) return false;
    return tailscaleKeyAddressBytes(key) == null ||
        tailscaleHostAddressBytes(rawHost) != null;
  }

  /// The proxy route [peerDecision] gives [uri], or null.
  TailscaleProxyRoute? peerRoute(Uri uri) {
    final route = peerDecision(uri);
    return route is TailscaleProxyRoute ? route : null;
  }

  /// Returns a `dart:io` `HttpClient.findProxy` string for [uri]; throws
  /// [TailscaleRouteRefused] for a request [decide] refuses.
  String findProxyForUri(
    Uri uri, {
    ServerTailscaleRouting? explicitOverride,
    Map<String, String>? environment,
  }) {
    final decision = decide(uri, explicitOverride: explicitOverride);
    switch (decision) {
      case TailscaleProxyRoute():
        witnessedThrough(uri);
        return decision.findProxyDirective;
      case TailscaleRefusedRoute(:final reason, :final pending, :final always):
        // dart:io fails the request with this before it opens a connection
        // or looks up the host.
        throw witnessed(
          TailscaleRouteRefused(
            reason,
            pending: pending,
            always: always,
            uri: uri,
            routing: explicitOverride,
          ),
        );
      case TailscaleDirectRoute():
        witnessedThrough(uri);
        return HttpClient.findProxyFromEnvironment(
          uri,
          environment: environment,
        );
    }
  }

  /// Returns the proxy credentials if `(host, port)` matches our active local
  /// Tailscale proxy, or null otherwise. A null [port] checks the host only,
  /// for a challenge that does not say which port asked.
  ({String username, String password})? credentialsForProxy(
    String host,
    int? port,
  ) {
    if (!_status.hasProxyReady) return null;
    if (port != null && port != _status.proxyPort) return null;
    final cleanHost = tailscaleHostKey(host);
    if (cleanHost != '127.0.0.1' && cleanHost != 'localhost') return null;
    return (username: _status.proxyUsername!, password: _status.proxyPassword!);
  }

  /// Domains that WebViews should match for Tailscale proxying in smart mode.
  List<String> webViewMatchDomains() {
    final domains = <String>{'*.ts.net'};
    final suffix = tailscaleHostKey(_status.magicDnsSuffix ?? '');
    if (suffix.isNotEmpty) {
      domains.add(suffix);
      domains.add('*.$suffix');
    }
    for (final peer in _status.peers) {
      final dns = tailscaleHostKey(peer.dnsName);
      if (dns.isNotEmpty) domains.add(dns);
      final host = tailscaleHostKey(peer.hostName);
      if (host.isNotEmpty) domains.add(host);
      for (final ip in peer.tailscaleIps) {
        final clean = tailscaleHostKey(ip);
        if (clean.isNotEmpty) domains.add(clean);
      }
    }
    domains.addAll(alwaysHosts);
    return domains.toList(growable: false);
  }

  /// Hosts of servers saved as [ServerTailscaleRouting.never], and of drafts
  /// held so ([holdDraft]). A web view's proxy rules work by host, so every
  /// port on such a host stays direct. Always on the host wins, saved or a
  /// draft's. One that is not a plain host ([_plainHost]) is not left out.
  Set<String> get directOnlyHosts {
    final always = alwaysHosts;
    return {
      for (final entry in _hostOverrides.entries)
        if (entry.value == ServerTailscaleRouting.never) entry.key,
      for (final draft in _directDrafts.values) draft.host,
    }.where(_plainHost.hasMatch).toSet().difference(always);
  }

  /// Hosts of servers saved as [ServerTailscaleRouting.always], and of
  /// drafts held as Always ([holdDraft]).
  Set<String> get alwaysHosts => {
    for (final entry in _hostOverrides.entries)
      if (entry.value == ServerTailscaleRouting.always) entry.key,
    ..._drafts.values,
  };

  /// [webViewMatchDomains] for a proxy that cannot also exclude hosts
  /// (Android's reverse bypass): a [ServerTailscaleRouting.never] host is
  /// left out, and cut out of any wildcard that would cover it. Chromium
  /// compares a name as the page wrote it, so all of it is given with the
  /// root's dot at the end too.
  List<String> webViewProxiedDomains() =>
      _withoutDirectOnly(webViewMatchDomains());

  List<String> _withoutDirectOnly(List<String> domains) {
    final direct = directOnlyHosts;
    return {
      for (final domain in domains)
        if (domain.startsWith('*.')) ...[
          ...wildcardWithout(domain, direct),
          ...wildcardWithout('$domain.', direct.map((host) => '$host.')),
        ] else if (!direct.contains(domain)) ...[
          // Without brackets its last group reads as a port, mostly a bad one,
          // for which Chromium refuses the whole list.
          domain.contains(':') ? '[$domain]' : domain,
          if (tailscaleKeyAddressBytes(domain) == null) '$domain.',
        ],
    }.toList();
  }

  /// Whether a web view rule made now refuses the tailnet: the switch is on,
  /// or not read yet, which is not off.
  bool get _tailnetRefused =>
      (_config.enabled || !_switchKnown) &&
      _status.state != TailscaleConnectionState.unavailable;

  /// Domains a web view must not reach while the node is not ready: servers
  /// saved as Always, and the tailnet's while inbuilt Tailscale is on. Given
  /// with [webViewExcludedDomains], which keeps Direct only hosts out; empty
  /// when nothing needs the node.
  List<String> webViewRefusedDomains() {
    return _tailnetRefused ? webViewMatchDomains() : alwaysHosts.toList();
  }

  /// [webViewRefusedDomains] for a proxy that cannot also exclude hosts
  /// (Android's reverse bypass), as [webViewProxiedDomains] is. While inbuilt
  /// Tailscale is on, it also names the Tailscale address ranges: a device
  /// not yet known by name is reached by address, which no host list names,
  /// and Android's bypass rules (Chromium's) take address ranges. A Direct
  /// only server's address is cut out of them, as its name is out of the
  /// wildcards.
  List<String> webViewRefusedProxiedDomains() {
    return [
      ..._withoutDirectOnly(webViewRefusedDomains()),
      if (_tailnetRefused)
        ...addressRangesWithout(
          kTailscaleAddressRanges,
          directOnlyHosts.where(
            (host) =>
                _addressHosts.contains(host) ||
                _directDrafts.values.any(
                  (draft) => draft.literal && draft.host == host,
                ),
          ),
        ),
    ];
  }

  /// Domains that WebViews must bypass (loopback, control plane, and servers
  /// explicitly set to [ServerTailscaleRouting.never]). [alsoAlways] names
  /// hosts counted as set to Always, as a server not saved yet.
  List<String> webViewExcludedDomains({
    Iterable<String> alsoAlways = const [],
  }) {
    final always = {...alwaysHosts, ...alsoAlways};
    bool covers(String domain) =>
        always.any((host) => webViewDomainNames(domain, host));
    final excluded = <String>{'localhost', '127.0.0.1', '::1'};
    final controlUri = tailscaleServerUri(_config.controlUrl);
    if (controlUri != null && controlUri.host.isNotEmpty) {
      excluded.add(tailscaleHostKey(controlUri.host));
    } else {
      // A wildcard covering a server set to Always would let the web view
      // reach it direct: the control server is then named instead.
      excluded.addAll(
        covers('tailscale.com')
            ? const ['controlplane.tailscale.com', 'login.tailscale.com']
            : const ['*.tailscale.com'],
      );
      if (!covers('tailscale.io')) excluded.add('*.tailscale.io');
    }
    excluded
      ..addAll(directOnlyHosts)
      // Always wins over this device, the control server and a Direct only
      // server ([decide]), also beneath one: an excluded domain names the
      // hosts under it.
      ..removeWhere(covers);
    return excluded.toList(growable: false);
  }

  /// Whether a web view's rule [domain] may name [host]: the host itself
  /// and the hosts under it, with a leading `*.` only those under it. A
  /// leading `.` is read as naming the host too, as the Mac's guard reads it.
  static bool webViewDomainNames(String domain, String host) {
    if (domain.startsWith('*.')) return host.endsWith(domain.substring(1));
    final name = domain.startsWith('.') ? domain.substring(1) : domain;
    return host == name || host.endsWith('.$name');
  }

  TailscaleProxyRoute _proxyDecision({
    required bool tailnetOnly,
    required bool always,
  }) => TailscaleProxyRoute(
    always: always,
    host: '127.0.0.1',
    port: _status.proxyPort,
    username: tailnetOnly
        ? _status.proxyTailnetUsername!
        : _status.proxyUsername!,
    password: _status.proxyPassword!,
  );

  /// The routings saved for [uri]'s origin, one for each server saved there;
  /// empty when no server is. A saved server's routing, not one a client
  /// named when it was made, is what holds for it now.
  Set<ServerTailscaleRouting> savedRoutings(Uri uri) =>
      Set.unmodifiable(_savedOrigins[tailscaleOriginKey(uri)] ?? const []);

  /// A saved server's own origin keeps its own routing, Automatic included;
  /// a port no saved server owns, on a host with a server saved as Always,
  /// is Always too.
  ServerTailscaleRouting _lookupServerOverride(Uri uri) {
    final origin = tailscaleOriginKey(uri);
    if (_originOverrides[origin] case final saved?) return saved;
    if (_savedOrigins.containsKey(origin)) return ServerTailscaleRouting.auto;
    return _hostsWithAlways.contains(tailscaleHostKey(uri.host))
        ? ServerTailscaleRouting.always
        : ServerTailscaleRouting.auto;
  }

  bool _isControlPlaneHost(String host) {
    final customControl = tailscaleServerUri(_config.controlUrl);
    if (customControl != null && customControl.host.isNotEmpty) {
      return host == tailscaleHostKey(customControl.host);
    }
    return host == 'controlplane.tailscale.com' ||
        host.endsWith('.tailscale.com') ||
        host == 'tailscale.com' ||
        host.endsWith('.tailscale.io');
  }

  /// Whether [host] identifies a Tailscale destination (MagicDNS `.ts.net`,
  /// CGNAT `100.64.0.0/10`, Tailscale IPv6 ULA `fd7a:115c:a1e0::/48`, custom
  /// MagicDNS suffix, or a known peer's hostname/FQDN/IP).
  static bool isTailscaleTargetHost(
    String rawHost, {
    String? magicDnsSuffix,
    Set<String> knownPeerHosts = const <String>{},
  }) {
    final host = tailscaleHostKey(rawHost);
    if (host.isEmpty) return false;
    if (host == 'ts.net' || host.endsWith('.ts.net')) return true;

    final suffix = tailscaleHostKey(magicDnsSuffix ?? '');
    if (suffix.isNotEmpty && (host == suffix || host.endsWith('.$suffix'))) {
      return true;
    }

    if (knownPeerHosts.contains(host)) return true;
    if (isTailscaleIpv4(rawHost) || isTailscaleIpv6(rawHost)) return true;
    return false;
  }

  /// RFC 6598 CGNAT range (`100.64.0.0/10`) used by Tailscale IPv4 addresses.
  static bool isTailscaleIpv4(String rawHost) {
    final bytes = tailscaleHostAddressBytes(rawHost);
    if (bytes == null || bytes.length != 4) return false;
    return bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127;
  }

  /// Tailscale IPv6 ULA range (`fd7a:115c:a1e0::/48`).
  static bool isTailscaleIpv6(String rawHost) {
    final bytes = tailscaleHostAddressBytes(rawHost);
    if (bytes == null || bytes.length != 16) return false;
    return bytes[0] == 0xfd &&
        bytes[1] == 0x7a &&
        bytes[2] == 0x11 &&
        bytes[3] == 0x5c &&
        bytes[4] == 0xa1 &&
        bytes[5] == 0xe0;
  }

  static bool isLoopbackHost(String rawHost) {
    final host = tailscaleHostKey(rawHost);
    if (host == 'localhost' || host.endsWith('.localhost')) return true;
    final bytes = tailscaleHostAddressBytes(rawHost);
    if (bytes == null) return false;
    return bytes.length == 4
        ? bytes[0] == 127 || bytes.every((byte) => byte == 0)
        : bytes.take(15).every((byte) => byte == 0) && bytes[15] == 1;
  }
}

/// Applies [TailscaleRouter] proxy routing and loopback credentials onto
/// [client]. [routerFor], when given, is asked for the router that routes
/// each request ([TailscaleRouter.withSaved]).
void applyTailscaleProxyToHttpClient(
  HttpClient client, {
  TailscaleRouter? router,
  TailscaleRouter Function()? routerFor,
  ServerTailscaleRouting? explicitOverride,
}) {
  final activeRouter = router ?? TailscaleRouter.instance;
  client.findProxy = (Uri uri) => (routerFor?.call() ?? activeRouter)
      .findProxyForUri(uri, explicitOverride: explicitOverride);
  client.authenticateProxy =
      (String host, int port, String scheme, String? realm) async {
        final creds = activeRouter.credentialsForProxy(host, port);
        if (creds == null) return false;
        client.addProxyCredentials(
          host,
          port,
          realm ?? '',
          HttpClientBasicCredentials(creds.username, creds.password),
        );
        return true;
      };
}

/// Process-wide [HttpOverrides] that routes all `dart:io` [HttpClient]
/// traffic (Dio, WebSockets, Socket.IO, image caches, etc.) through
/// [TailscaleRouter] when inbuilt Tailscale is active.
final class TailscaleHttpOverrides extends HttpOverrides {
  TailscaleHttpOverrides({TailscaleRouter? router, HttpOverrides? previous})
    : _router = router ?? TailscaleRouter.instance,
      _previous = previous;

  final TailscaleRouter _router;
  final HttpOverrides? _previous;

  /// Installs [TailscaleHttpOverrides] as [HttpOverrides.global] if not already
  /// installed.
  static void install({TailscaleRouter? router}) {
    final current = HttpOverrides.current;
    if (current is TailscaleHttpOverrides) return;
    HttpOverrides.global = TailscaleHttpOverrides(
      router: router,
      previous: current,
    );
  }

  /// These overrides for [router]: what they wrap is kept, so a client made
  /// through the result still goes through whatever was installed before.
  TailscaleHttpOverrides forRouter(TailscaleRouter router) =>
      TailscaleHttpOverrides(router: router, previous: _previous);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = _NodeWaitingHttpClient(
      _previous != null
          ? _previous.createHttpClient(context)
          : super.createHttpClient(context),
      _router,
      context,
      connects: _previous == null,
    );
    applyTailscaleProxyToHttpClient(client, router: _router);
    return client;
  }
}

/// Tailscale's address ranges, as Android's web view bypass rules write
/// them: IPv4 `100.64.0.0/10` and IPv6 `fd7a:115c:a1e0::/48`.
const List<String> kTailscaleAddressRanges = [
  '100.64.0.0/10',
  'fd7a:115c:a1e0::/48',
];

/// A loopback port nothing listens on (TCP port 1, long unassigned): a web
/// view sent there for a host that needs the node fails to load it, rather
/// than reach it on the ordinary network.
const int kRefusingLoopbackPort = 1;

/// How long a request waits for the node while it starts, before it is
/// refused: long enough for a node with saved keys to connect at launch.
const Duration kTailscaleNodeWait = Duration(seconds: 10);

/// Set while a request opens after its wait: its refusal is then final.
final Object _waitedZoneKey = Object();

/// The host, as [tailscaleHostKey] writes it, the node has just said it has
/// no route to, while the request that asked opens.
final Object _noRouteZoneKey = Object();

typedef _ConnectionFactory = Future<ConnectionTask<Socket>> Function(
  Uri url,
  String? proxyHost,
  int? proxyPort,
);

/// An [HttpClient] whose requests first wait, up to [kTailscaleNodeWait],
/// while its proxy rule refuses them only because the node is starting.
/// The wait asks the client's own rule, so a server's explicit routing
/// counts; everything else is the inner client's.
final class _NodeWaitingHttpClient implements HttpClient {
  /// [connects] is false for an inner client that may have its own way to
  /// connect, which cannot be read from it: it is left that way.
  _NodeWaitingHttpClient(
    this._inner,
    this._router,
    this._context, {
    required bool connects,
  }) : _connects = connects,
       _madeAt = _router._savedChanges {
    if (connects) _inner.connectionFactory = _connect;
  }

  final HttpClient _inner;
  final TailscaleRouter _router;
  final SecurityContext? _context;
  final int _madeAt;
  final bool _connects;
  _ConnectionFactory? _connectionFactory;
  bool Function(X509Certificate cert, String host, int port)?
  _badCertificateCallback;
  void Function(String line)? _keyLog;

  /// Connects as the inner client would by itself, or with the factory set
  /// on this one, and keeps count of what goes straight to its host.
  Future<ConnectionTask<Socket>> _connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) {
    final given = _connectionFactory;
    if (proxyHost != null) {
      Future<ConnectionTask<Socket>> connect() async =>
          given?.call(uri, proxyHost, proxyPort) ??
          Socket.startConnect(proxyHost, proxyPort!);
      final nodes = _router._status.carries('PROXY $proxyHost:$proxyPort');
      if (!nodes) return connect();
      return _router._throughNode.open(uri, () async {
        final task = await connect();
        _router.nodeWatch?.follow(task, proxyPort!);
        return task;
      });
    }
    if (_router._isOutdated(uri, _madeAt)) {
      throw const SocketException('This server now always uses Tailscale');
    }
    return _router._direct.open(uri, () {
      if (given != null) return given(uri, null, null);
      if (uri.isScheme('http')) return Socket.startConnect(uri.host, uri.port);
      if (!uri.isScheme('https')) {
        // The inner client checks this only while it has no factory.
        throw ArgumentError("Unsupported scheme '${uri.scheme}' in URI $uri");
      }
      final accepts = _badCertificateCallback;
      return SecureSocket.startConnect(
        uri.host,
        uri.port,
        context: _context,
        onBadCertificate: (certificate) =>
            accepts?.call(certificate, uri.host, uri.port) ?? false,
        keyLog: _keyLog,
      );
    });
  }
  String Function(Uri url)? _findProxy;

  /// Opens [url] with [open], after waiting while the rule says pending.
  Future<HttpClientRequest> _afterWait(
    Uri url,
    Future<HttpClientRequest> Function() open,
  ) async {
    if (_asks(url, _router._status.carries)) await _router.nodeWatch?.beforeRequest();
    final zone = <Object, Object>{
      if (await _waitedForNode(url)) _waitedZoneKey: true,
    };
    // Under the same rule the request opens under.
    if (runZoned(() => _asks(url, _router._isTailnetOnly), zoneValues: zone) &&
        await _hasNoRoute(url)) {
      zone[_noRouteZoneKey] = tailscaleHostKey(url.host);
    }
    Future<HttpClientRequest> opened() =>
        zone.isEmpty ? open() : runZoned(open, zoneValues: zone);
    // Without a node, no redirect leads through one either.
    return _router._status.hasProxyReady
        ? _router._notAllowed.open(opened)
        : opened();
  }

  /// Whether [says] holds for where the rule sends [url].
  bool _asks(Uri url, bool Function(String route) says) {
    final rule = _findProxy;
    if (rule == null) return false;
    try {
      return says(rule(url));
    } catch (_) {
      return false;
    }
  }

  /// Asks the node; fails as a closed client's open does once [close] is
  /// forced meanwhile.
  Future<bool> _hasNoRoute(Uri url) async {
    final closed = Completer<void>();
    _waking.add(closed);
    try {
      final answer = await Future.any<TailscaleRouteAnswer?>([
        _router.askForRoute(url),
        closed.future.then((_) => null),
      ]);
      if (_forceClosed) throw StateError('Client is closed');
      return answer == TailscaleRouteAnswer.none;
    } finally {
      _waking.remove(closed);
    }
  }

  /// The waits under way, each woken by a change or by [close].
  final Set<Completer<void>> _waking = <Completer<void>>{};
  bool _forceClosed = false;

  /// Closed, forced or not: a new open fails before any wait, as the inner
  /// client's would.
  bool _closed = false;

  /// Whether the wait ran out with the request still pending. Fails as a
  /// closed client's open does once [close] is forced meanwhile.
  Future<bool> _waitedForNode(Uri url) async {
    if (_closed) throw StateError('Client is closed');
    final rule = _findProxy;
    if (rule == null || !_pending(rule, url)) return false;
    var timedOut = false;
    Completer<void>? wake;
    void wakeUp() {
      final waking = wake;
      if (waking != null && !waking.isCompleted) waking.complete();
    }

    final timer = Timer(kTailscaleNodeWait, () {
      timedOut = true;
      wakeUp();
    });
    final changes = _router.changes.listen((_) => wakeUp());
    try {
      while (_pending(rule, url)) {
        if (_forceClosed) throw StateError('Client is closed');
        if (timedOut) return true;
        final waking = wake = Completer<void>();
        _waking.add(waking);
        await waking.future;
        _waking.remove(waking);
      }
      if (_forceClosed) throw StateError('Client is closed');
      return false;
    } finally {
      timer.cancel();
      unawaited(changes.cancel());
    }
  }

  static bool _pending(String Function(Uri url) rule, Uri url) {
    try {
      rule(url);
      return false;
    } on TailscaleRouteRefused catch (refusal) {
      return refusal.pending;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    // A WebSocket's URL without a port comes with port 0, which the inner
    // client puts right only where it connects by itself.
    final at = url.port == 0
        ? url.replace(port: url.isScheme('https') ? 443 : 80)
        : url;
    // An address can be saved from before such names were converted.
    final host = networkHost(at.host);
    final to = host == at.host ? at : at.replace(host: host);
    return _afterWait(to, () => _inner.openUrl(method, to));
  }

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) => _afterWait(
    Uri(scheme: 'http', host: host, port: port, path: path),
    () => _inner.open(method, host, port, path),
  );

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('get', url);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('post', url);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('put', url);
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('delete', url);
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('patch', url);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('head', url);
  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('get', host, port, path);
  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      open('post', host, port, path);
  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      open('put', host, port, path);
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      open('delete', host, port, path);
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      open('patch', host, port, path);
  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      open('head', host, port, path);

  @override
  set findProxy(String Function(Uri url)? f) {
    _findProxy = f;
    _inner.findProxy = f == null
        ? null
        : RequestHops.noting(f, (route) => _router._status.carries(route));
  }

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;
  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;
  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;
  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;
  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;
  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;
  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);
  @override
  set connectionFactory(_ConnectionFactory? f) {
    _connectionFactory = f;
    _inner.connectionFactory = _connects || f != null ? _connect : null;
  }
  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;
  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);
  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) {
    _badCertificateCallback = callback;
    _inner.badCertificateCallback = callback;
  }
  @override
  set keyLog(Function(String line)? callback) {
    _keyLog = callback;
    _inner.keyLog = callback;
  }
  @override
  void close({bool force = false}) {
    _closed = true;
    if (force) {
      _forceClosed = true;
      for (final waking in _waking.toList()) {
        if (!waking.isCompleted) waking.complete();
      }
    }
    _inner.close(force: force);
  }
}

/// A host a web view rule can name alone. One with an empty label, such as
/// `.ts.net`, would name every host under it.
final _plainHost = RegExp(r'^(?!\.|.*\.\.)[a-z0-9._:-]+$');
