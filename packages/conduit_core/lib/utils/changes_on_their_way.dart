import 'dart:async';

/// A change of what a place shows that its server has not answered yet.
abstract class ChangeOnItsWay<T> {
  final _made = Completer<bool>();

  /// Whether it was made, once that is known.
  Future<bool> get made => _made.future;

  /// Whether what [place] shows is changed by it.
  bool concerns(Object place);

  /// Whether it waits for [earlier], as both are of the same thing.
  bool waitsFor(covariant ChangeOnItsWay<T> earlier);

  /// Whether another has the name it gives. That is the server's to refuse, and what
  /// is shown stays as it was until it is read again.
  bool get taken => false;

  T appliedTo(T shown);
}

/// The changes on their way, over what was last read.
class ChangesOnTheirWay<T, C extends ChangeOnItsWay<T>> {
  final _onTheirWay = <C>[];

  /// Those that were made, each with the newest request for a list by then: what an
  /// older one brings may be from before.
  final _made = <({C change, int at})>[];
  ({Object place, T listed})? _read;

  Iterable<C> get onTheirWay => _onTheirWay;

  /// What was last read of [place], with the changes made since; null where another
  /// was read last.
  T? last(Object place) => _read?.place == place ? _read?.listed : null;

  /// Whether a change was made since what is known of [place] was asked for: the rest
  /// of its list doesn't go on from there.
  bool outdated(Object place) =>
      _made.any((made) => made.change.concerns(place));

  /// What [place] shows, now that its server lists [listed], for request [asked].
  T read(Object place, T listed, int asked) {
    _made.removeWhere((made) => made.change.concerns(place) && made.at < asked);
    final now = [
      for (final made in _made)
        if (made.change.concerns(place)) made.change,
    ].fold(listed, (listed, change) => change.appliedTo(listed));
    _read = (place: place, listed: now);
    return shown(place, now);
  }

  /// What [place] shows; [listed] where nothing was read of it here.
  T shown(Object place, T listed) {
    final read = _read;
    if (read == null || read.place != place) {
      _read = (place: place, listed: listed);
    }
    return [
      for (final change in _onTheirWay)
        if (change.concerns(place)) change,
    ].fold(_read!.listed, (shown, change) => change.appliedTo(shown));
  }

  /// [change] is on its way. Answers once those it waits for have ended: false where
  /// one of them failed, as it is of something else then than what was shown.
  Future<bool> begin(C change) async {
    final before = [
      for (final other in _onTheirWay)
        if (change.waitsFor(other))
          // Whatever becomes of one that isn't shown, what is shown was there.
          other.made.then((made) => made || other.taken),
    ];
    _onTheirWay.add(change);
    return !(await Future.wait(before)).contains(false);
  }

  /// [change] was [made], or not; [at]: the newest request for a list by now.
  void end(C change, {required bool made, required int at}) {
    if (!_onTheirWay.remove(change)) return;
    if (made) {
      _made.add((change: change, at: at));
      final read = _read;
      if (read != null && change.concerns(read.place)) {
        _read = (place: read.place, listed: change.appliedTo(read.listed));
      }
    }
    change._made.complete(made);
  }

  /// Another server is shown: nothing waits for what the last one was asked.
  void forget() {
    final forgotten = [..._onTheirWay];
    _onTheirWay.clear();
    _made.clear();
    for (final change in forgotten) {
      change._made.complete(false);
    }
  }
}
