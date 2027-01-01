import 'dart:async';

/// Rows [T] of one server that are being deleted, by [K]: left out of what is shown
/// until it has answered, also of a read that comes meanwhile, and back where they
/// stood among the others where that is refused.
final class UnansweredDeletes<K, T> {
  UnansweredDeletes(this._keyOf);

  final K Function(T row) _keyOf;
  final _out = <K, Future<void>>{};
  final _rows = <K, T>{};

  /// How the rows stood, those left out among them.
  var _order = <K>[];

  bool isOut(K key) => _out.containsKey(key);

  /// [rows] without what is being deleted.
  List<T> left(List<T> rows) {
    if (_out.isEmpty && _rows.isEmpty) return rows;
    final keys = [for (final row in rows) _keyOf(row)];
    for (final key in _order) {
      if ((isOut(key) || _rows.containsKey(key)) && !keys.contains(key)) {
        keys.insert(_place(key, keys), key);
      }
    }
    _order = keys;
    final left = <T>[];
    for (final row in rows) {
      final key = _keyOf(row);
      if (isOut(key)) {
        _rows[key] = row;
      } else {
        left.add(row);
      }
    }
    return left;
  }

  /// [rows] with [key] again once it is not deleted after all.
  List<T> back(K key, List<T> rows) {
    if (isOut(key)) return rows;
    final row = _rows[key];
    final keys = [for (final row in rows) _keyOf(row)];
    if (row == null || keys.contains(key)) return rows;
    return [...rows]..insert(_place(key, keys), row);
  }

  /// What is known of [key] has changed while it is left out.
  void change(K key, T Function(T row) change) {
    if (_rows[key] case final row?) _rows[key] = change(row);
  }

  /// Right after the nearest row before it that [among] has, else before the nearest
  /// after it.
  int _place(K key, List<K> among) {
    final at = _order.indexOf(key);
    for (var i = at - 1; i >= 0; i--) {
      final there = among.indexOf(_order[i]);
      if (there >= 0) return there + 1;
    }
    for (var i = at + 1; i < _order.length; i++) {
      final there = among.indexOf(_order[i]);
      if (there >= 0) return there;
    }
    return among.length;
  }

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
      } finally {
        _rows.remove(key);
      }
    }());
    return answered.future;
  }
}
