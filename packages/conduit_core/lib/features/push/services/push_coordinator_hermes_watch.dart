part of 'push_coordinator.dart';

/// Each coordinator's scopes whose running setup began while push was on for
/// them, with their Hermes connection ([_setUpBegins]).
final _setUpsFromOn = Expando<Map<String, String?>>('push setups begun on');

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
  Map<String, String?> get _setUpFromOn => _setUpsFromOn[this] ??= {};

  /// Whether [scope]'s turns send their watches: while push is on for it,
  /// and through a setup that began while it was on ([_setUpBegins]). The
  /// plugin holds a watch per session, not per subscription, so the
  /// subscription set up again pushes it.
  bool _hermesWatchesGo(String scope) {
    if (_record(scope).optedOut) return false;
    if (_isOn(scope)) return true;
    final status = _status(scope);
    return (status == PushStatus.settingUp || status == PushStatus.verifying) &&
        _setUpFromOn.containsKey(scope);
  }

  /// A setup of [scope] begins. Over the subscription it has ([subscribed]),
  /// one that begins while push is on keeps its turns' watches going until
  /// it ends; one that makes a new subscription (the first, or on another
  /// server) sends none. A setup queued behind one that stopped keeps what
  /// that one began with. Meanwhile a turn's reply doesn't count as pushed:
  /// the subscription may not be live as the plugin sends it.
  void _setUpBegins(String scope, {required bool subscribed}) {
    if (!subscribed) return _setUpEnded(scope);
    if (!_isOn(scope)) return;
    final target = _target(scope);
    final connectionId = target is HermesPushTarget
        ? target.connectionId
        : null;
    _setUpFromOn[scope] = connectionId;
    if (connectionId != null) {
      _hermesWatches.resubscribing(connectionId, on: true);
    }
  }

  /// [scope]'s setup ended, or the target was removed or moved. Only the
  /// setup run holding the scope's lock ends its own ([_reconcile]); an
  /// install or a probe reported meanwhile leaves it to that run.
  void _setUpEnded(String scope) {
    if (!_setUpFromOn.containsKey(scope)) return;
    final connectionId = _setUpFromOn.remove(scope);
    if (connectionId != null) {
      _hermesWatches.resubscribing(connectionId, on: false);
    }
  }

  bool _hermesWatchWorthWaiting(
    HermesPushTarget target,
    String sessionId,
    String? pluginVersion,
  ) => HermesWatchClients.worthWaiting(
    _hermesWatches,
    target,
    sessionId,
    pluginVersion,
  );

  /// [scope]'s push ended here (turned off, opted out, released): its client
  /// closes, a watch or unwatch still queued for it is dropped, and the
  /// watches this app holds for it are forgotten, so nothing more about
  /// watches reaches its gateway from this device.
  void _endHermesWatches(String scope, PushTarget? target) {
    _watchClients.retire(scope);
    if (target is HermesPushTarget) _hermesWatches.forget(target.connectionId);
  }

  /// Forgets what each Hermes connection moved to another server, profile
  /// or key (or removed) learned from its old one: its watches, its wire and
  /// its versions. A watch or version read still in flight is ignored.
  void _retireMovedHermesTargets(
    Iterable<Object?> previous,
    Map<String, PushTarget> current,
  ) {
    for (final before in _watchClients.retireMoved(
      previous,
      current,
      _hermesWatches,
    )) {
      _setUpEnded(before.scope);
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
      final backend = await _watchClients.sendWatch(
        target,
        sessionId,
        _hermesWatches,
      );
      if (backend == null || stale()) return;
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

/// A voice call's turn in a watched session: its reply is heard in the call.
extension PushCoordinatorHermesUnwatch on PushCoordinator {
  /// Asks [connectionId]'s Hermes plugin to end [sessionId]'s watch: one
  /// this app holds, whatever setup the connection is in, or any while its
  /// turns send watches. Answers the request when one was sent
  /// ([HermesWatchClients.sendUnwatch]), else null. It never throws.
  Future<void>? unwatchHermesSession(String connectionId, String sessionId) {
    final scope = PushTarget.hermesScope(connectionId);
    final target = _target(scope);
    if (target is! HermesPushTarget ||
        (!_hermesWatches.isWatched(connectionId, sessionId) &&
            !_hermesWatchesGo(scope))) {
      return null;
    }
    return _watchClients
        .sendUnwatch(target, sessionId, _hermesWatches)
        ?.then<void>(
          (_) {},
          onError: (Object error) =>
              PushCoordinator._log('push-hermes-unwatch-failed', error),
        );
  }
}
