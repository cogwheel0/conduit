import 'dart:async';

import 'package:conduit_services/src/event_bus.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart' show ProviderContainer;

/// Once [ok] holds for what [provider] says.
Future<void> until<T>(
  ProviderContainer container,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = container.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}

/// Once [ok] holds: looked at now, and after each event [events] publishes.
///
/// Not in the tap itself, which hears an event before the windows do: what
/// looks at a window would miss the last one, and wait for ever.
Future<void> untilPublished(EventBus events, bool Function() ok) {
  if (ok()) return Future<void>.value();
  final done = Completer<void>();
  late final void Function() untap;
  untap = events.tap(
    (_, _, _) => scheduleMicrotask(() {
      if (done.isCompleted || !ok()) return;
      // The look can publish an event itself, whose own look ended the wait.
      if (done.isCompleted) return;
      done.complete();
      untap();
    }),
  );
  return done.future;
}
