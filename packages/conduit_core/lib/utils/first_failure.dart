import 'dart:async';

extension FirstFailure<T> on Future<T> {
  /// This, a `(a, b).wait` or one of three, but failing as the first of them
  /// that failed did: [ParallelWaitError] hides it from who asks for its type.
  Future<T> get orFirstFailure async {
    try {
      return await this;
    } on ParallelWaitError<Object?, Object?> catch (error) {
      final first = switch (error.errors) {
        (final AsyncError? a, final AsyncError? b) => a ?? b,
        (final AsyncError? a, final AsyncError? b, final AsyncError? c) =>
          a ?? b ?? c,
        _ => null,
      };
      if (first == null) rethrow;
      Error.throwWithStackTrace(first.error, first.stackTrace);
    }
  }
}
