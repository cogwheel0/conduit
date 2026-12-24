import 'package:meta/meta.dart';

/// Per-server routing override for inbuilt Tailscale.
enum ServerTailscaleRouting {
  /// Through the node when the host is on the tailnet, otherwise direct.
  auto('auto'),

  /// Always route this server through inbuilt Tailscale when enabled.
  always('always'),

  /// Never route this server through inbuilt Tailscale (always direct).
  never('never');

  const ServerTailscaleRouting(this.storageValue);

  final String storageValue;

  static ServerTailscaleRouting fromStorage(Object? value) {
    if (value == null) return auto;
    final raw = value.toString().trim().toLowerCase();
    for (final mode in values) {
      if (mode.storageValue == raw || mode.name.toLowerCase() == raw) {
        return mode;
      }
    }
    return auto;
  }
}

/// Lifecycle state of the embedded Tailscale (`tsnet`) node.
enum TailscaleConnectionState {
  disabled('disabled'),
  starting('starting'),
  needsLogin('needs_login'),
  connecting('connecting'),
  connected('connected'),
  stopping('stopping'),
  error('error'),
  unavailable('unavailable');

  const TailscaleConnectionState(this.wireValue);

  final String wireValue;

  static TailscaleConnectionState fromWire(Object? value) {
    final raw = value?.toString().trim().toLowerCase() ?? '';
    return switch (raw) {
      'disabled' || 'stopped' => TailscaleConnectionState.disabled,
      'starting' => TailscaleConnectionState.starting,
      'needs_login' || 'needslogin' => TailscaleConnectionState.needsLogin,
      'connecting' => TailscaleConnectionState.connecting,
      'connected' || 'running' => TailscaleConnectionState.connected,
      'stopping' => TailscaleConnectionState.stopping,
      'error' => TailscaleConnectionState.error,
      'unavailable' => TailscaleConnectionState.unavailable,
      _ => TailscaleConnectionState.disabled,
    };
  }
}

/// A machine visible on the user's tailnet.
@immutable
final class TailscalePeer {
  const TailscalePeer({
    required this.id,
    required this.hostName,
    required this.dnsName,
    this.tailscaleIps = const <String>[],
    this.os = '',
    this.online = false,
    this.active = false,
    this.tags = const <String>[],
  });

  final String id;
  final String hostName;
  final String dnsName;
  final List<String> tailscaleIps;
  final String os;
  final bool online;
  final bool active;
  final List<String> tags;

  /// First IPv4 Tailscale address (usually `100.x.y.z`), or first available IP.
  String? get primaryIp {
    for (final ip in tailscaleIps) {
      if (!ip.contains(':')) return ip;
    }
    return tailscaleIps.isNotEmpty ? tailscaleIps.first : null;
  }

  /// Display title: host name, falling back to MagicDNS or primary IP.
  String get displayName {
    if (hostName.trim().isNotEmpty) return hostName.trim();
    if (dnsName.trim().isNotEmpty) return dnsName.trim();
    return primaryIp ?? id;
  }

  /// URL populated when selecting this peer in an Add Server form.
  ///
  /// Prefers `https://<MagicDNS-FQDN>` when MagicDNS is available, falling back
  /// to `http://<Tailscale-IP>`.
  String? get preferredServerUrl {
    final cleanDns = dnsName.trim().replaceAll(RegExp(r'\.+$'), '');
    if (cleanDns.isNotEmpty) {
      return 'https://$cleanDns';
    }
    final ip = primaryIp?.trim();
    if (ip != null && ip.isNotEmpty) {
      if (ip.contains(':') && !ip.startsWith('[')) {
        return 'http://[$ip]';
      }
      return 'http://$ip';
    }
    return null;
  }

