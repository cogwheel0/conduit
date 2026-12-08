import 'dart:async';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'event_bus.dart';

/// Implements `tailscale.*` RPC methods and publishes `tailscale.changed`
/// whenever Conduit's embedded Tailscale config, status, auth URL, or peer
/// list changes.
final class TailscaleService {
  TailscaleService(this._container, {required EventBus events})
    : _events = events {
    _overridesSubscription = _container.listen<void>(
      tailscaleServerOverridesSyncProvider,
      (_, _) {},
      fireImmediately: true,
    );
    _subscription = _container.listen<TailscaleSnapshot>(
      tailscaleControllerProvider,
      (_, next) {
        if (_closed) return;
        _events.publish(
          ConduitEvents.tailscaleChanged,
          payload: toDto(next).toJson(),
        );
      },
    );
    unawaited(
      _container.read(tailscaleControllerProvider.notifier).bootstrap(),
    );
  }

  final ProviderContainer _container;
  final EventBus _events;
  ProviderSubscription<TailscaleSnapshot>? _subscription;
  ProviderSubscription<void>? _overridesSubscription;
  bool _closed = false;

  Future<TailscaleSnapshotDto> get() async {
    await _container.read(tailscaleControllerProvider.notifier).bootstrap();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> configure(TailscaleConfigPatchDto patch) async {
    TailscaleRoutingMode? routingMode;
    if (patch.routingMode case final raw?) {
      final normalized = raw.trim().toLowerCase();
      if (normalized != TailscaleRoutingMode.smartAuto.storageValue &&
          normalized != TailscaleRoutingMode.allTraffic.storageValue) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'Unknown Tailscale routing mode: $raw',
        );
      }
      routingMode = TailscaleRoutingMode.fromStorage(normalized);
    }

    await _container
        .read(tailscaleControllerProvider.notifier)
        .updateConfig(
          enabled: patch.enabled,
          routingMode: routingMode,
          controlUrl: patch.controlUrl,
          hostname: patch.hostname,
          authKey: patch.authKey,
          clearAuthKey: patch.clearAuthKey,
        );
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> connect() async {
    await _container.read(tailscaleControllerProvider.notifier).connect();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> disconnect() async {
    await _container.read(tailscaleControllerProvider.notifier).disconnect();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> logout() async {
    await _container.read(tailscaleControllerProvider.notifier).logout();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> refresh() async {
    await _container.read(tailscaleControllerProvider.notifier).refreshStatus();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleWebViewProxyDto> webviewProxy(
    TailscaleWebViewProxyRequest request,
  ) async {
    await _container.read(tailscaleControllerProvider.notifier).bootstrap();
    final snapshot = _container.read(tailscaleControllerProvider);
    final status = snapshot.status;
    final config = snapshot.config;
    if (!config.enabled || !status.isConnected || status.proxyPort <= 0) {
      return const TailscaleWebViewProxyDto(enabled: false);
    }

    final router = _container.read(tailscaleRouterProvider);
    final targetUri = request.targetUrl != null
        ? Uri.tryParse(request.targetUrl!.trim())
        : null;
    // A sign-in can be sent on from where it starts to a tailnet host, so the
    // window always gets the node's rules; the target only adds itself when
    // it goes through the node.
    final targetProxied =
        targetUri != null &&
        targetUri.host.isNotEmpty &&
        router.decide(targetUri) is TailscaleProxyRoute;

    final excluded = <String>{
      'localhost',
      '127.0.0.1',
      '::1',
      ...router.directOnlyHosts,
    };
    final controlUri = Uri.tryParse(config.controlUrl.trim());
    if (controlUri != null && controlUri.host.isNotEmpty) {
      excluded.add(controlUri.host.toLowerCase());
    } else {
      excluded.add('controlplane.tailscale.com');
      excluded.add('login.tailscale.com');
    }

    final matchDomains = <String>{};
    if (config.routingMode == TailscaleRoutingMode.smartAuto) {
      matchDomains.add('.ts.net');
      final suffix = status.magicDnsSuffix?.trim().toLowerCase() ?? '';
      if (suffix.isNotEmpty) {
        matchDomains.add(suffix.startsWith('.') ? suffix : '.$suffix');
      }
      for (final peer in status.peers) {
        final dns = peer.dnsName.trim().toLowerCase().replaceAll(
          RegExp(r'\.+$'),
          '',
        );
        if (dns.isNotEmpty) matchDomains.add(dns);
        final host = peer.hostName.trim().toLowerCase();
        if (host.isNotEmpty) matchDomains.add(host);
        for (final ip in peer.tailscaleIps) {
          if (ip.trim().isNotEmpty) matchDomains.add(ip.trim());
        }
      }
      if (targetProxied) matchDomains.add(targetUri.host.toLowerCase());
    }

    return TailscaleWebViewProxyDto(
      enabled: true,
      host: '127.0.0.1',
      port: status.proxyPort,
      username: status.proxyUsername ?? '',
      password: status.proxyPassword ?? '',
      routingMode: config.routingMode.storageValue,
      matchDomains: matchDomains.toList(growable: false),
      excludedDomains: excluded.toList(growable: false),
    );
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _subscription?.close();
    _subscription = null;
    _overridesSubscription?.close();
    _overridesSubscription = null;
  }

  static TailscaleSnapshotDto toDto(TailscaleSnapshot snapshot) {
    final config = snapshot.config;
    final status = snapshot.status;
    return TailscaleSnapshotDto(
      config: TailscaleConfigDto(
        enabled: config.enabled,
        routingMode: config.routingMode.storageValue,
        controlUrl: config.controlUrl,
        hostname: config.hostname,
        hasAuthKey: config.hasAuthKey,
      ),
      status: TailscaleStatusDto(
        state: status.state.wireValue,
        backendState: status.backendState,
        selfIp: status.selfIp,
        selfIps: status.selfIps,
        selfDnsName: status.selfDnsName,
        selfHostName: status.selfHostName,
        tailnetName: status.tailnetName,
        magicDnsSuffix: status.magicDnsSuffix,
        authUrl: status.authUrl,
        peers: <TailscalePeerDto>[
          for (final peer in status.peers)
            TailscalePeerDto(
              id: peer.id,
              hostName: peer.hostName,
              dnsName: peer.dnsName,
              tailscaleIps: peer.tailscaleIps,
              os: peer.os,
              online: peer.online,
              active: peer.active,
              tags: peer.tags,
              preferredServerUrl: peer.preferredServerUrl,
            ),
        ],
        errorMessage: status.errorMessage,
        nativeAvailable: status.nativeAvailable,
      ),
    );
  }
}
