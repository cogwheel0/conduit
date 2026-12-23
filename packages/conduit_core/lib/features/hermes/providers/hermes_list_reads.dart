import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';

/// Riverpod's default retry, and the daemon's, read a list ten more times over
/// 38 s while a pull, or a first load, waits on the last. A Hermes list says
/// at once that it could not be read; a pull, opening it, each change that
/// invalidates it, and [askAgainWhileLookedAt] are the retry.
Duration? doNotRetryHermesListRead(int retryCount, Object error) => null;

/// How often a list that could not be read is asked for again while somebody
/// looks at it: as often as a page reads an idle one.
const Duration kHermesFailedListWait = Duration(seconds: 15);

/// Asks again for the list of [ref], whose read just failed: every
/// [kHermesFailedListWait] while somebody looks at it, and at once when
/// somebody looks at it anew. One nobody looks at is left alone, so a gateway
/// that is gone is not asked for a hidden page or from the background.
///
/// [failed] says whether the list still stands failed: a quiet read may have
/// replaced it since.
void askAgainWhileLookedAt(Ref ref, {required bool Function() failed}) {
  void ask() {
    // Asking may itself build the list anew, for another client: [ref] is over.
    if (ref.mounted && failed() && ref.mounted) ref.invalidateSelf();
  }

  final timer = Timer.periodic(kHermesFailedListWait, (_) {
    final phase = ref.read(appLifecycleProvider).current;
    if (!ref.isPaused && !(phase?.isBackground ?? false)) ask();
  });
  ref.onDispose(timer.cancel);
  // Not while the widget that looks is still being built.
  ref.onResume(() => scheduleMicrotask(ask));
}

/// A notifier whose list follows [askAgainWhileLookedAt].
mixin HermesListReads<T> on AsyncNotifier<T> {
  /// [read]s the list for [build].
  @protected
  Future<T> reading(Future<T> Function() read) async {
    final ref = this.ref;
    try {
      return await read();
    } catch (_) {
      if (ref.mounted) {
        askAgainWhileLookedAt(ref, failed: () => state.hasError);
      }
      rethrow;
    }
  }

  /// Somebody opens the list: one that could not be read is read anew, for
  /// what reads it once and does not follow it.
  void opened() {
    if (state.hasError && !state.isLoading) ref.invalidateSelf();
  }
}
