import 'dart:async';

import 'package:riverpod/misc.dart' show ProviderBase, ProviderListenable;
import 'package:riverpod/riverpod.dart';

/// Awaits [provider]'s value while holding a listener on it.
///
/// Use this instead of `container.read(provider.future)`, everywhere.
///
/// A plain `read` creates no listener. When a provider is still building and
/// one of the providers it `watch`es changes, Riverpod 3 invalidates that
/// build. If something is listening, it rebuilds at once and the pending
/// future resolves with the new result. If nothing is listening, nothing
/// rebuilds it, and the future stays pending until the container is
/// disposed.
///
/// The mobile app never sees this, because a widget is always watching. The
/// daemon has no widgets, so here it was the ordinary case. Signing in
/// certifies the account's storage about 30 ms after the first model read
/// starts. `modelsProvider` watches that certification, so `models.list`
/// hung on every fresh sign-in. The live suite's "lists models" failure had
/// looked like a slow server.
Future<T> readSettled<T>(
  ProviderContainer container,
  ProviderListenable<Future<T>> provider,
) async {
  final subscription = container.listen<Future<T>>(provider, (_, _) {});
  try {
    return await subscription.read();
  } finally {
    subscription.close();
  }
}

/// The first answer of [provider]: its value, or why it could not be read.
/// Its `.future` waits for every try after a failure, and is disposed before
/// it says why when nobody listens.
Future<T> readFirstAnswer<T>(
  ProviderContainer container,
  ProviderListenable<AsyncValue<T>> provider,
) {
  final answer = Completer<T>();
  // An earlier load's failure is kept while this one goes on. This one can
  // fail with the very same object (a const), but is thrown anew.
  AsyncValue<T>? earlier;
  bool isEarlier(AsyncValue<T> load) =>
      load.isLoading &&
      identical(load.error, earlier?.error) &&
      identical(load.stackTrace, earlier?.stackTrace);
  void take(AsyncValue<T> load) {
    if (answer.isCompleted) return;
    if (load.hasError && !isEarlier(load)) {
      answer.completeError(load.error!, load.stackTrace);
    } else if (load.hasValue && !load.isLoading) {
      answer.complete(load.requireValue);
    }
  }

  final subscription = container.listen(provider, (_, next) => take(next));
  final now = subscription.read();
  if (now.isLoading) earlier = now;
  take(now);
  return answer.future.whenComplete(subscription.close);
}

/// Makes the next read of [provider] ask again when the last one failed. One
/// that is kept alive keeps its failure too, and once Riverpod's own tries have
/// ended, reading it only gives that failure back.
void forgetFailure(
  ProviderContainer container,
  ProviderBase<AsyncValue<Object?>> provider,
) {
  if (container.read(provider).hasError) container.invalidate(provider);
}
