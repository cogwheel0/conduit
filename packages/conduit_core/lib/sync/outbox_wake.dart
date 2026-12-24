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
    required void Function({required bool retries}) drain,
    OutboxRetryGate? gate,
  }) : _clock = clock,
       _drain = drain,
       _gate = gate;

  final SyncClock _clock;
  final void Function({required bool retries}) _drain;
  final OutboxRetryGate? _gate;
  Timer? _timer;
  void Function()? _leaveGate;
  ({int? timed, int? retry})? _waits;

  /// [timed] and [retry]: when the first op of each sort is due, in epoch
  /// seconds; null when none waits.
  void set({int? timed, int? retry}) {
    cancel();
    _waits = (timed: timed, retry: retry);
    // Asked only for a retry: the answer can start the connectivity check.
    final open = retry == null || (_gate?.isOpen ?? true);
    if (!open) {
      _leaveGate = _gate!.onOpen(() {
        cancel();
        _drain(retries: true);
      });
    }
    final due = [?timed, if (open) ?retry].minOrNull;
    if (due == null) return;
    // The clock says whole seconds, rounded down, and so may be up to one
    // behind: a wait counted from it ends once the op is due, never before.
    final wait = math.max(1, due - _clock.nowEpochSeconds());
    _timer = Timer(Duration(seconds: wait), () {
      final open = _gate?.isOpen ?? true;
      if (!open && due != timed) return set(timed: timed, retry: retry);
      cancel();
      _drain(retries: open);
    });
  }

  /// Waits on as before, for a host whose providers were built anew: what
  /// listened to the gate went with the old ones.
  void renew() {
    if (_waits case (:final timed, :final retry)) {
      set(timed: timed, retry: retry);
    }
  }

  void cancel() {
    _timer?.cancel();
    _leaveGate?.call();
    _leaveGate = null;
    _waits = null;
  }
}

/// Whether what failed in a host may be tried again now: online, and not in
/// the background.
class OutboxRetryGate {
  const OutboxRetryGate(this._current);

  /// The host's ref as it is now: a notifier gets another with each build.
  final Ref Function() _current;
  Ref get _ref => _current();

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
