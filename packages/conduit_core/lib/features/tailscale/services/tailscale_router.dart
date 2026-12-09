import 'dart:io';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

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
  });

  final String host;
  final int port;
  final String username;
  final String password;

  /// Carries the credentials: `HttpClient` sends a CONNECT tunnel's first
  /// request without asking `authenticateProxy`, and fails on its 407.
  String get findProxyDirective => 'PROXY $username:$password@$host:$port';
}

/// Evaluates whether outbound HTTP/WebSocket URIs should traverse Conduit's
/// embedded `tsnet` loopback proxy, honoring global routing mode, smart
/// Tailscale host detection, and per-server overrides.
final class TailscaleRouter {
  TailscaleRouter();

  /// Process-wide singleton read by [TailscaleHttpOverrides] and
  /// `ServerTlsHttpClientFactory`.
  static final TailscaleRouter instance = TailscaleRouter();

  TailscaleConfig _config = const TailscaleConfig();
  TailscaleStatus _status = const TailscaleStatus();

  /// Normalized origin (`scheme://host:port` or `host`) -> per-server override.
  final Map<String, ServerTailscaleRouting> _originOverrides = {};
  final Map<String, ServerTailscaleRouting> _hostOverrides = {};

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
  }) {
    _config = config;
    _status = status;
    final hosts = <String>{};
    final addresses = <String>{};
    for (final peer in status.peers) {
      final host = _normalizeHost(peer.hostName);
      if (host.isNotEmpty) hosts.add(host);
      final dns = _normalizeHost(peer.dnsName);
      if (dns.isNotEmpty) {
        hosts.add(dns);
        addresses.add(dns);
      }
      for (final ip in peer.tailscaleIps) {
        final cleanIp = _normalizeHost(ip);
        if (cleanIp.isNotEmpty) {
          hosts.add(cleanIp);
          addresses.add(_canonicalHost(cleanIp));
        }
      }
    }
    _peerHosts = Set.unmodifiable(hosts);
    _peerAddresses = Set.unmodifiable(addresses);
  }

  /// Replaces the set of known per-server routing overrides.
  ///
  /// Each entry is `(baseUrl, routing)`. Only non-[ServerTailscaleRouting.auto]
  /// overrides need to be stored; `auto` entries are ignored.
  void setServerOverrides(
    Iterable<({String url, ServerTailscaleRouting routing})> entries,
  ) {
    _originOverrides.clear();
    _hostOverrides.clear();
    for (final entry in entries) {
      if (entry.routing == ServerTailscaleRouting.auto) continue;
      final uri = _parseServerUri(entry.url);
      if (uri == null || uri.host.isEmpty) continue;
      // When connections saved for one origin disagree, Direct only wins.
      final originKey = _originKey(uri);
      if (_originOverrides[originKey] != ServerTailscaleRouting.never) {
        _originOverrides[originKey] = entry.routing;
      }
      // Web view rules name hosts, not ports: when servers on one host
      // disagree, Direct only wins.
      final host = _normalizeHost(uri.host);
      if (_hostOverrides[host] != ServerTailscaleRouting.never) {
        _hostOverrides[host] = entry.routing;
      }
    }
  }

  /// Clears runtime state and overrides (for tests and sign-out).
  void reset() {
    _config = const TailscaleConfig();
    _status = const TailscaleStatus();
    _originOverrides.clear();
    _hostOverrides.clear();
    _peerHosts = const <String>{};
    _peerAddresses = const <String>{};
  }

  /// Decides whether [uri] should go direct or through the loopback `tsnet`
  /// proxy. An [explicitOverride] of Always or Direct only is the asking
  /// connection's own route. Automatic follows the route saved for the
  /// address, the one every client of it takes (sockets, images and web
  /// views too), so a draft set back to Automatic is tried on that route
  /// until it is saved.
  TailscaleRouteDecision decide(
    Uri uri, {
    ServerTailscaleRouting? explicitOverride,
  }) {
    if (!_config.enabled || !_status.hasProxyReady) {
      return const TailscaleDirectRoute();
    }

    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' &&
        scheme != 'https' &&
        scheme != 'ws' &&
        scheme != 'wss') {
      return const TailscaleDirectRoute();
    }

    final host = _normalizeHost(uri.host);
    if (host.isEmpty || isLoopbackHost(host)) {
      return const TailscaleDirectRoute();
    }

    // Never route the coordination server itself through tsnet to avoid loops.
    if (_isControlPlaneHost(host)) {
      return const TailscaleDirectRoute();
    }

    final effectiveOverride =
        (explicitOverride != null &&
            explicitOverride != ServerTailscaleRouting.auto)
        ? explicitOverride
        : _lookupServerOverride(uri);

    switch (effectiveOverride) {
      case ServerTailscaleRouting.never:
        return const TailscaleDirectRoute();
      case ServerTailscaleRouting.always:
        return _proxyDecision();
      case ServerTailscaleRouting.auto:
        break;
    }

    if (isTailscaleTargetHost(
      host,
      magicDnsSuffix: _status.magicDnsSuffix,
      knownPeerHosts: _peerHosts,
    )) {
      return _proxyDecision();
    }

    return const TailscaleDirectRoute();
  }

  /// The proxy route for [uri] when it names a device on the tailnet by its
  /// MagicDNS name or a Tailscale address, which the node resolves to that
  /// device itself; null otherwise. A short host name is left out: the node
  /// may look it up in ordinary DNS, and so reach the local network.
  TailscaleProxyRoute? peerRoute(Uri uri) {
    if (!_peerAddresses.contains(_canonicalHost(_normalizeHost(uri.host)))) {
      return null;
    }
    final route = decide(uri);
    return route is TailscaleProxyRoute ? route : null;
  }

  /// Returns a `dart:io` `HttpClient.findProxy` string for [uri].
  String findProxyForUri(
    Uri uri, {
    ServerTailscaleRouting? explicitOverride,
    Map<String, String>? environment,
  }) {
    final decision = decide(uri, explicitOverride: explicitOverride);
    if (decision is TailscaleProxyRoute) {
      return decision.findProxyDirective;
    }
    return HttpClient.findProxyFromEnvironment(uri, environment: environment);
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
    final cleanHost = _normalizeHost(host);
    if (cleanHost != '127.0.0.1' && cleanHost != 'localhost') return null;
    return (
      username: _status.proxyUsername!,
      password: _status.proxyPassword!,
    );
  }

  /// Domains that WebViews should match for Tailscale proxying in smart mode.
  List<String> webViewMatchDomains() {
    final domains = <String>{'*.ts.net'};
    final suffix = _normalizeHost(_status.magicDnsSuffix ?? '');
    if (suffix.isNotEmpty) {
      domains.add(suffix);
      domains.add('*.$suffix');
    }
    for (final peer in _status.peers) {
      final dns = _normalizeHost(peer.dnsName);
      if (dns.isNotEmpty) domains.add(dns);
      final host = _normalizeHost(peer.hostName);
      if (host.isNotEmpty) domains.add(host);
      for (final ip in peer.tailscaleIps) {
        final clean = _normalizeHost(ip);
        if (clean.isNotEmpty) domains.add(clean);
      }
    }
    domains.addAll(alwaysHosts);
    return domains.toList(growable: false);
  }

  /// Hosts of servers saved as [ServerTailscaleRouting.never]. A web view's
  /// proxy rules work by host, so every port on such a host stays direct.
  Set<String> get directOnlyHosts => {
    for (final entry in _hostOverrides.entries)
      if (entry.value == ServerTailscaleRouting.never) entry.key,
  };

  /// Hosts of servers saved as [ServerTailscaleRouting.always].
  Set<String> get alwaysHosts => {
    for (final entry in _hostOverrides.entries)
      if (entry.value == ServerTailscaleRouting.always) entry.key,
  };

  /// [webViewMatchDomains] for a proxy that cannot also exclude hosts
  /// (Android's reverse bypass): a [ServerTailscaleRouting.never] host is
  /// left out, and so is any wildcard that would cover it.
  List<String> webViewProxiedDomains() {
    final direct = directOnlyHosts;
    bool covers(String domain, String host) =>
        domain == host ||
        (domain.startsWith('*.') && host.endsWith(domain.substring(1)));
    return [
      for (final domain in webViewMatchDomains())
        if (!direct.any((host) => covers(domain, host))) domain,
    ];
  }

  /// Domains that WebViews must bypass (loopback, control plane, and servers
  /// explicitly set to [ServerTailscaleRouting.never]).
  List<String> webViewExcludedDomains() {
    final excluded = <String>{'localhost', '127.0.0.1', '::1'};
    final controlUri = _parseServerUri(_config.controlUrl);
    if (controlUri != null && controlUri.host.isNotEmpty) {
      excluded.add(_normalizeHost(controlUri.host));
    } else {
      excluded.add('*.tailscale.com');
      excluded.add('*.tailscale.io');
    }
    excluded.addAll(directOnlyHosts);
    return excluded.toList(growable: false);
  }

  TailscaleProxyRoute _proxyDecision() => TailscaleProxyRoute(
    host: '127.0.0.1',
    port: _status.proxyPort,
    username: _status.proxyUsername!,
    password: _status.proxyPassword!,
  );

  ServerTailscaleRouting _lookupServerOverride(Uri uri) =>
      _originOverrides[_originKey(uri)] ?? ServerTailscaleRouting.auto;

  bool _isControlPlaneHost(String host) {
    final customControl = _parseServerUri(_config.controlUrl);
    if (customControl != null && customControl.host.isNotEmpty) {
      return host == _normalizeHost(customControl.host);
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
    final host = _normalizeHost(rawHost);
    if (host.isEmpty) return false;
    if (host == 'ts.net' || host.endsWith('.ts.net')) return true;

    final suffix = _normalizeHost(magicDnsSuffix ?? '');
    if (suffix.isNotEmpty &&
        (host == suffix || host.endsWith('.$suffix'))) {
      return true;
    }

    if (knownPeerHosts.contains(host)) return true;
    if (isTailscaleIpv4(host) || isTailscaleIpv6(host)) return true;
    return false;
  }

  /// RFC 6598 CGNAT range (`100.64.0.0/10`) used by Tailscale IPv4 addresses.
  static bool isTailscaleIpv4(String rawHost) {
    final addr = InternetAddress.tryParse(_stripBrackets(rawHost));
    if (addr == null || addr.type != InternetAddressType.IPv4) return false;
    final bytes = addr.rawAddress;
    if (bytes.length != 4) return false;
    return bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127;
  }

  /// Tailscale IPv6 ULA range (`fd7a:115c:a1e0::/48`).
  static bool isTailscaleIpv6(String rawHost) {
    final addr = InternetAddress.tryParse(_stripBrackets(rawHost));
    if (addr == null || addr.type != InternetAddressType.IPv6) return false;
    final bytes = addr.rawAddress;
    if (bytes.length != 16) return false;
    return bytes[0] == 0xfd &&
        bytes[1] == 0x7a &&
        bytes[2] == 0x11 &&
        bytes[3] == 0x5c &&
        bytes[4] == 0xa1 &&
        bytes[5] == 0xe0;
  }

  static bool isLoopbackHost(String rawHost) {
    final host = _normalizeHost(rawHost);
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == '127.0.0.1' ||
        host == '::1' ||
        host == '0.0.0.0') {
      return true;
    }
    final addr = InternetAddress.tryParse(host);
    return addr?.isLoopback ?? false;
  }
}