  factory TailscalePeer.fromJson(Map<String, dynamic> json) {
    return TailscalePeer(
      id: (json['id'] ?? '').toString(),
      hostName: (json['hostName'] ?? '').toString(),
      dnsName: (json['dnsName'] ?? '').toString().replaceAll(RegExp(r'\.+$'), ''),
      tailscaleIps: _stringList(json['tailscaleIps']),
      os: (json['os'] ?? '').toString(),
      online: json['online'] == true,
      active: json['active'] == true,
      tags: _stringList(json['tags']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'hostName': hostName,
    'dnsName': dnsName,
    'tailscaleIps': tailscaleIps,
    'os': os,
    'online': online,
    'active': active,
    'tags': tags,
  };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TailscalePeer &&
        other.id == id &&
        other.hostName == hostName &&
        other.dnsName == dnsName &&
        _listEquals(other.tailscaleIps, tailscaleIps) &&
        other.os == os &&
        other.online == online &&
        other.active == active &&
        _listEquals(other.tags, tags);
  }

  @override
  int get hashCode => Object.hash(
    id,
    hostName,
    dnsName,
    Object.hashAll(tailscaleIps),
    os,
    online,
    active,
    Object.hashAll(tags),
  );
}

/// Persisted (non-secret) configuration for Conduit's inbuilt Tailscale node.
@immutable
final class TailscaleConfig {
  const TailscaleConfig({
    this.enabled = false,
    this.controlUrl = '',
    this.hostname = '',
    this.hasAuthKey = false,
    this.hasSavedNode = false,
  });

  final bool enabled;

  /// Optional custom coordination server URL (e.g., Headscale). Empty uses
  /// Tailscale's default control plane.
  final String controlUrl;

  /// Optional custom node hostname. Empty defaults to a platform-appropriate
  /// `conduit` hostname.
  final String hostname;

  /// Whether a reusable/one-shot auth key is currently saved in secure storage.
  final bool hasAuthKey;

  /// Whether a node's keys are saved, as after a browser sign-in: signing out
  /// can remove them while Tailscale is off.
  final bool hasSavedNode;

  TailscaleConfig copyWith({
    bool? enabled,
    String? controlUrl,
    String? hostname,
    bool? hasAuthKey,
    bool? hasSavedNode,
  }) {
    return TailscaleConfig(
      enabled: enabled ?? this.enabled,
      controlUrl: controlUrl ?? this.controlUrl,
      hostname: hostname ?? this.hostname,
      hasAuthKey: hasAuthKey ?? this.hasAuthKey,
      hasSavedNode: hasSavedNode ?? this.hasSavedNode,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TailscaleConfig &&
        other.enabled == enabled &&
        other.controlUrl == controlUrl &&
        other.hostname == hostname &&
        other.hasAuthKey == hasAuthKey &&
        other.hasSavedNode == hasSavedNode;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    controlUrl,
    hostname,
    hasAuthKey,
    hasSavedNode,
  );
}

/// Live runtime status of the embedded Tailscale engine.
@immutable
final class TailscaleStatus {
  const TailscaleStatus({
    this.state = TailscaleConnectionState.disabled,
    this.backendState = 'Stopped',
    this.selfIp,
    this.selfIps = const <String>[],
    this.selfDnsName,
    this.selfHostName,
    this.tailnetName,
    this.magicDnsSuffix,
    this.authUrl,
    this.proxyPort = 0,
    this.proxyUsername,
    this.proxyPassword,
    this.proxyTailnetUsername,
    this.subnetRoutes = const <String>[],
    this.peers = const <TailscalePeer>[],
    this.errorMessage,
    this.nativeAvailable = true,
  });

  const TailscaleStatus.unavailable()
    : state = TailscaleConnectionState.unavailable,
      backendState = 'Unavailable',
      selfIp = null,
      selfIps = const <String>[],
      selfDnsName = null,
      selfHostName = null,
      tailnetName = null,
      magicDnsSuffix = null,
      authUrl = null,
      proxyPort = 0,
      proxyUsername = null,
      proxyPassword = null,
      proxyTailnetUsername = null,
      subnetRoutes = const <String>[],
      peers = const <TailscalePeer>[],
      errorMessage = null,
      nativeAvailable = false;

