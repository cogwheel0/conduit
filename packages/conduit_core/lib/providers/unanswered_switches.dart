/// Switches of one server that it has not answered yet, by [K]: each shows the side
/// last pressed, and one request at a time is out for it.
final class UnansweredSwitches<K> {
  final _out = <K, _Switch>{};

  /// Whether a press of [key] is not answered yet.
  bool isOut(K key) => _out.containsKey(key);

  /// The side to show for [key], which a read has on [said].
  bool shown(K key, bool said) {
    final out = _out[key];
    if (out == null) return said;
    out.said = said;
    return out.wanted;
  }

  /// Turns [key], which the server has on [said], to [on]. [shows] is called with the
  /// side to show, at once and when that changes. [send] answers the side the server
  /// has then; where that is not the one pressed last, it is asked once more.
  ///
  /// Answers whether this was the last press, and throws where that was refused:
  /// [shows] had the server's side by then. An older one's refusal says nothing.
  Future<bool> press(
    K key,
    bool on, {
    required bool said,
    required Future<bool> Function(bool on) send,
    required void Function(bool on) shows,
  }) async {
    final out = _out[key] ??= _Switch(said);
    out.wanted = on;
    final number = ++out.presses;
    shows(on);
    final settled = out.settled ??= _settle(key, out, send, shows);
    try {
      await settled;
    } catch (_) {
      if (number == out.presses) rethrow;
    }
    return number == out.presses;
  }

  Future<void> _settle(
    K key,
    _Switch out,
    Future<bool> Function(bool on) send,
    void Function(bool on) shows,
  ) async {
    int? again;
    try {
      while (true) {
        final press = out.presses;
        try {
          out.said = await send(out.wanted);
        } catch (_) {
          if (press == out.presses) rethrow;
          continue;
        }
        if (out.said == out.wanted || again == out.presses) break;
        if (press == out.presses) again = press;
      }
    } finally {
      _out.remove(key);
      if (out.said != out.wanted) shows(out.said);
    }
  }
}

final class _Switch {
  _Switch(this.said);

  bool said;
  bool wanted = false;
  int presses = 0;
  Future<void>? settled;
}
