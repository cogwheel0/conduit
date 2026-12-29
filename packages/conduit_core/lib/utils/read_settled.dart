import 'dart:async';

import 'package:conduit_core/error/api_error.dart';
import 'package:dio/dio.dart';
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

/// Why a list has nothing to show while the next account's is read: what was
/// held is the last account's.
final class HeldForAnotherAccount implements Exception {
  const HeldForAnotherAccount();

  @override
  String toString() => 'HeldForAnotherAccount()';
}

/// The first answer of [provider]: its value, or why it could not be read.
/// Its `.future` waits for every try after a failure, and is disposed before
/// it says why when nobody listens.
///
/// With [ask], which has it read again, the first answer from then on, whoever
/// asked for it: what stands before is none, and [ask] may end later. One that
/// ends with the failure from before still there leaves the answer to a read
/// that took its place.
Future<T> readFirstAnswer<T>(
  ProviderContainer container,
  ProviderListenable<AsyncValue<T>> provider, {
  Future<void> Function()? ask,
}) {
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
    // The account changed meanwhile: the next one's is on its way.
    if (load.isLoading && load.error is HeldForAnotherAccount) return;
    if (load.hasError && !isEarlier(load)) {
      answer.completeError(load.error!, load.stackTrace);
    } else if (load.hasValue && !load.isLoading) {
      answer.complete(load.requireValue);
    }
  }

  final subscription = container.listen(provider, (_, next) => take(next));
  final now = subscription.read();
  if (now.isLoading || ask != null) earlier = now;
  if (ask == null) {
    take(now);
  } else {
    unawaited(() async {
      try {
        await ask();
      } catch (error, stackTrace) {
        if (!answer.isCompleted) answer.completeError(error, stackTrace);
        return;
      }
      if (answer.isCompleted || subscription.closed) return;
      final ended = subscription.read();
      // The failure from before: another read took over, and will answer.
      if (ended.hasError &&
          identical(ended.error, now.error) &&
          identical(ended.stackTrace, now.stackTrace)) {
        return;
      }
      // An answer equal to the one before was not heard of.
      take(ended);
    }());
  }
  return answer.future.whenComplete(subscription.close);
}

/// Makes the next read of [provider] ask again when the last one failed. One
/// that is kept alive keeps its failure too, and once Riverpod's own tries have
/// ended, reading it only gives that failure back.
void forgetFailure(
  ProviderContainer container,
  ProviderBase<AsyncValue<Object?>> provider,
) {
  final error = container.read(provider).error;
  // The next account's is on its way already.
  if (error == null || error is HeldForAnotherAccount) return;
  container.invalidate(provider);
}

/// Whether [error] is the server's own answer, a 4xx, which asking again does
/// not change.
bool refusedByServer(Object error) {
  final status = switch (error) {
    DioException(:final response) => response?.statusCode,
    ApiError(:final statusCode) => statusCode,
    _ => null,
  };
  return status != null && status >= 400 && status < 500;
}

extension WhenRead<T> on AsyncValue<T> {
  /// [when] for a view with Retry. A read that failed is tried again by itself
  /// for half a minute, as loading: it stays [error] meanwhile. Only
  /// [retryPressed], until that is answered, shows [loading] in its place.
  R whenRead<R>({
    required bool retryPressed,
    required R Function(T data) data,
    required R Function() loading,
    required R Function(Object error, StackTrace stackTrace) error,
  }) => when(
    skipLoadingOnReload: retrying,
    data: data,
    loading: loading,
    error: retryPressed ? (_, _) => loading() : error,
  );
}
