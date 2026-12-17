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
  /// Whether a turn should wait for this watch before its run: the plugin
  /// decides a reply (or a prompt) against the watches it holds then. Only
  /// when it will act on the watch (an API server; a dashboard with a
  /// session authority and plugin 1.1.1 or newer; not a legacy dashboard,
  /// which pushes Conduit's chats anyway) and none is held for long enough.
  bool _hermesWatchWorthWaiting(
    HermesPushTarget target,
    String sessionId,
    String? pluginVersion,
  ) {
    if (_hermesWatches.isWatched(
      target.connectionId,
      sessionId,
      forAtLeast: const Duration(minutes: 10),
    )) {
      return false;
    }
    if (target.mode == HermesBackendMode.responsesApi) return true;
    return _hermesWatches.sessionAuthority(target.connectionId) != false &&
        hermesPluginWatchesAnySession(pluginVersion);
  }

  /// Forgets what each Hermes connection moved to another server, profile
  /// or key (or removed) learned from its old one: its watches, its wire and
  /// its versions. A watch or version read still in flight is ignored.
  void _retireMovedHermesTargets(
    Iterable<Object?> previous,
    Map<String, PushTarget> current,
  ) {
    for (final before in previous) {
      if (before is! HermesPushTarget ||
          current[before.scope]?.serverIdentity == before.serverIdentity) {
        continue;
      }
      _watchClients.retire(before.scope);
      _hermesWatches.forget(before.connectionId);
      _setTarget(before.scope, (t) => t.copyWith(versionsExactly: true));
    }
  }

  Future<void> _sendHermesWatch(
    HermesPushTarget target,
    String sessionId,
  ) async {
    final generation = _watchClients.generation(target.scope);
    bool stale() => _watchClients.generation(target.scope) != generation;
    // Decided before anything is awaited, so a turn starting its run from
    // here on doesn't count on a version the plugin may have rolled back.
    final readVersion = _watchClients.versionReadDue(target.scope, _now());
    if (readVersion) {
      _hermesWatches.readingVersion(target.connectionId, reading: true);
    }
    var reading = false;
    try {
      final backend = await _watchClients.forTarget(target);
      if (backend is! HermesPushBackend) return;
      await backend.watch(sessionId);
      if (stale()) return;
      // The plugin's watch runs out on the server's clock, counted from when
      // the request reached it: the minute's margin keeps this one inside it.
      _hermesWatches.record(
        target.connectionId,
        sessionId,
        ttl: const Duration(seconds: kConduitHermesWatchTtlSeconds - 60),
      );
      // Not awaited: a first turn's wait ends with the watch.
      if (readVersion) {
        reading = true;
        unawaited(_readHermesPluginVersion(target, backend, stale));
      }
    } catch (error) {
      PushCoordinator._log('push-hermes-watch-failed', error);
    } finally {
      if (readVersion && !reading && !stale()) {
        _hermesWatches.readingVersion(target.connectionId, reading: false);
      }
    }
  }

  Future<void> _readHermesPluginVersion(
    HermesPushTarget target,
    HermesPushBackend backend,
    bool Function() stale,
  ) async {
    // Whether this read shows the plugin and Hermes still push `waiting`.
    var waiting = false;
    try {
      final probe = await backend.probe();
      final version = probe.pluginVersion;
      final hermes = probe.serverVersion;
      if (version == null || stale()) return;
      final record = _record(target.scope);
      // Replies count on the plugin's version whatever Hermes's own read did;
      // only `waiting` needs both read now.
      _setTarget(
        target.scope,
        (t) => t.copyWith(
          versionsExactly: true,
          pluginVersion: _version(probe, version, t.pluginVersion),
          serverVersion: _version(probe, hermes, t.serverVersion),
        ),
      );
      final events = _eventsFor(target);
      waiting = hermes != null && events.contains('waiting');
      if (waiting) {
        _setTarget(
          target.scope,
          (t) => t.copyWith(events: record.events ?? const <String>[]),
        );
      }
      // An upgrade may push a kind more (`waiting`), a rollback one less.
      if (record.sid != null &&
          !record.optedOut &&
          !const ListEquality<String>().equals(record.events, events)) {
        unawaited(_reconcile(target));
      }
    } catch (error) {
      PushCoordinator._log('push-hermes-version-read-failed', error);
    } finally {
      if (!stale()) {
        _hermesWatches.readingVersion(target.connectionId, reading: false);
        // A rollback, or a read that failed, stops a waiting chat counting
        // as pushed at once, not when the subscription is next set up: the
        // plugin may no longer send it.
        if (!waiting) {
          _setTarget(
            target.scope,
            (t) => t.copyWith(
              events: [
                for (final event in t.events)
                  if (event != 'waiting') event,
              ],
            ),
          );
        }
      }
    }
  }
}

/// What a version [read] by [probe] leaves stored over [stored]: the one rule
/// for a probe's versions. A ready probe's replace those stored, a field it
/// couldn't read included: unknown now, not the last one seen, so nothing
/// decided from it later counts on a stale one (`waiting` needs both read,
/// and a setup's kinds come from its own probe alone; see
/// `PushCoordinator._eventsFor`). Any other probe keeps what it didn't read.
String? _version(PushProbe? probe, String? read, String? stored) =>
    probe != null && probe.isReady ? read : read ?? stored;
