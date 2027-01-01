/// What was typed for a thing and refused, for whoever opens it next: [D]. Things are
/// told apart by their key [K], also where that changes.
///
/// The newest word on a thing counts. A refusal that comes after something newer was
/// asked of it, whatever becomes of that, keeps nothing.
final class RefusedDrafts<K, D extends Object> {
  RefusedDrafts({this.onKept});

  final _newest = <K, int>{};
  final _kept = <K, D>{};

  /// Called as a draft is kept.
  final void Function()? onKept;

  /// Each new key of a thing, and the first one.
  final _first = <K, K>{};
  int _asked = 0;

  K _thing(K key) => _first[key] ?? key;

  /// Something is asked of [key], which is called [becomes] until that is refused: a
  /// key that no other thing has. What this returns is for the refusal: it keeps the
  /// draft it is given, and says whether it did.
  bool Function(D draft) ask(K key, {K? becomes}) {
    final thing = _thing(key);
    final renamed = becomes != null && _thing(becomes) != thing;
    if (renamed) _first[becomes] = thing;
    final number = _newest[thing] = ++_asked;
    _kept.remove(thing);
    return (draft) {
      if (renamed && _first[becomes] == thing) _first.remove(becomes);
      if (_newest[thing] != number) return false;
      _kept[thing] = draft;
      onKept?.call();
      return true;
    };
  }

  D? operator [](K key) => _kept[_thing(key)];

  /// The newest draft kept that [test] picks: it is its page's from now on.
  D? take(bool Function(D draft) test) {
    final key = [
      for (final MapEntry(:key, :value) in _kept.entries)
        if (test(value)) key,
    ].lastOrNull;
    return key == null ? null : _kept.remove(key);
  }
}
