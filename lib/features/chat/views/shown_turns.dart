import 'package:flutter/foundation.dart' show listEquals;

import '../widgets/answer_words.dart';

/// Whether a chat page at the chat's end goes along with what grows there, by
/// the rows it shows.
class ShownTurns {
  /// The page rests: no answer is being written that it goes along with. The
  /// turn on screen ended, or the chat was opened with none. What still comes
  /// under it (suggestions, a newer copy's turns) leaves the page where it is.
  /// A row built anew doesn't: it has another height at first.
  bool get rest => _rest;
  bool _rest = false;

  List<String> _rows = const [];

  /// The last row as the chat was opened. The chat opens at its end, also where
  /// its text comes later ([_coming]).
  String? _openedAt;
  String? _coming;

  /// The answer being written to a question from elsewhere, which came under a
  /// page at rest.
  String? _passed;

  bool get passesAnswer => _passed != null;

  /// The page was taken to the end: it goes along with that answer too.
  void goAlong() => _passed = null;

  /// Another chat comes.
  void reset() {
    _rows = const [];
    _passed = _openedAt = _coming = null;
  }

  /// [rows] are shown, [running] being the one whose answer is written.
  /// [mayComeUnder]: the page follows the chat's end, and a turn that is new
  /// wasn't asked here, where a question goes to the top.
  void show(
    List<String> rows, {
    required String? running,
    required bool mayComeUnder,
  }) {
    final shown = _rows;
    _rows = rows;
    if (shown.isEmpty) {
      _rest = true;
      _openedAt = rows.lastOrNull;
      _coming = null;
    } else if (!listEquals(rows, shown)) {
      if (mayComeUnder &&
          _rest &&
          rows.length > shown.length &&
          listEquals(rows.sublist(0, shown.length), shown)) {
        _passed = running;
      } else {
        _rest = false;
      }
    }
    if (running != null && running != _passed) _rest = false;
  }

  /// Takes in what [answer] says, and tells whether [rest] changed. [running]:
  /// an answer is being written.
  bool note(AnswerNotification answer, {required bool running}) {
    final before = _rest;
    switch (answer) {
      case AnswerComesNotification(:final row):
        if (row == null || row != _openedAt || row != _rows.lastOrNull) break;
        _coming = row;
        _rest = false;
      case AnswerWholeNotification(:final row):
        if (_coming != null && row != _coming) break;
        _coming = _openedAt = null;
        // By the answer's own end, as its row: the stream can close later.
        if (!running) _rest = true;
    }
    return _rest != before;
  }
}