  final TailscaleConnectionState state;
  final String backendState;
  final String? selfIp;
  final List<String> selfIps;
  final String? selfDnsName;
  final String? selfHostName;
  final String? tailnetName;
  final String? magicDnsSuffix;
  final String? authUrl;
  final int proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  /// With [proxyPassword], the credentials of a request the proxy reaches
  /// over the tailnet or not at all.
  final String? proxyTailnetUsername;

  /// The addresses beyond the devices' own that the tailnet reaches.
  final List<String> subnetRoutes;
  final List<TailscalePeer> peers;
  final String? errorMessage;
  final bool nativeAvailable;

  bool get isConnected =>
      state == TailscaleConnectionState.connected && proxyPort > 0;

  bool get hasProxyReady =>
      isConnected &&
      proxyPort > 0 &&
      (proxyUsername?.isNotEmpty ?? false) &&
      (proxyPassword?.isNotEmpty ?? false) &&
      (proxyTailnetUsername?.isNotEmpty ?? false);

  List<TailscalePeer> get onlinePeers =>
      peers.where((peer) => peer.online).toList(growable: false);

  factory TailscaleStatus.fromNativeJson(Map<String, dynamic> json) {
    final peersRaw = json['peers'];
    final peers = <TailscalePeer>[
      if (peersRaw is List)
        for (final entry in peersRaw)
          if (entry is Map)
            TailscalePeer.fromJson(Map<String, dynamic>.from(entry)),
    ];
    return TailscaleStatus(
      state: TailscaleConnectionState.fromWire(json['state']),
      backendState: (json['backendState'] ?? '').toString(),
      selfIp: _nonEmpty(json['selfIp']),
      selfIps: _stringList(json['selfIps']),
      selfDnsName: _nonEmpty(json['selfDnsName']),
      selfHostName: _nonEmpty(json['selfHostName']),
      tailnetName: _nonEmpty(json['tailnetName']),
      magicDnsSuffix: _nonEmpty(json['magicDnsSuffix']),
      authUrl: _webUrl(json['authUrl']),
      proxyPort: (json['proxyPort'] is num)
          ? (json['proxyPort'] as num).toInt()
          : 0,
      proxyUsername: _nonEmpty(json['proxyUsername']),
      proxyPassword: _nonEmpty(json['proxyPassword']),
      proxyTailnetUsername: _nonEmpty(json['proxyTailnetUsername']),
      subnetRoutes: _stringList(json['subnetRoutes']),
      peers: List.unmodifiable(peers),
      errorMessage: _nonEmpty(json['errorMessage']),
      nativeAvailable: true,
    );
  }

  TailscaleStatus copyWith({
    TailscaleConnectionState? state,
    String? backendState,
    String? selfIp,
    bool clearSelfIp = false,
    List<String>? selfIps,
    String? selfDnsName,
    bool clearSelfDnsName = false,
    String? selfHostName,
    bool clearSelfHostName = false,
    String? tailnetName,
    bool clearTailnetName = false,
    String? magicDnsSuffix,
    bool clearMagicDnsSuffix = false,
    String? authUrl,
    bool clearAuthUrl = false,
    int? proxyPort,
    String? proxyUsername,
    bool clearProxyCredentials = false,
    String? proxyPassword,
    List<TailscalePeer>? peers,
    String? errorMessage,
    bool clearErrorMessage = false,
    bool? nativeAvailable,
  }) {
    return TailscaleStatus(
      state: state ?? this.state,
      backendState: backendState ?? this.backendState,
      selfIp: clearSelfIp ? null : selfIp ?? this.selfIp,
      selfIps: selfIps ?? this.selfIps,
      selfDnsName: clearSelfDnsName ? null : selfDnsName ?? this.selfDnsName,
      selfHostName: clearSelfHostName ? null : selfHostName ?? this.selfHostName,
      tailnetName: clearTailnetName ? null : tailnetName ?? this.tailnetName,
      magicDnsSuffix:
          clearMagicDnsSuffix ? null : magicDnsSuffix ?? this.magicDnsSuffix,
      authUrl: clearAuthUrl ? null : authUrl ?? this.authUrl,
      proxyPort: proxyPort ?? this.proxyPort,
      proxyUsername:
          clearProxyCredentials ? null : proxyUsername ?? this.proxyUsername,
      proxyPassword:
          clearProxyCredentials ? null : proxyPassword ?? this.proxyPassword,
      proxyTailnetUsername: clearProxyCredentials
          ? null
          : proxyTailnetUsername,
      subnetRoutes: subnetRoutes,
      peers: peers ?? this.peers,
      errorMessage:
          clearErrorMessage ? null : errorMessage ?? this.errorMessage,
      nativeAvailable: nativeAvailable ?? this.nativeAvailable,
    );
  }

