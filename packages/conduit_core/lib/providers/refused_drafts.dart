/// What was typed for a thing [K] and refused, for whoever opens it next: [D].
///
/// The newest word on a thing counts. A refusal that comes after something newer was
/// asked of it, whatever becomes of that, keeps nothing.
final class RefusedDrafts<K, D extends Object> {
  final _newest = <K, int>{};
  final _kept = <K, D>{};
  int _asked = 0;

  /// Something is asked of [key]. What this returns keeps the draft it is given, where
  /// that is refused, and says whether it did.
  bool Function(D draft) ask(K key) {
    final number = _newest[key] = ++_asked;
    _kept.remove(key);
    return (draft) {
      if (_newest[key] != number) return false;
      _kept[key] = draft;
      return true;
    };
  }

  D? operator [](K key) => _kept[key];

  /// The newest draft kept for a thing that [test] picks: it is its page's from now on.
  D? take(bool Function(K key) test) {
    final key = _kept.keys.where(test).lastOrNull;
    return key == null ? null : _kept.remove(key);
  }
}
