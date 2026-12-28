import 'dart:async';

import 'package:collection/collection.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_page_script.dart';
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
    // A saved server's routing changing changes the web view rules too: an
    // open sign-in window asks for its rule again on tailscale.changed.
    _overridesSubscription = _container.listen<List<Object?>>(
      tailscaleServerOverridesSyncProvider,
      (previous, next) {
        // Held back or let go with the same servers changes the rule too, and
        // so does a list that fails after it had loaded for long: the rule
        // says then that the servers can't be read.
        final router = _container.read(tailscaleRouterProvider);
        final heldBack = (
          router.webViewsHeldBack,
          unread: router.webViewsHeldBack && router.serversRead,
        );
        final heldBackChanged = heldBack != _heldBack;
        _heldBack = heldBack;
        if (previous == null || _closed) return;
        if (!heldBackChanged &&
            const ListEquality<Object?>().equals(previous, next)) {
          return;
        }
        _events.publish(
          ConduitEvents.tailscaleChanged,
          payload: toDto(_container.read(tailscaleControllerProvider)).toJson(),
        );
      },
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
  ProviderSubscription<Object?>? _overridesSubscription;
  bool _closed = false;

  /// [TailscaleRouter.webViewsHeldBack] when the saved servers last changed,
  /// and whether that was for a list that can't be read, not one still loading.
  (bool, {bool unread}) _heldBack = (false, unread: false);

  Future<TailscaleSnapshotDto> get() async {
    await _container.read(tailscaleControllerProvider.notifier).bootstrap();
    return toDto(_container.read(tailscaleControllerProvider));
  }

  Future<TailscaleSnapshotDto> configure(TailscaleConfigPatchDto patch) async {
    await _container
        .read(tailscaleControllerProvider.notifier)
        .updateConfig(
          enabled: patch.enabled,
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

  /// Waits, as long as a request would, for saved-server lists still
  /// loading (#1860): a rule made before they arrive names none of their
  /// servers set to Always. The rule is then made from what is known, as a
  /// request goes on ([TailscaleRouter.decide]).
  Future<void> _savedServersRead(TailscaleRouter router) async {
    if (router.serversRead) return;
    final read = Completer<void>();
    final changes = router.changes.listen((_) {
      if (router.serversRead && !read.isCompleted) read.complete();
    });
    final timer = Timer(kTailscaleNodeWait, () {
      if (!read.isCompleted) read.complete();
    });
    try {
      await read.future;
    } finally {
      timer.cancel();
      unawaited(changes.cancel());
    }
  }

  Future<TailscaleWebViewProxyDto> webviewProxy(
    TailscaleWebViewProxyRequest request,
  ) async {
    await _container.read(tailscaleControllerProvider.notifier).bootstrap();
    final router = _container.read(tailscaleRouterProvider);
    await _savedServersRead(router);
    // Read after the wait: the node may have connected, or restarted with
    // other credentials, meanwhile.
    final snapshot = _container.read(tailscaleControllerProvider);
    final status = snapshot.status;
    final config = snapshot.config;
    final targetUri = request.targetUrl != null
        ? Uri.tryParse(request.targetUrl!.trim())
        : null;
    // A server not saved yet (being added) counts as saved with the routing
    // the window names; Always wins at a host saved as Always.
    final draftHost = targetUri == null || targetUri.host.isEmpty
        ? null
        : tailscaleHostKey(targetUri.host);
    final draft = draftHost == null || request.routing == null
        ? null
        : ServerTailscaleRouting.fromStorage(request.routing);
    final draftAlways = draft == ServerTailscaleRouting.always;
    final always = {...router.alwaysHosts, if (draftAlways) draftHost!};
    final pageScript = tailscalePageScript(
      router,
      page: targetUri,
      alsoAlways: [if (draftAlways) draftHost!],
    );
    // Excluded domains name the hosts under them: Always wins beneath one.
    bool shields(String domain) =>
        always.any((host) => TailscaleRouter.webViewDomainNames(domain, host));
    final draftDirect =
        draft == ServerTailscaleRouting.never && !shields(draftHost!);
    if (router.webViewsHeldBack) {
      // No match domain is every host, to the node or to a port nothing
      // listens on (#1864). None is left out, a draft set to Direct only
      // included: WebKit's excluded domain names the hosts under it too,
      // where a server set to Always in the unread list may be.
      final ready =
          config.enabled && status.isConnected && status.proxyPort > 0;
      return TailscaleWebViewProxyDto(
        enabled: true,
        pageScript: pageScript,
        port: ready ? status.proxyPort : kRefusingLoopbackPort,
        username: ready ? status.proxyTailnetUsername ?? '' : '',
        password: ready ? status.proxyPassword ?? '' : '',
        serversUnread:
            targetUri != null &&
            router.webViewRefusalFor(targetUri, routing: draft) != null,
      );
    }
    if (!config.enabled || !status.isConnected || status.proxyPort <= 0) {
      // What needs the node goes to a loopback port nothing listens on, so
      // the window fails to load it rather than reach it on the ordinary
      // network (#1860).
      final refused = {
        ...router.webViewRefusedDomains(),
        if (draftAlways) draftHost!,
      };
      if (refused.isEmpty) return const TailscaleWebViewProxyDto();
      final matched = [
        for (final domain in refused)
          domain.startsWith('*.') ? domain.substring(1) : domain,
      ];
      // A match domain names the hosts under it too: the window's own page
      // is left out when it goes direct (by its draft's routing, if it has
      // one), as one on a host beneath a server set to Always does. An
      // excluded domain does too, so not when something refused is beneath
      // the page's host.
      final page = draftHost;
      final leftOut =
          page != null &&
          router.decide(targetUri!, explicitOverride: draft, waited: true)
              is TailscaleDirectRoute &&
          !matched.any((domain) => domain == page || domain.endsWith('.$page'));
      return TailscaleWebViewProxyDto(
        enabled: true,
        pageScript: pageScript,
        port: kRefusingLoopbackPort,
        matchDomains: matched,
        excludedDomains: <String>{
          ...router.webViewExcludedDomains(alsoAlways: always),
          if (draftDirect) draftHost,
          if (leftOut) page,
        }.toList(growable: false),
      );
    }

    // A sign-in can be sent on from where it starts to a tailnet host, so the
    // window always gets the node's rules; the target only adds itself when
    // it goes through the node.
    final targetProxied =
        targetUri != null &&
        targetUri.host.isNotEmpty &&
        router.decide(targetUri, explicitOverride: draft, waited: true)
            is TailscaleProxyRoute;

    final excluded = <String>{
      'localhost',
      '127.0.0.1',
      '::1',
      ...router.directOnlyHosts,
    };
    final controlUri = Uri.tryParse(config.controlUrl.trim());
    if (controlUri != null && controlUri.host.isNotEmpty) {
      excluded.add(tailscaleHostKey(controlUri.host));
    } else {
      excluded.add('controlplane.tailscale.com');
      excluded.add('login.tailscale.com');
    }
    // Always wins over this device, the control server and a Direct only
    // server, as requests do.
    excluded.removeWhere(shields);
    if (draftDirect) excluded.add(draftHost);

    final matchDomains = <String>{'.ts.net'};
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
    matchDomains.addAll(router.alwaysHosts);
    // Named as the web view, and the Mac's sign-in guard, read the address.
    // One set to Always is named whatever is known of it: left out, the
    // window would reach it over the ordinary network.
    if (draftAlways || targetProxied) {
      matchDomains.add(tailscaleHostKey(targetUri!.host));
    }

    return TailscaleWebViewProxyDto(
      enabled: true,
      pageScript: pageScript,
      host: '127.0.0.1',
      port: status.proxyPort,
      // The node knows the saved servers set to Always by host, not this one,
      // so what this window sends it stays on the tailnet or is refused.
      username:
          (draftAlways ? status.proxyTailnetUsername : status.proxyUsername) ??
          '',
      password: status.proxyPassword ?? '',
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
        controlUrl: config.controlUrl,
        hostname: config.hostname,
        hasAuthKey: config.hasAuthKey,
        hasSavedNode: config.hasSavedNode,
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
