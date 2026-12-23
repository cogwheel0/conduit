import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:riverpod/riverpod.dart';

/// Drains an outbox again as what waits in it comes due: nothing else does,
/// until the next sync or send. One timer, set anew with each op put off.
///
/// An op put off for a time of its own (`TimedOutboxDeferral`) is always come
/// back to. One that failed is only while the [gate] is open, and else as it
/// opens: a sync that brings another account back drains only that one's.
class OutboxWake {
  OutboxWake({
    required SyncClock clock,
    required void Function() drain,
    OutboxRetryGate? gate,
  }) : _clock = clock,
       _drain = drain,
       _gate = gate;

  final SyncClock _clock;
  final void Function() _drain;
  final OutboxRetryGate? _gate;
  Timer? _timer;
  void Function()? _leaveGate;

  /// [timed] and [retry]: when the first op of each sort is due, in epoch
  /// seconds; null when none waits.
  void set({int? timed, int? retry}) {
    cancel();
    // Asked only for a retry: the answer can start the connectivity check.
    final open = retry == null || (_gate?.isOpen ?? true);
    if (!open) {
      _leaveGate = _gate!.onOpen(() {
        cancel();
        _drain();
      });
    }
    final due = [?timed, if (open) ?retry].minOrNull;
    if (due == null) return;
    // The clock says whole seconds, rounded down, and so may be up to one
    // behind: a wait counted from it ends once the op is due, never before.
    final wait = math.max(1, due - _clock.nowEpochSeconds());
    _timer = Timer(Duration(seconds: wait), () {
      if (due == timed || (_gate?.isOpen ?? true)) return _drain();
      set(timed: timed, retry: retry);
    });
  }

  void cancel() {
    _timer?.cancel();
    _leaveGate?.call();
    _leaveGate = null;
  }
}

/// Whether what failed in a host may be tried again now: online, and not in
/// the background.
class OutboxRetryGate {
  const OutboxRetryGate(this._ref);

  final Ref _ref;

  bool get isOpen =>
      _ref.mounted &&
      _ref.read(isOnlineProvider) &&
      _ref.read(appLifecycleProvider).current?.isBackground != true;

  /// Calls [then] each time it finds itself open, until what this returns is
  /// called.
  void Function() onOpen(void Function() then) {
    if (!_ref.mounted) return () {};
    void look() {
      if (isOpen) then();
    }

    final online = _ref.listen(isOnlineProvider, (_, _) => look());
    final phases = _ref
        .read(appLifecycleProvider)
        .changes
        .listen((_) => look());
    return () {
      online.close();
      phases.cancel();
    };
  }
}
