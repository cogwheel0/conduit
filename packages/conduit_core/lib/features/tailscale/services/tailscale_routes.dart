import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';

/// Whether the tailnet reaches an address: only the node can say (#1864).
/// Its own devices, a subnet router, an exit node or the tailnet's DNS may
/// give it a route.
enum TailscaleRouteAnswer {
  tailnet,
  none,

  /// The node could not tell now: it is not running, or a lookup failed.
  unknown,
}

/// The hosts the node last said it has no route to, among those that must be
/// reached over the tailnet. No request is refused by an old answer: each one
/// asks again ([ask]), and what is kept words what waits without asking.
final class TailscaleRoutes {
  /// Asks the node about `host` and `port`; null without a node.
  Future<TailscaleRouteAnswer> Function(String host, int port)? askNode;

  final Map<String, ({String host, int port})> _without = {};

  /// The hosts without a route, as [tailscaleHostKey] writes them.
  Set<String> get without => _without.keys.toSet();

  bool lacks(String host) => _without.containsKey(tailscaleHostKey(host));

  /// Asks the node again; answers whether what is known changed.
  Future<bool> ask(String host, int port) async {
    final answer = await askNode?.call(host, port);
    final key = tailscaleHostKey(host);
    switch (answer) {
      case TailscaleRouteAnswer.none:
        final known = _without.containsKey(key);
        _without[key] = (host: host, port: port);
        return !known;
      case TailscaleRouteAnswer.tailnet:
        return _without.remove(key) != null;
      case TailscaleRouteAnswer.unknown || null:
        return false;
    }
  }

  /// Asks again about every host without a route; answers whether one has
  /// one now.
  Future<bool> askAgain() async {
    final answers = await Future.wait([
      for (final (:host, :port) in _without.values.toList()) ask(host, port),
    ]);
    return answers.contains(true);
  }

  void clear() => _without.clear();
}
