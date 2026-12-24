/// The sign-in a page is on now. A newer one ends it, and so does leaving the
/// page: as it is left, not once it is disposed, which is after it animated
/// away. What clears the device or a web view's store for a sign-in asks the
/// attempt it was begun for.
final class SignInAttempts {
  Object? _now;
  bool _left = false;

  /// Whether the page was left ([leave]).
  bool get left => _left;

  /// Begins a sign-in, and returns whether it still is the page's. Never,
  /// once the page was left.
  bool Function() begin() {
    _now = _left ? null : Object();
    return current;
  }

  /// Whether the sign-in the page is on now still is, asked later.
  bool Function() get current {
    final mine = _now;
    return () => mine != null && identical(_now, mine);
  }

  /// Ends the sign-in the page is on, before the page knows whether it can be
  /// left: it may stay, and begin another.
  void callOff() => _now = null;

  /// The page is left: no sign-in of it is current any more.
  void leave() {
    _left = true;
    _now = null;
  }
}
