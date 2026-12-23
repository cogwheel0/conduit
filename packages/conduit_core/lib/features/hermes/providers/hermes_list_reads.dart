import 'dart:async';

import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesGatewaySignInRequired;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDashboardSignInExpired, HermesDesktopHttpException;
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

/// Whether Hermes refused the sign-in with [error]: only the person can
/// settle that, so asking again by itself is of no use.
bool hermesSignInRefused(Object error) => switch (error) {
  HermesGatewaySignInRequired() || HermesDashboardSignInExpired() => true,
  HermesDesktopHttpException(:final status) => status == 401 || status == 403,
  DioException(:final response) => const {
    401,
    403,
  }.contains(response?.statusCode),
  _ => false,
};

/// The failed lists somebody looks at, asked again together on one timer,
/// which runs while there is any.
final class _FailedLists {
  _FailedLists(this._ref);

  final Ref _ref;
  final _asks = <void Function()>{};
  Timer? _timer;

  void add(void Function() ask) {
    _asks.add(ask);
    _timer ??= Timer.periodic(kHermesFailedListWait, (_) {
      final phase = _ref.read(appLifecycleProvider).current;
      if (phase?.isBackground ?? false) return;
      for (final ask in _asks.toList()) {
        ask();
      }
    });
  }

  void remove(void Function() ask) {
    _asks.remove(ask);
    if (_asks.isEmpty) dispose();
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}

final _failedListsProvider = Provider<_FailedLists>((ref) {
  final lists = _FailedLists(ref);
  ref.onDispose(lists.dispose);
  return lists;
});

/// A notifier whose list, when it could not be read, is asked for again every
/// [kHermesFailedListWait] while somebody looks at it, and at once when
/// somebody looks anew. Who draws it says so ([looking]): a listener alone may
/// be a page that was left or a closed drawer. One nobody looks at is left
/// alone, so a gateway that is gone is not asked for a hidden page or from the
/// background. So is a sign-in Hermes refused, but for a new look.
mixin HermesListReads<T> on AsyncNotifier<T> {
  final _lookers = <Object>{};
  bool _failed = false;
  bool _refused = false;

  /// Asks for what is drawn with the list and failed on its own ([beside]),
  /// and whether that was a refused sign-in.
  final _beside = <void Function(), bool>{};
  _FailedLists? _asking;

  /// What a read beside [build]'s answered while that one was out: it was
  /// asked later, so it is the newer.
  (T,)? _newer;

  /// [read]s the list for [build].
  @protected
  Future<T> reading(Future<T> Function() read) async {
    final ref = this.ref;
    _newer = null;
    try {
      final value = await noting(read);
      return ref.mounted ? _newer?.$1 ?? value : value;
    } catch (_) {
      if (!ref.mounted) rethrow;
      if (_newer case (final value,)) {
        _failed = false;
        _askAgain();
        return value;
      }
      rethrow;
    }
  }

  /// [read]s what the list is made of, for [build].
  @protected
  Future<R> noting<R>(Future<R> Function() read) async {
    final ref = this.ref;
    ref.onDispose(_stopAsking);
    try {
      final value = await read();
      if (ref.mounted) {
        _failed = false;
        _askAgain();
      }
      return value;
    } catch (error) {
      if (ref.mounted) {
        _failed = true;
        _refused = hermesSignInRefused(error);
        _askAgain();
      }
      rethrow;
    }
  }

  /// [read]s, for the provider of [ref], what is drawn with this list: when
  /// that fails it is asked for again as this list is.
  Future<R> beside<R>(Ref ref, Future<R> Function() read) async {
    try {
      return await read();
    } catch (error) {
      if (ref.mounted) {
        void ask() {
          if (ref.mounted) ref.invalidateSelf();
        }

        _beside[ask] = hermesSignInRefused(error);
        ref.onDispose(() {
          _beside.remove(ask);
          if (!_wanted) _stopAsking();
        });
        _askAgain();
      }
      rethrow;
    }
  }

  /// Shows [value], read beside the list shown.
  @protected
  void publish(T value) {
    _newer = (value,);
    _failed = false;
    _askAgain();
    state = AsyncData(value);
  }

  /// Whether the list is on screen where [who] draws it.
  void looking(Object who, bool looks) {
    final before = _lookers.isNotEmpty;
    looks ? _lookers.add(who) : _lookers.remove(who);
    if (!before && looks) _ask();
    _askAgain();
  }

  /// Somebody opens the list: one that could not be read is read anew.
  void opened() {
    if (_failed && ref.mounted && !state.isLoading) ref.invalidateSelf();
  }

  void _ask({bool timed = false}) {
    if (!timed || !_refused) opened();
    for (final MapEntry(key: ask, value: refused) in [..._beside.entries]) {
      if (!timed || !refused) ask();
    }
  }

  void _askTimed() => _ask(timed: true);

  bool get _wanted =>
      _lookers.isNotEmpty &&
      (_failed && !_refused || _beside.containsValue(false));

  void _askAgain() {
    if (!_wanted) return _stopAsking();
    if (_asking != null || !ref.mounted) return;
    final lists = ref.read(_failedListsProvider)..add(_askTimed);
    _asking = lists;
  }

  void _stopAsking() {
    _asking?.remove(_askTimed);
    _asking = null;
  }
}
