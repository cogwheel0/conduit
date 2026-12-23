part of 'push_coordinator.dart';

/// Each coordinator's scopes with a setup running, with their Hermes
/// connection, and whether that setup lets their turns' watches go
/// ([_setUpBegins]).
final _setUpsRunning =
    Expando<Map<String, ({String? connectionId, bool allows})>>(
      'push setups running',
    );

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
  Map<String, ({String? connectionId, bool allows})> get _setUps =>
      _setUpsRunning[this] ??= {};

  /// Whether [scope]'s turns may send a watch now: while push is on for it,
  /// and through a setup that began while it was on ([_setUpBegins]); never
  /// while its push is being removed. The plugin holds a watch per session,
  /// not per subscription, so the subscription set up again pushes it. Asked
  /// as a watch is admitted, and again as it is about to be sent.
  bool _hermesWatchesGo(String scope) {
    if (_record(scope).optedOut || _runner(scope).removal != null) {
      return false;
    }
    // Not the status: an install that fails beside a setup reports its own.
    return _isOn(scope) || (_setUps[scope]?.allows ?? false);
  }

  /// A setup of [target] begins. While it runs, a turn's reply doesn't count
  /// as pushed, however it began: the subscription may not be live as the
  /// plugin sends it. Its turns' watches go on only when it began while push
  /// was on, over the subscription the target has ([subscribed]), for the
  /// server the target reaches now; a setup queued behind one that stopped
  /// keeps what that one began with.
  void _setUpBegins(PushTarget target, {required bool subscribed}) {
    final scope = target.scope;
    final now = _target(scope);
    final connectionId = now is HermesPushTarget ? now.connectionId : null;
    final allows =
        subscribed &&
        now?.serverIdentity == target.serverIdentity &&
        (_isOn(scope) || (_setUps[scope]?.allows ?? false));
    _setUps[scope] = (connectionId: connectionId, allows: allows);
    if (connectionId != null) {
      _hermesWatches.resubscribing(connectionId, on: true);
    }
  }

  /// [scope]'s setup ended, or the target was removed or moved. Only the
  /// setup run holding the scope's lock ends its own ([_reconcile]); an
  /// install or a probe reported meanwhile leaves it to that run.
  void _setUpEnded(String scope) {
    final ended = _setUps.remove(scope);
    final connectionId = ended?.connectionId;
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
  /// its versions, plugin updates included. A watch or version read still in
  /// flight is ignored.
  void _retireMovedHermesTargets(
    Iterable<Object?> previous,
    Map<String, PushTarget> current,
    Ref ref,
  ) {
    for (final before in _watchClients.retireMoved(
      previous,
      current,
      _hermesWatches,
    )) {
      _setUpEnded(before.scope);
      _setTarget(before.scope, (t) => t.copyWith(versionsExactly: true));
      ref.read(pushPluginUpdatesProvider.notifier).moved(before.scope);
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
    // Asked for the read first: one already running leaves the next turn's due.
    final free = _hermesWatches.readingVersion(
      target.connectionId,
      reading: true,
    );
    final readVersion =
        free && _watchClients.versionReadDue(target.scope, _now());
    if (free && !readVersion) {
      _hermesWatches.readingVersion(target.connectionId, reading: false);
    }
    var reading = false;
    try {
      final backend = await _watchClients.sendWatch(
        target,
        sessionId,
        _hermesWatches,
        allowed: () =>
            _target(target.scope) == target && _hermesWatchesGo(target.scope),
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
    PushBackend backend,
    bool Function() stale, {
    bool resubscribes = true,
    int? since,
  }) async {
    // Whether this read shows the plugin and Hermes still push `waiting`.
    var waiting = false;
    // A setup or an install during the read, or [since] the client for it
    // was asked for, has the newer answer, or will.
    final runner = _runner(target.scope);
    final setUps = since ?? runner.setUps;
    var superseded = runner.lock.locked;
    try {
      final probe = await backend.probe();
      superseded |= runner.lock.locked || runner.setUps != setUps;
      // Opted out meanwhile: known here before the opt-out ends the read.
      if (superseded || stale() || _record(target.scope).optedOut) return;
      if (!probe.isReady) {
        // Unless it gave no answer, Hermes doesn't run the plugin, and this
        // says what it needs. Without one, no update is offered for a version
        // that may have changed since.
        if (probe.outcome != PushProbeOutcome.failed &&
            probe.outcome != PushProbeOutcome.signInNeeded) {
          _finish(target, probe.status, failure: probe.failure, probe: probe);
        } else {
          _setTarget(
            target.scope,
            (t) => t.copyWith(clearHermesUpdateCommand: true),
          );
        }
        return;
      }
      if (!_isOn(target.scope)) {
        // It runs the plugin again.
        unawaited(_reconcile(target));
        return;
      }
      final version = probe.pluginVersion;
      final hermes = probe.serverVersion;
      if (version == null) {
        _setTarget(
          target.scope,
          (t) => t.copyWith(clearHermesUpdateCommand: true),
        );
        return;
      }
      final record = _record(target.scope);
      // Replies count on the plugin's version whatever Hermes's own read did;
      // only `waiting` needs both read now.
      _setTarget(
        target.scope,
        (t) => t.copyWith(
          versionsExactly: true,
          pluginVersion: _version(probe, version, t.pluginVersion),
          installedPluginVersion: _onDisk(probe, t.installedPluginVersion),
          serverVersion: _version(probe, hermes, t.serverVersion),
          bundledVersion: probe.bundledVersion,
          hermesUpdateCommand: probe.hermesUpdateCommand,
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
      if (resubscribes &&
          record.sid != null &&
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
        if (!waiting && !superseded) {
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

/// Whether [probe] says that [target]'s Hermes doesn't run the plugin.
bool _runsNoPlugin(PushTarget target, PushProbe? probe) =>
    switch (probe?.outcome) {
      PushProbeOutcome.needsHermesPlugin ||
      PushProbeOutcome.restartHermes => true,
      PushProbeOutcome.serverTooOld => target is HermesPushTarget,
      _ => false,
    };

/// The plugin version that runs on [target] after [probe], over the [stored]
/// one ([_version]): none where Hermes runs none.
String? _running(PushTarget target, PushProbe? probe, String? stored) =>
    _runsNoPlugin(target, probe)
    ? null
    : _version(probe, probe?.pluginVersion, stored);

/// The version on the server's disk after [probe], over the [stored] one: kept
/// when it wasn't read, none once the plugin has to be installed or enabled.
String? _onDisk(PushProbe? probe, String? stored) =>
    probe?.outcome == PushProbeOutcome.needsHermesPlugin
    ? null
    : probe?.installedPluginVersion ?? stored;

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

extension PushCoordinatorPluginVersions on PushCoordinator {
  /// [target]'s record once [probe] is in. A Hermes that didn't run the
  /// plugin may have lost the subscription with it, so what was verified
  /// before no longer counts: the setup that finds the plugin back
  /// subscribes and tests again, whoever starts it.
  PushSubscriptionRecord _recordAfter(PushTarget target, PushProbe? probe) {
    final record = _record(target.scope);
    if (record.verifiedAt == null || !_runsNoPlugin(target, probe)) {
      return record;
    }
    final unverified = record.copyWith(clearVerifiedAt: true);
    _saveRecordSoon(target.scope, unverified);
    return unverified;
  }

  /// Saves [record] without waiting. When that fails, the next save of any
  /// record writes it too.
  void _saveRecordSoon(String scope, PushSubscriptionRecord record) =>
      unawaited(
        _saveRecord(scope, record).catchError(
          (Object error) =>
              PushCoordinator._log('push-record-save-failed', error),
        ),
      );

  /// An install the person confirmed begins: what a page asked before it no
  /// longer counts.
  void _installBegins(String scope) {
    _runner(scope).setUps++;
    _setTarget(
      scope,
      (t) => t.copyWith(status: PushStatus.settingUp, clearFailure: true),
    );
  }

  /// Whether a page may ask [scope]'s Hermes for its plugin: push is on
  /// there, or waits for the plugin or for a newer Hermes, and isn't being
  /// taken away.
  bool _pageMayAsk(String scope) =>
      !_record(scope).optedOut &&
      _runner(scope).removal == null &&
      (_isOn(scope) ||
          _status(scope) == PushStatus.needsHermesPlugin ||
          _status(scope) == PushStatus.restartHermes ||
          _status(scope) == PushStatus.serverTooOld);

  /// Reads [scope]'s plugin version again, as its turns do
  /// ([_readHermesPluginVersion]), for the page that shows it: no version is
  /// stored, and an account whose push is on is otherwise checked once a
  /// day. It leaves the subscription alone: a kind more or less waits for the
  /// next turn's read or that check. A connection whose Hermes didn't run the
  /// plugin is asked again, and set up once it does. A read already running
  /// answers for this one. It never throws.
  Future<void> readPluginVersions(String scope) async {
    final target = _target(scope);
    if (target is! HermesPushTarget ||
        !_pageMayAsk(scope) ||
        !_hermesWatches.readingVersion(target.connectionId, reading: true)) {
      return;
    }
    final generation = _watchClients.generation(scope);
    final setUps = _runner(scope).setUps;
    bool stale() => _watchClients.generation(scope) != generation;
    try {
      final backend = await _watchClients.forTarget(target);
      await _readHermesPluginVersion(
        target,
        backend,
        stale,
        resubscribes: false,
        since: setUps,
      );
    } catch (error) {
      PushCoordinator._log('push-plugin-versions-read-failed', error);
      if (!stale()) {
        _setTarget(scope, (t) => t.copyWith(clearHermesUpdateCommand: true));
        _hermesWatches.readingVersion(target.connectionId, reading: false);
      }
    }
  }
}

/// A Hermes job's delivery targets could not be read, so "Notify me" is
/// not changed for it: writing them back would drop the unread ones.
final class HermesJobDeliveryUnknown implements Exception {
  const HermesJobDeliveryUnknown();

  @override
  String toString() => 'HermesJobDeliveryUnknown';
}
