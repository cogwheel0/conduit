part of 'push_coordinator.dart';

/// A turn's watch, through its connection's cached client
/// ([HermesWatchClients]).
///
/// The plugin version a Hermes target reports decides whether a watch covers
/// a desktop-mode reply ([hermesPushCovers]). A reconcile reads it at
/// subscribe and once a day; a turn's watch reads it again, at most every
/// [HermesWatchClients.versionReadInterval], so an upgraded (or rolled back)
/// plugin counts from the next turn after Hermes restarts. A read that fails
/// keeps the version known.
extension on PushCoordinator {
  Future<void> _sendHermesWatch(
    HermesPushTarget target,
    String sessionId,
  ) async {
    try {
      final backend = await _watchClients.forTarget(target);
      if (backend is! HermesPushBackend) return;
      await backend.watch(sessionId);
      await _readHermesPluginVersion(target, backend);
      // The plugin's watch runs out on the server's clock, counted from when
      // the request reached it: the minute's margin keeps this one inside it.
      _hermesWatches.record(
        target.connectionId,
        sessionId,
        ttl: const Duration(seconds: kConduitHermesWatchTtlSeconds - 60),
      );
    } catch (error) {
      PushCoordinator._log('push-hermes-watch-failed', error);
    }
  }

  Future<void> _readHermesPluginVersion(
    HermesPushTarget target,
    HermesPushBackend backend,
  ) async {
    if (!_watchClients.versionReadDue(target.scope, _now())) return;
    try {
      final version = (await backend.probe()).pluginVersion;
      if (version == null) return;
      _setTarget(target.scope, (t) => t.copyWith(pluginVersion: version));
    } catch (error) {
      PushCoordinator._log('push-hermes-version-read-failed', error);
    }
  }
}
