import 'package:conduit_core/utils/read_settled.dart'
    show forgetFailure, readFirstAnswer;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Reads a list for a page, which says at the first failure that it couldn't be
/// read. The provider's own tries go on behind that until [close].
final class FirstRead<T> {
  ProviderSubscription<AsyncValue<T>>? _behind;

  /// The first answer of [provider], asked again if it failed before. After a
  /// failure, [later] is called once a try behind it succeeds.
  Future<T> read(
    Ref ref,
    FutureProvider<T> provider, {
    required void Function() later,
  }) async {
    forgetFailure(ref.container, provider);
    final before = _behind;
    var failed = false;
    // The container's: the pages' own provider, which nobody listens to, would
    // pause one of its own, and with it the tries.
    final behind = _behind = ref.container.listen(provider, (_, next) {
      if (!failed || next.isLoading || next.hasError) return;
      failed = false;
      later();
    });
    before?.close();
    try {
      final answer = await readFirstAnswer(ref.container, provider);
      if (identical(_behind, behind)) close();
      return answer;
    } catch (_) {
      failed = true;
      rethrow;
    }
  }

  void close() {
    _behind?.close();
    _behind = null;
  }
}
