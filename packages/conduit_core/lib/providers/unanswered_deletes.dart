import 'dart:async';

/// Rows of one server that are being deleted, by [K]: left out of what is shown until
/// it has answered, also of a read that comes meanwhile.
final class UnansweredDeletes<K> {
  final _out = <K, Future<void>>{};

  bool isOut(K key) => _out.containsKey(key);

  /// Leaves [key] out until [send] is done. [shows] is called at once, and once more
  /// where it is refused, which throws. Asked for again meanwhile, it is the same delete.
  Future<void> press(
    K key, {
    required Future<void> Function() send,
    required void Function() shows,
  }) {
    if (_out[key] case final out?) return out;
    final answered = Completer<void>();
    _out[key] = answered.future;
    shows();
    unawaited(() async {
      try {
        await send();
        _out.remove(key);
        answered.complete();
      } catch (error, stackTrace) {
        _out.remove(key);
        shows();
        answered.completeError(error, stackTrace);
      }
    }());
    return answered.future;
  }
}
