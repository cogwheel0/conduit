import 'dart:async';

import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';

/// One push client per Hermes connection for the watches its turns send,
/// kept while the connection's target is unchanged.
///
/// A dashboard client is a whole Hermes service: its status probe, and with a
/// cookie sign-in a hidden web view whose start resets the cookie registry a
/// live reply records into. Building one for every turn would cost all that
/// each time.
final class HermesWatchClients {
  HermesWatchClients(this._open);

  final Future<PushBackend> Function(PushTarget target) _open;
  final Map<String, (HermesPushTarget, Future<PushBackend>)> _clients = {};
  final Map<String, DateTime> _versionReadAt = {};
  final Map<String, int> _generations = {};

  /// How often a connection's plugin version is read again from its turns'
  /// watches: an upgrade (or a rollback) and a restart show by the next one.
  static const Duration versionReadInterval = Duration(minutes: 10);

  /// Whether [scope]'s plugin version is due to be read at [now]; marks it
  /// read when it is.
  bool versionReadDue(String scope, DateTime now) {
    final last = _versionReadAt[scope];
    if (last != null && now.difference(last) < versionReadInterval) {
      return false;
    }
    _versionReadAt[scope] = now;
    return true;
  }

  /// The client for [target]'s connection, opened on first use. A client
  /// that failed to open is forgotten, so the next turn tries again.
  Future<PushBackend> forTarget(HermesPushTarget target) {
    final cached = _clients[target.scope];
    if (cached != null && cached.$1 == target) return cached.$2;
    if (cached != null) _close(cached.$2);
    final opened = _open(target);
    _clients[target.scope] = (target, opened);
    unawaited(
      opened.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(_clients[target.scope]?.$2, opened)) {
            _clients.remove(target.scope);
          }
        },
      ),
    );
    return opened;
  }

  /// Closes [scope]'s client: its connection's push ended (turned off,
  /// opted out, released), so nothing may keep its sign-in.
  void release(String scope) {
    _versionReadAt.remove(scope);
    final client = _clients.remove(scope);
    if (client != null) _close(client.$2);
  }

  /// Changes each time [scope]'s connection is moved to another server,
  /// profile or key ([retire]).
  int generation(String scope) => _generations[scope] ?? 0;

  /// [scope]'s connection was moved or removed: closes its client, and makes
  /// what a watch or a version read still in flight learns about the old
  /// server stale.
  void retire(String scope) {
    release(scope);
    _generations[scope] = generation(scope) + 1;
  }

  /// Closes the clients of connections no longer in [targets], or listed
  /// with other settings now.
  void retainOnly(Iterable<PushTarget> targets) {
    final current = {for (final target in targets) target.scope: target};
    for (final scope in [..._clients.keys]) {
      if (current[scope] != _clients[scope]!.$1) release(scope);
    }
  }

  /// Closes every client.
  void close() {
    for (final (_, client) in _clients.values) {
      _close(client);
    }
    _clients.clear();
    _versionReadAt.clear();
  }

  static void _close(Future<PushBackend> client) => unawaited(
    client.then<void>((backend) => backend.close(), onError: (Object _) {}),
  );
}
