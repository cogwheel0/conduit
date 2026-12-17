import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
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

  /// The latest watch or unwatch of each session on each connection.
  final Map<String, Future<void>> _sessionRequests = {};

  /// Runs [request] once the session's previous watch or unwatch has
  /// answered or failed: the plugin applies them in the order the turns sent
  /// them, and a late answer never undoes what a newer request recorded.
  Future<T> _afterPrevious<T>(
    HermesPushTarget target,
    String sessionId,
    Future<T> Function() request,
  ) {
    final key = '${target.scope}|$sessionId';
    final result = (_sessionRequests[key] ?? Future<void>.value()).then(
      (_) => request(),
    );
    final settled = result.then<void>((_) {}, onError: (Object _) {});
    _sessionRequests[key] = settled;
    unawaited(
      settled.then((_) {
        if (identical(_sessionRequests[key], settled)) {
          _sessionRequests.remove(key);
        }
      }),
    );
    return result;
  }

  /// Sends [sessionId]'s watch through [target]'s client, after the
  /// session's previous request ([_afterPrevious]), and records it in
  /// [watches] unless [stale] says the connection moved meanwhile. Answers
  /// the client, or null when it is not a Hermes one; throws when the watch
  /// fails.
  Future<HermesPushBackend?> sendWatch(
    HermesPushTarget target,
    String sessionId,
    HermesPushWatches watches, {
    bool Function()? stale,
  }) => _afterPrevious(
    target,
    sessionId,
    () => _watch(target, sessionId, watches, stale),
  );

  Future<HermesPushBackend?> _watch(
    HermesPushTarget target,
    String sessionId,
    HermesPushWatches watches,
    bool Function()? stale,
  ) async {
    final backend = await forTarget(target);
    if (backend is! HermesPushBackend) return null;
    await backend.watch(sessionId);
    if (stale?.call() ?? false) return backend;
    // The plugin's watch runs out on the server's clock, counted from when
    // the request reached it: the minute's margin keeps this one inside it.
    watches.record(
      target.connectionId,
      sessionId,
      ttl: const Duration(seconds: kConduitHermesWatchTtlSeconds - 60),
    );
    return backend;
  }

  /// Ends [sessionId]'s watch through [target]'s client, after the session's
  /// previous request, and notes it in [watches]; null, with nothing sent,
  /// when the plugin just said it can't
  /// ([HermesPushWatches.unwatchWanted]). An answer that arrives after the
  /// connection moved ([retire]) notes nothing. The answer throws when it
  /// fails.
  Future<void>? sendUnwatch(
    HermesPushTarget target,
    String sessionId,
    HermesPushWatches watches,
  ) {
    if (!watches.unwatchWanted(target.connectionId)) return null;
    return _afterPrevious(
      target,
      sessionId,
      () => _unwatch(target, sessionId, watches),
    );
  }

  Future<void> _unwatch(
    HermesPushTarget target,
    String sessionId,
    HermesPushWatches watches,
  ) async {
    final generation = this.generation(target.scope);
    bool current() => this.generation(target.scope) == generation;
    final backend = await forTarget(target);
    if (backend is! HermesPushBackend) return;
    try {
      await backend.unwatch(sessionId);
    } on PushBackendException catch (error) {
      if (error.failure.detail == 'unknown_op' && current()) {
        watches.unwatchUnknown(target.connectionId);
      }
      rethrow;
    }
    if (current()) watches.unwatched(target.connectionId, sessionId);
  }

  /// Whether a turn should wait for its watch before its run: the plugin
  /// decides a reply (or a prompt) against the watches it holds then. Only
  /// when it will act on the watch (an API server; a dashboard with a
  /// session authority and plugin 1.1.1 or newer, [pluginVersion]; not a
  /// legacy dashboard, which pushes Conduit's chats anyway) and none is held
  /// for long enough. With [unknownVersionWaits], a dashboard whose plugin
  /// version was never read waits too: the wait is bounded, and an older
  /// plugin or none answers at once.
  static bool worthWaiting(
    HermesPushWatches watches,
    HermesPushTarget target,
    String sessionId,
    String? pluginVersion, {
    bool unknownVersionWaits = false,
  }) {
    if (watches.isWatched(
      target.connectionId,
      sessionId,
      forAtLeast: const Duration(minutes: 10),
    )) {
      return false;
    }
    if (target.mode == HermesBackendMode.responsesApi) return true;
    return watches.sessionAuthority(target.connectionId) != false &&
        (pluginVersion == null
            ? unknownVersionWaits
            : hermesPluginWatchesAnySession(pluginVersion));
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

  /// Retires the client of each Hermes connection in [previous] that
  /// [current] moved to another server, profile or key, or removed, and
  /// forgets in [watches] what it learned from its old one, so a watch or an
  /// unwatch its old server answers late changes nothing. Answers those
  /// connections.
  List<HermesPushTarget> retireMoved(
    Iterable<Object?> previous,
    Map<String, PushTarget> current,
    HermesPushWatches watches,
  ) {
    final moved = [
      for (final before in previous)
        if (before is HermesPushTarget &&
            current[before.scope]?.serverIdentity != before.serverIdentity)
          before,
    ];
    for (final before in moved) {
      retire(before.scope);
      watches.forget(before.connectionId);
    }
    return moved;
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
