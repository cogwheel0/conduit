import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:riverpod/riverpod.dart';

/// Drains an outbox again as what waits in it comes due: nothing else does,
/// until the next sync or send. One timer, set anew as each drain ends.
///
/// An op put off for a time of its own (`TimedOutboxDeferral`) is always come
/// back to. One that failed is only while [mayRetry]: coming online and coming
/// to the front drain the outbox themselves.
class OutboxWake {
  OutboxWake({
    required SyncClock clock,
    required bool Function() mayRetry,
    required void Function() drain,
  }) : _clock = clock,
       _mayRetry = mayRetry,
       _drain = drain;

  final SyncClock _clock;
  final bool Function() _mayRetry;
  final void Function() _drain;
  Timer? _timer;

  /// [timed] and [retry]: when the first op of each sort is due, in epoch
  /// seconds; null when none waits.
  void set({int? timed, int? retry}) {
    _timer?.cancel();
    // Asked only for a retry: the answer can start the connectivity check.
    final due = [?timed, if (retry != null && _mayRetry()) retry].minOrNull;
    if (due == null) return;
    // The clock says whole seconds, rounded down, and so may be up to one
    // behind: a wait counted from it ends once the op is due, never before.
    final wait = math.max(1, due - _clock.nowEpochSeconds());
    _timer = Timer(Duration(seconds: wait), () {
      if (due == timed || _mayRetry()) return _drain();
      set(timed: timed);
    });
  }

  void cancel() => _timer?.cancel();
}

/// Whether what failed in [ref]'s host may be tried again now: online, and not
/// in the background.
bool mayRetryOutbox(Ref ref) =>
    ref.mounted &&
    ref.read(isOnlineProvider) &&
    ref.read(appLifecycleProvider).current?.isBackground != true;