/// Applies [TailscaleRouter] proxy routing and loopback credentials onto [client].
void applyTailscaleProxyToHttpClient(
  HttpClient client, {
  TailscaleRouter? router,
  ServerTailscaleRouting? explicitOverride,
}) {
  final activeRouter = router ?? TailscaleRouter.instance;
  client.findProxy = (Uri uri) => activeRouter.findProxyForUri(
    uri,
    explicitOverride: explicitOverride,
  );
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
  TailscaleHttpOverrides({
    TailscaleRouter? router,
    HttpOverrides? previous,
  }) : _router = router ?? TailscaleRouter.instance,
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

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = _previous != null
        ? _previous.createHttpClient(context)
        : super.createHttpClient(context);
    applyTailscaleProxyToHttpClient(client, router: _router);
    return client;
  }
}

String _normalizeHost(String raw) {
  var value = _stripBrackets(raw.trim().toLowerCase());
  while (value.endsWith('.')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// [host] with an IP address in its canonical text form.
String _canonicalHost(String host) {
  final address = InternetAddress.tryParse(host);
  if (address == null) return host;
  return InternetAddress.fromRawAddress(address.rawAddress).address;
}

String _stripBrackets(String value) {
  if (value.startsWith('[') && value.endsWith(']')) {
    return value.substring(1, value.length - 1);
  }
  return value;
}

Uri? _parseServerUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  var uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (!uri.hasScheme) {
    uri = Uri.tryParse('https://$trimmed');
  }
  return uri;
}

String _originKey(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  final normalizedScheme = switch (scheme) {
    'ws' => 'http',
    'wss' => 'https',
    _ => scheme,
  };
  final host = _canonicalHost(_normalizeHost(uri.host));
  final port = uri.hasPort
      ? uri.port
      : (normalizedScheme == 'https' ? 443 : 80);
  return '$normalizedScheme://$host:$port';
}
