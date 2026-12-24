import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';

/// Riverpod's default retry, and the daemon's, read a list ten more times over
/// 38 s while a pull, or a first load, waits on the last. A Hermes list says
/// at once that it could not be read; a pull, opening it, each change that
/// invalidates it, and [HermesListReads] are the retry.
Duration? doNotRetryHermesListRead(int retryCount, Object error) => null;

/// How often a list that could not be read is asked for again while somebody
/// looks at it: as often as a page reads an idle one.
const Duration kHermesFailedListWait = Duration(seconds: 15);

/// A notifier whose list, when it could not be read, is asked for again every
/// [kHermesFailedListWait] while somebody looks at it, and at once when
/// somebody looks anew. Who draws it says so ([looking]): a listener alone may
/// be a page that was left or a closed drawer. One nobody looks at is left
/// alone, so a gateway that is gone is not asked for a hidden page or from the
/// background.
mixin HermesListReads<T> on AsyncNotifier<T> {
  final _lookers = <Object>{};
  bool _failed = false;
  Timer? _again;

  /// What a read beside [build]'s answered while that one was out: it was
  /// asked later, so it is the newer.
  (T,)? _newer;

  /// [read]s the list for [build].
  @protected
  Future<T> reading(Future<T> Function() read) async {
    final ref = this.ref;
    ref.onDispose(_stopAsking);
    _newer = null;
    try {
      final value = await read();
      if (!ref.mounted) return value;
      _failed = false;
      _stopAsking();
      return _newer?.$1 ?? value;
    } catch (_) {
      if (!ref.mounted) rethrow;
      if (_newer case (final value,)) return value;
      _failed = true;
      _askAgain();
      rethrow;
    }
  }

  /// Shows [value], read beside the list shown.
  @protected
  void publish(T value) {
    _newer = (value,);
    _failed = false;
    _stopAsking();
    state = AsyncData(value);
  }

  /// Whether the list is on screen where [who] draws it.
  void looking(Object who, bool looks) {
    final before = _lookers.isNotEmpty;
    looks ? _lookers.add(who) : _lookers.remove(who);
    if (!before && looks) opened();
    _askAgain();
  }

  /// Somebody opens the list: one that could not be read is read anew.
  void opened() {
    if (_failed && ref.mounted && !state.isLoading) ref.invalidateSelf();
  }

  void _askAgain() {
    if (!_failed || _lookers.isEmpty) return _stopAsking();
    _again ??= Timer.periodic(kHermesFailedListWait, (_) {
      final phase = ref.read(appLifecycleProvider).current;
      if (!(phase?.isBackground ?? false)) opened();
    });
  }

  void _stopAsking() {
    _again?.cancel();
    _again = null;
  }
}
