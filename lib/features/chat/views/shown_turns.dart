import 'package:conduit_core/models/chat_comparison.dart'
    show kEndUnknownMetadataKey, kMessageServerUnfinishedMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../widgets/answer_words.dart';
import '../widgets/chat_timeline_viewport.dart'
    show ChatTimelineViewportController;

/// Who moves the transcript: a new question on its way to the top, the chat's
/// end, or the reader.
enum ChatTimelineScrollMode { anchoringNewTurn, followingLatest, freeScrolling }

/// Whether [answer] is not known to have ended.
bool isUnfinishedAnswer(ChatMessage? answer) =>
    answer != null &&
    answer.role == 'assistant' &&
    (answer.isStreaming ||
        answer.metadata?[kMessageServerUnfinishedMetadataKey] == true ||
        answer.metadata?[kEndUnknownMetadataKey] == true);

/// Whether a chat that opened at the place it was left at stands at its end there, until
/// somebody scrolls. That is so where the page shows no way to the end.
class KeptPlace {
  bool _untouched = false;
  bool _isFound = false;
  bool _isEnd = false;

  bool get isEnd => _untouched && _isEnd;

  void opens({required bool atPlace}) {
    _untouched = atPlace;
    _isFound = _isEnd = false;
  }

  void touched() => _untouched = false;

  /// The page shows its end, or not ([atEnd]), and [chat] found the place, or misses it:
  /// then it opened at its end. That is for good where its messages have other ids with
  /// each read, as Hermes's do. An older copy has the place only later, and counts for
  /// nothing then. Returns whether the chat is at its end now, with the place found.
  bool shows(ChatTimelineViewportController chat, {required bool atEnd}) {
    final isFound = chat.hasOpened;
    if (!_untouched || !isFound && !chat.missesPlace) return false;
    // What comes below later takes nobody from the end, and what goes can show it.
    final wasEnd = _isEnd && _isFound == isFound;
    _isFound = isFound;
    _isEnd = wasEnd || atEnd;
    return isFound && atEnd && !wasEnd;
  }
}

/// Whether a chat page at the chat's end goes along with what grows there, by
/// the rows it shows.
class ShownTurns {
  /// The page rests: no answer is being written that it goes along with. The
  /// turn on screen ended, or the chat was opened with none. What still comes
  /// under it (suggestions, a newer copy's turns) leaves the page where it is.
  /// A row built anew doesn't: it has another height at first.
  bool get rest => _rest;
  bool _rest = false;

  /// What is on screen stays, and what is new comes below it.
  bool staysPut(ChatTimelineScrollMode mode) =>
      mode == ChatTimelineScrollMode.freeScrolling || restsAtEnd(mode);

  bool restsAtEnd(ChatTimelineScrollMode mode) =>
      mode == ChatTimelineScrollMode.followingLatest && _rest;

  bool goesAlong(ChatTimelineScrollMode mode) =>
      mode == ChatTimelineScrollMode.followingLatest && !_rest;

  List<String> _rows = const [];

  /// The last row as the chat was opened. The chat opens at its end, also where
  /// its text comes later ([_coming]).
  String? _openedAt;
  String? _coming;

  /// The rows that came under a page at rest: turns asked elsewhere.
  Set<String> _under = const {};

  /// A turn begun here came finished: the page goes to it, and then rests.
  bool _shows = false;

  /// The answer being written, and the last one the page went along with.
  String? _running;
  String? _along;

  bool get passesAnswer => _under.isNotEmpty || _rest && _running != null;

  /// The page was taken to the end: it goes along with an answer there, too, and
  /// rests where none is being written.
  void goAlong() {
    if (_running == null) _rest = true;
    _along = _running ?? (_under.isEmpty ? _along : _rows.lastOrNull);
    _under = const {};
  }

  /// Another chat comes.
  void reset() {
    _rows = const [];
    _under = const {};
    _running = _along = _openedAt = _coming = null;
    _shows = false;
  }

  /// [rows] are shown, [running] being the one whose answer is written, and
  /// [askedHere] whether that, or with none the last one, was begun in this
  /// app. [unfinished]: the last answer is not known to have ended.
  ///
  /// The page goes along with an answer asked here, one it went along with
  /// before, and one that was running as the chat was opened. The news of a turn
  /// from elsewhere comes in pieces and in any order: its rows, that its answer
  /// is written, its question under its answer. None of them moves a page at
  /// rest.
  void show(
    List<String> rows, {
    required String? running,
    required bool askedHere,
    required bool unfinished,
    required ChatTimelineScrollMode mode,
  }) {
    if (_shows) _rest = true;
    _shows = false;
    final shown = _rows;
    _rows = rows;
    _running = running;
    if (shown.isEmpty) {
      _rest = true;
      _openedAt = rows.lastOrNull;
      _along = unfinished ? _openedAt : null;
      _coming = null;
    } else if (!listEquals(rows, shown)) {
      final known = [
        for (final row in shown)
          if (!_under.contains(row)) row,
      ];
      if (restsAtEnd(mode) &&
          rows.length >= known.length &&
          listEquals(rows.sublist(0, known.length), known)) {
        _under = {...rows.skip(known.length)};
        if (running == null && askedHere) {
          _rest = false;
          _shows = true;
          _under = const {};
        }
      } else {
        _rest = false;
        _under = const {};
      }
    }
    if (running == null || _rest && !askedHere && running != _along) return;
    _rest = false;
    _along = running;
    _under = const {};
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
      case AnswerVersionNotification():
    }
    return _rest != before;
  }
}
