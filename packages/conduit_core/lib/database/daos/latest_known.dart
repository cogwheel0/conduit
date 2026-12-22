/// The latest value known of one field of each chat this device has changed:
/// its share link, or its folder. Open WebUI keeps a chat's date when either
/// changes, so nothing in two copies of the chat tells which is newer; the
/// order of this run's reads and changes does.
///
/// Called in the chat's lock, or behind the account-wide barrier.
final class LatestKnown {
  /// [_next] gives each change its place in the order the reads share.
  LatestKnown(this._next);

  final int Function() _next;
  final _known = <String, ({int at, String? value})>{};

  /// Whether this device has changed chat [chatId]'s value.
  bool tracks(String chatId) => _known.containsKey(chatId);

  /// [value] is chat [chatId]'s from now on.
  void changed(String chatId, String? value) =>
      _known[chatId] = (at: _next(), value: value);

  /// The value of every chat tracked is gone.
  void clearedAll() {
    final at = _next();
    _known.updateAll((_, _) => (at: at, value: null));
  }

  /// The value to store for chat [chatId] from a copy read at [readAt] with
  /// [read] in it: the latest one, whether this device wrote it or a pull
  /// read it, or [read] for a chat not tracked. A copy that does not say when
  /// it was read is older than what is known.
  String? choose(String chatId, int? readAt, String? read) {
    final latest = _known[chatId];
    return latest == null || (readAt != null && readAt >= latest.at)
        ? read
        : latest.value;
  }

  /// A copy of chat [chatId] read at [readAt] was stored with [value]: the
  /// latest one, unless a later one is known. Called once the write has
  /// committed: a copy the merge refused says nothing of the value.
  void stored(String chatId, int? readAt, String? value) {
    final latest = _known[chatId];
    if (latest == null || readAt == null || readAt < latest.at) return;
    _known[chatId] = (at: readAt, value: value);
  }
}
