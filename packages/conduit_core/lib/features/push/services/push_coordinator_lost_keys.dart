part of 'push_coordinator.dart';

/// Each coordinator's lost keys it already set up again for, when it last
/// did, and the setup waiting for that minute to end, with the keys it is for
/// ([_noticeLostKeys]).
final _lostSidsSeen = Expando<Set<String>>('push lost keys');
final _lostKeysSetUpAt = Expando<DateTime>('push lost keys set up at');
final _lostKeysSetUpLater = Expando<(Timer, Set<String>)>(
  'push lost keys set up later',
);

extension on PushCoordinator {
  /// Sets each target up again when the subscription its record names is not
  /// in [native], once per lost key: the platform deleted it outside a
  /// removal (the iOS push ledger repairs an unreadable removal list by
  /// deleting every key), and only the target being set up would make a new
  /// one. A target being removed is left to its removal. At most once in
  /// [PushTimings.resumeRetryInterval], since a platform that keeps listing
  /// none (iOS without the ledger's lock) would set them up without end: a
  /// loss noticed sooner waits for it, and counts as handled only then.
  void _noticeLostKeys(List<PushSubscriptionKeys> native) {
    final listed = {for (final keys in native) keys.sid};
    final seen = _lostSidsSeen[this] ??= <String>{};
    final lost = <String>{};
    for (final target in _targets ?? const <PushTarget>[]) {
      final sid = _record(target.scope).sid;
      if (sid == null ||
          listed.contains(sid) ||
          seen.contains(sid) ||
          _runner(target.scope).removal != null) {
        continue;
      }
      lost.add(sid);
    }
    if (lost.isEmpty) return;
    if (_lostKeysSetUpLater[this] case (_, final waiting)?) {
      waiting.addAll(lost);
      return;
    }
    final last = _lostKeysSetUpAt[this];
    final wait = last == null
        ? Duration.zero
        : _timings.resumeRetryInterval - _now().difference(last);
    if (wait <= Duration.zero) return _setUpLostKeys(lost);
    _lostKeysSetUpLater[this] = (
      Timer(wait, () {
        _lostKeysSetUpLater[this] = null;
        _setUpLostKeys(lost);
      }),
      lost,
    );
  }

  /// Whether [scope]'s push is on with nothing more to do on a pass: not
  /// while a plugin update of it that did not finish waits for this app
  /// run's try ([PushPluginUpdates.owesRetry]).
  bool _settledOn(String scope, Ref ref) =>
      _isOn(scope) &&
      !_record(scope).unanswered &&
      !ref.read(pushPluginUpdatesProvider.notifier).owesRetry(scope);

  bool _mayRetry(String scope, DateTime now) {
    final last = _runner(scope).lastAttempt;
    return last == null || now.difference(last) >= _timings.resumeRetryInterval;
  }

  /// Sets up the targets that still name one of the [lost] keys. One signed
  /// out since names none, or is still being removed: set up now, it would
  /// leave a new subscription on the server its session is about to end on.
  /// With push off no target names one, and a setup does nothing once the
  /// coordinator is disposed.
  void _setUpLostKeys(Set<String> lost) {
    (_lostSidsSeen[this] ??= <String>{}).addAll(lost);
    _lostKeysSetUpAt[this] = _now();
    for (final target in _targets ?? const <PushTarget>[]) {
      if (lost.contains(_record(target.scope).sid) &&
          _runner(target.scope).removal == null) {
        unawaited(_reconcile(target));
      }
    }
  }
}
