import 'dart:async';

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
/// reached over the tailnet: what a screen says, and what waits for them.
/// A request is refused only by the answer it was just given ([ask]), never
/// by one kept here, which can be old.
///
/// The app's router owns the one that asks. Nothing tells when a name comes
/// to resolve elsewhere, so while a host is kept the node is asked again;
/// one no longer [isWanted], or only tried once, is let go then.
final class TailscaleRoutes {
  TailscaleRoutes({
    required this.onChanged,
    required this.isWanted,
    required this.canAnswer,
  });

  final void Function() onChanged;

  /// Whether a server on this host (a [tailscaleHostKey]) is set to Always.
  final bool Function(String host) isWanted;

  /// Whether the node could tell now. While it can't, the asking rests; its
  /// owner starts it with [askAgain] once it can.
  final bool Function() canAnswer;

  /// Asks the node about `host` and `port`; null without a node.
  Future<TailscaleRouteAnswer> Function(String host, int port)? askNode;

  static const _askAgainAfter = Duration(seconds: 10);
  Timer? _asksAgain;

  final Map<String, ({String host, int port})> _without = {};

  /// Counts the questions, and names the newest one answered about each host:
  /// an answer to an older one changes nothing kept here, nor does one asked
  /// before [_clearedAt].
  int _asked = 0;
  int _clearedAt = 0;
  final Map<String, int> _answered = {};

  /// The wanted hosts without a route, as [tailscaleHostKey] writes them: one
  /// no longer set to Always waits for none.
  Set<String> get without => _without.keys.where(isWanted).toSet();

  bool lacks(String host) => _without.containsKey(tailscaleHostKey(host));

  Future<TailscaleRouteAnswer> ask(String host, int port) async {
    final key = tailscaleHostKey(host);
    final question = ++_asked;
    final answer =
        await askNode?.call(host, port) ?? TailscaleRouteAnswer.unknown;
    final known = _without.containsKey(key);
    if (answer != TailscaleRouteAnswer.unknown &&
        question > (_answered[key] ?? _clearedAt)) {
      _answered[key] = question;
      if (answer == TailscaleRouteAnswer.none) {
        _without[key] = (host: host, port: port);
      } else {
        _without.remove(key);
      }
    }
    if (_without.isEmpty) {
      _asksAgain?.cancel();
      _asksAgain = null;
    } else {
      _asksAgain ??= Timer(_askAgainAfter, () {
        _asksAgain = null;
        if (canAnswer()) unawaited(askAgain());
      });
    }
    if (_without.containsKey(key) != known) onChanged();
    return answer;
  }

  /// Asks again about every host without a route.
  Future<void> askAgain() async {
    _without.removeWhere((host, _) => !isWanted(host));
    await Future.wait([
      for (final (:host, :port) in _without.values.toList()) ask(host, port),
    ]);
  }

  void clear() {
    _asksAgain?.cancel();
    _asksAgain = null;
    _answered.clear();
    _clearedAt = _asked;
    _without.clear();
  }
}
