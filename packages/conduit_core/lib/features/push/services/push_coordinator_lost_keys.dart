part of 'push_coordinator.dart';

/// Each coordinator's lost keys it already set up again for, and when it
/// last did ([_noticeLostKeys]).
final _lostSidsSeen = Expando<Set<String>>('push lost keys');
final _lostKeysSetUpAt = Expando<DateTime>('push lost keys set up at');

extension on PushCoordinator {
  /// Sets every target up again when a subscription its record names is not
  /// in [native], once per lost key: the platform deleted it outside a
  /// removal (the iOS push ledger repairs an unreadable removal list by
  /// deleting every key), and only the target being set up would make a new
  /// one. A target being removed is left to its removal. At most once in
  /// [PushTimings.resumeRetryInterval]: a platform that keeps listing none
  /// (iOS without the ledger's lock) would set them up without end.
  void _noticeLostKeys(List<PushSubscriptionKeys> native) {
    final listed = {for (final keys in native) keys.sid};
    final seen = _lostSidsSeen[this] ??= <String>{};
    var lost = false;
    for (final target in _targets ?? const <PushTarget>[]) {
      final sid = _record(target.scope).sid;
      if (sid == null ||
          listed.contains(sid) ||
          _runner(target.scope).removal != null) {
        continue;
      }
      if (seen.add(sid)) lost = true;
    }
    final last = _lostKeysSetUpAt[this];
    final now = _now();
    if (!lost ||
        (last != null && now.difference(last) < _timings.resumeRetryInterval)) {
      return;
    }
    _lostKeysSetUpAt[this] = now;
    unawaited(_reconcileAll(full: false, everyTarget: true));
  }
}