  @override
  String toString() =>
      'TailscaleStatus(state=$state, selfIp=$selfIp, tailnet=$tailnetName, '
      'proxyPort=$proxyPort, peers=${peers.length}, nativeAvailable=$nativeAvailable)';

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TailscaleStatus &&
        other.state == state &&
        other.backendState == backendState &&
        other.selfIp == selfIp &&
        _listEquals(other.selfIps, selfIps) &&
        other.selfDnsName == selfDnsName &&
        other.selfHostName == selfHostName &&
        other.tailnetName == tailnetName &&
        other.magicDnsSuffix == magicDnsSuffix &&
        other.authUrl == authUrl &&
        other.proxyPort == proxyPort &&
        other.proxyUsername == proxyUsername &&
        other.proxyPassword == proxyPassword &&
        other.proxyTailnetUsername == proxyTailnetUsername &&
        _listEquals(other.subnetRoutes, subnetRoutes) &&
        _listEquals(other.peers, peers) &&
        other.errorMessage == errorMessage &&
        other.nativeAvailable == nativeAvailable;
  }

  @override
  int get hashCode => Object.hash(
    state,
    backendState,
    selfIp,
    Object.hashAll(selfIps),
    selfDnsName,
    selfHostName,
    tailnetName,
    magicDnsSuffix,
    authUrl,
    proxyPort,
    proxyUsername,
    proxyPassword,
    proxyTailnetUsername,
    Object.hashAll(subnetRoutes),
    Object.hashAll(peers),
    errorMessage,
    nativeAvailable,
  );
}

/// Combined config and live status snapshot exposed by [TailscaleController].
@immutable
final class TailscaleSnapshot {
  const TailscaleSnapshot({
    this.config = const TailscaleConfig(),
    this.status = const TailscaleStatus(),
    this.initialized = false,
  });

  final TailscaleConfig config;
  final TailscaleStatus status;
  final bool initialized;

  TailscaleSnapshot copyWith({
    TailscaleConfig? config,
    TailscaleStatus? status,
    bool? initialized,
  }) {
    return TailscaleSnapshot(
      config: config ?? this.config,
      status: status ?? this.status,
      initialized: initialized ?? this.initialized,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TailscaleSnapshot &&
        other.config == config &&
        other.status == status &&
        other.initialized == initialized;
  }

  @override
  int get hashCode => Object.hash(config, status, initialized);
}

String? _nonEmpty(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  return text.isEmpty ? null : text;
}

/// The control server's sign-in link is opened in a browser, so only an
/// http(s) page is kept.
String? _webUrl(Object? raw) {
  final text = _nonEmpty(raw);
  final uri = text == null ? null : Uri.tryParse(text);
  if (uri == null || uri.host.isEmpty) return null;
  return uri.isScheme('https') || uri.isScheme('http') ? text : null;
}

List<String> _stringList(Object? raw) {
  if (raw is! List) return const <String>[];
  return List.unmodifiable([
    for (final entry in raw)
      if (entry != null && entry.toString().trim().isNotEmpty)
        entry.toString().trim(),
  ]);
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
