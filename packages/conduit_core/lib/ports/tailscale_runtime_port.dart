import 'dart:async';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_routes.dart';

export 'package:conduit_core/features/tailscale/services/tailscale_routes.dart'
    show TailscaleRouteAnswer;

/// Parameters passed to the host Tailscale runtime when starting a node.
final class TailscaleStartParams {
  const TailscaleStartParams({
    required this.hostname,
    this.controlUrl = '',
    this.authKey = '',
    this.cacheDir = '',
    this.initialState = const <String, String>{},
  });

  final String hostname;
  final String controlUrl;
  final String authKey;
  final String cacheDir;

  /// Base64-encoded `tsnet` state store entries loaded from secure storage.
  final Map<String, String> initialState;
}

/// Asynchronous events emitted by the host Tailscale runtime.
sealed class TailscaleRuntimeEvent {
  const TailscaleRuntimeEvent();
}

final class TailscaleStatusRuntimeEvent extends TailscaleRuntimeEvent {
  const TailscaleStatusRuntimeEvent(this.status);

  final TailscaleStatus status;
}

final class TailscaleStateWriteEvent extends TailscaleRuntimeEvent {
  const TailscaleStateWriteEvent({
    required this.key,
    required this.valueBase64,
  });

  final String key;
  final String valueBase64;
}

final class TailscaleStateClearEvent extends TailscaleRuntimeEvent {
  const TailscaleStateClearEvent();
}

/// The node made its connections anew: as the app came to the front, or as a
/// dial over the tailnet stayed without an answer.
final class TailscaleReboundEvent extends TailscaleRuntimeEvent {
  const TailscaleReboundEvent({
    required this.reason,
    required this.done,
    required this.took,
  });

  final String reason;
  final bool done;
  final Duration took;
}

/// Host port that owns the embedded `tsnet` Tailscale engine.
abstract interface class TailscaleRuntimePort {
  /// Whether the native Tailscale engine is bundled and loadable on this host.
  bool get isAvailable;

  /// Broadcast stream of status snapshots and state store mutations.
  Stream<TailscaleRuntimeEvent> get events;

  Future<void> start(TailscaleStartParams params);

  Future<TailscaleStatus?> refreshStatus();

  /// Whether the tailnet reaches [host] at [port], as the node knows it now.
  Future<TailscaleRouteAnswer> routeTo(String host, int port);

  /// Names the [hosts] the node's proxy reaches over the tailnet or not at
  /// all, whatever a request to them says; null is every host. Holds for
  /// every node started after it too. Until it is called, it is every host.
  /// What still runs to a host over the ordinary network ends if it is true,
  /// a saved server's, and not while its server is only being signed in to.
  void setTailnetOnlyHosts(Map<String, bool>? hosts);

  /// Makes the node's connections anew, in the background: they can have died
  /// without the node noticing. What runs over them goes on. Nothing happens
  /// unless the node is running.
  void rebind();

  Future<void> logout();

  Future<void> stop();

  void dispose();
}

/// Default no-op port when the host has no embedded Tailscale runtime.
final class UnavailableTailscaleRuntime implements TailscaleRuntimePort {
  const UnavailableTailscaleRuntime();

  @override
  bool get isAvailable => false;

  @override
  Stream<TailscaleRuntimeEvent> get events =>
      const Stream<TailscaleRuntimeEvent>.empty();

  @override
  Future<void> start(TailscaleStartParams params) async {}

  @override
  Future<TailscaleStatus?> refreshStatus() async =>
      const TailscaleStatus.unavailable();

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.unknown;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}
