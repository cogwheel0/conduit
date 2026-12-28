import 'dart:async';

/// A send that takes words of the user's into the chat.
abstract interface class CallWordsSend {
  /// Takes the words back: true when the chat does not get them any more, and
  /// false once they are stored, or being stored.
  bool withdraw();

  /// Completes once it is known: true when the chat has the words, false when
  /// the send failed for good.
  Future<bool> get stored;
}

/// What the user said in a realtime call, by the voice's input, until the chat
/// has it or the call lets it go.
///
/// Each is either heard or being sent, and nothing else is remembered of it.
/// When the call's account goes, what the chat does not get is kept elsewhere
/// ([leave]), and what became of it is told once.
final class CallWords {
  final _said = <String, ({String words, CallWordsSend? send})>{};
  bool _left = false;
  final _idle = <Completer<void>>[];

  /// The user said [words], as input [id]: all of them, when more came since.
  void heard(String id, String words) {
    if (_left) return;
    _said[id] = (words: words, send: _said[id]?.send);
  }

  /// The chat has the words of [id], or the call lets them go.
  void letGo(String id) {
    _said.remove(id);
    _tellIdle();
  }

  /// [send] takes the words of [id] into the chat. One that fails while the
  /// account is there says so itself, as the send of a typed message does.
  void sending(String id, CallWordsSend send) {
    final said = _said[id];
    if (said == null) return;
    _said[id] = (words: said.words, send: send);
    unawaited(
      send.stored.then((_) {
        if (identical(_said[id]?.send, send)) letGo(id);
      }),
    );
  }

  /// The call is over: what nothing sends any more is let go. Completes once
  /// nothing is left.
  Future<void> over() {
    _said.removeWhere((_, said) => said.send == null);
    final idle = Completer<void>();
    _idle.add(idle);
    _tellIdle();
    return idle.future;
  }

  void _tellIdle() {
    if (_said.isNotEmpty) return;
    for (final idle in _idle) {
      idle.complete();
    }
    _idle.clear();
  }

  /// The call's account is gone. [keep]s what the chat does not get, in the
  /// order it was said, and [tell]s whether all of that was kept; without such
  /// words neither is called.
  ///
  /// The words nothing stores yet are handed to [keep] before this returns, as
  /// the account's storage closes. Those being stored follow, should that fail.
  /// With no [keep], what the account held is deleted with it, on the user's
  /// word: so are these.
  Future<void> leave({
    required Future<bool> Function(String words)? keep,
    required void Function({required bool kept}) tell,
  }) async {
    if (_left) return;
    _left = true;
    final said = _said.values.toList();
    _said.clear();
    _tellIdle();
    if (keep == null) return;
    final free = <String>[];
    final storing = <({String words, CallWordsSend send})>[];
    for (final (:words, :send) in said) {
      if (send == null || send.withdraw()) {
        free.add(words);
      } else {
        storing.add((words: words, send: send));
      }
    }
    final results = [if (free.isNotEmpty) keep(free.join('\n'))];
    final failed = [
      for (final (:words, :send) in storing)
        if (!await send.stored) words,
    ];
    if (failed.isNotEmpty) results.add(keep(failed.join('\n')));
    if (results.isEmpty) return;
    tell(kept: (await Future.wait(results)).every((kept) => kept));
  }
}
