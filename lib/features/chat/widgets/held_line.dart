import 'dart:math' show min;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// How far below [ancestor]'s top [box] is laid out. By the plain offsets: a
/// transform may ask a box for its size, which layout forbids here.
double _topWithin(RenderObject ancestor, RenderObject box) {
  var top = 0.0;
  for (
    RenderObject? at = box;
    at != null && !identical(at, ancestor);
    at = at.parent
  ) {
    top += _offsetInParent(at);
  }
  return top;
}

double _offsetInParent(RenderObject box) => switch (box.parentData) {
  BoxParentData(:final offset) => offset.dy,
  TextParentData(:final offset?) => offset.dy,
  _ => 0,
};

/// A control of a row that shows something else in the row when pressed: it
/// stays under the finger then. [below]: it stands under what it changes.
class PressedSpot extends SingleChildRenderObjectWidget {
  const PressedSpot({required this.below, required super.child, super.key});

  final bool below;

  @override
  RenderPressedSpot createRenderObject(BuildContext context) =>
      RenderPressedSpot(below);

  @override
  void updateRenderObject(BuildContext context, RenderPressedSpot spot) =>
      spot.below = below;
}

class RenderPressedSpot extends RenderProxyBox {
  RenderPressedSpot(this.below);

  bool below;
}

/// The words somebody reads in a row of the transcript, found again after the
/// row was laid out anew: something may have come above them by then, and a
/// newer copy of the message is drawn in the older one's boxes.
///
/// Reads no box's size, so it is safe while the transcript lays out.
class HeldLine {
  HeldLine._(this._found);

  /// The words of [row] first read between [from] and [to], from the row's top,
  /// and the texts after them. In a text that the screen's top cuts, that is its
  /// first line on screen.
  static HeldLine? of(RenderObject row, {required double from, double? to}) {
    final found = <_Text>[];
    _visitTexts(row, 0, (text, top) {
      if (to != null && top >= to) return false;
      final end = top + text.textSize.height;
      if (top >= from || end > from) {
        final line = top >= from ? null : _firstLine(text, from - top);
        found.add((
          box: text,
          words: text.text.toPlainText(),
          line: line,
          top: top + _lineTop(text, line),
        ));
      }
      return found.length < _kept;
    });
    return found.isEmpty ? null : HeldLine._(found);
  }

  /// Where the first line of [text] begins that is whole below [from], or the
  /// one that [from] cuts where that is the last.
  static TextPosition _firstLine(RenderParagraph text, double from) {
    final cut = text.getPositionForOffset(Offset(0, from));
    final cutTop = _lineTop(text, cut);
    if (cutTop >= from) return cut;
    // The line can be taller than its words: a formula stands in it.
    final step = text.getFullHeightForCaret(cut) + 1;
    for (var y = cutTop + step; y < text.textSize.height; y += step) {
      final line = text.getPositionForOffset(Offset(0, y));
      if (line.offset != cut.offset) return line;
    }
    return cut;
  }

  static double _lineTop(RenderParagraph text, TextPosition? line) =>
      line == null ? 0 : text.getOffsetForCaret(line, Rect.zero).dy;

  /// The last text of [row] on screen between [from] and [to], by its last line
  /// there, and those before it.
  static HeldLine? lastOf(
    RenderObject row, {
    required double from,
    required double to,
  }) {
    final found = <_Text>[];
    _visitTexts(row, 0, (text, top) {
      if (top >= to) return false;
      if (top + text.textSize.height > from) {
        found.add((
          box: text,
          words: text.text.toPlainText(),
          line: null,
          top: top,
        ));
        if (found.length > _kept) found.removeAt(0);
      }
      return true;
    });
    if (found.isEmpty) return null;
    // What changes its height within the text can stand above that line.
    final (:box, :words, line: _, :top) = found.removeLast();
    final end = min(to - top, box!.textSize.height);
    final line = box.getPositionForOffset(Offset(box.textSize.width, end - 1));
    return HeldLine._([
      (box: box, words: words, line: line, top: top + _lineTop(box, line)),
      ...found.reversed,
    ]);
  }

  /// The [PressedSpot] of [row] that stands [below] what it changes, or above.
  static HeldLine? spotOf(RenderObject row, {required bool below}) =>
      switch (_spotTop(row, 0, below)) {
        final top? => _HeldSpot(top, below: below),
        _ => null,
      };

  static double? _spotTop(RenderObject box, double top, bool below) {
    if (box is RenderPressedSpot && box.below == below) return top;
    double? found;
    box.visitChildrenForSemantics((child) {
      found ??= _spotTop(child, top + _offsetInParent(child), below);
    });
    return found;
  }

  /// One of them may be the very text that changes.
  static const int _kept = 3;

  final List<_Text> _found;

  double get top => _found.first.top;

  /// The words alone, to be looked for in other rows later on.
  HeldLine get apart => HeldLine._([
    for (final (box: _, :words, :line, :top) in _found)
      (box: null, words: words, line: line, top: top),
  ]);

  /// Where [top] is in [row] now, or null when none of the words are left.
  double? topIn(RenderObject row) {
    final first = _found.first;
    // All of them: a box can hold the same words from another place by now.
    if (_found.every((text) => _isStill(text, row))) {
      return _topWithin(row, first.box!) + _lineTop(first.box!, first.line);
    }
    final now = <(String, RenderParagraph, double)>[];
    _visitTexts(row, 0, (box, top) {
      now.add((box.text.toPlainText(), box, top));
      return true;
    });
    List<double> movesOf(_Text text) => [
      for (final (words, box, top) in now)
        if (words == text.words) top + _lineTop(box, text.line) - text.top,
    ];
    for (final text in _found) {
      final moves = movesOf(text);
      if (moves.isEmpty) continue;
      // The same words can be there twice: those around them tell which.
      int agreeing(double move) => _found
          .where(
            (other) => movesOf(other).any((its) => (its - move).abs() < 1),
          )
          .length;
      moves.sort((a, b) {
        final more = agreeing(b).compareTo(agreeing(a));
        return more != 0 ? more : a.abs().compareTo(b.abs());
      });
      return first.top + moves.first;
    }
    return null;
  }

  static bool _isStill(_Text text, RenderObject row) {
    final box = text.box;
    if (box == null ||
        !box.attached ||
        box.text.toPlainText() != text.words) {
      return false;
    }
    RenderObject? at = box;
    while (at != null && !identical(at, row)) {
      at = at.parent;
    }
    return at != null;
  }
}

class _HeldSpot extends HeldLine {
  _HeldSpot(this.top, {required this.below}) : super._(const []);

  @override
  final double top;
  final bool below;

  @override
  double? topIn(RenderObject row) => HeldLine._spotTop(row, 0, below);
}

/// Words on screen, and where they are from the list's top inset.
typedef WordsAtTop = ({HeldLine words, double offset});

/// How far the words [at] the top are from where they were, in [rows] with their tops from
/// the list's top inset, one under the other. Read as several messages an answer is higher
/// or lower than it was as one, so the distance can lead to one before or after theirs.
/// Where the words are there more than once, those that followed them tell which, and then
/// the distance.
double? nearestMoveOf(
  WordsAtTop at,
  Iterable<({RenderObject row, double top})> rows,
) {
  final now = <(String, RenderParagraph, double)>[];
  for (final (:row, :top) in rows) {
    _visitTexts(row, top, (box, top) {
      now.add((box.text.toPlainText(), box, top));
      return true;
    });
  }
  final found = at.words._found;
  for (final (i, text) in found.indexed) {
    (int, double)? best;
    for (final (place, (words, box, top)) in now.indexed) {
      if (words != text.words) continue;
      final by =
          top +
          HeldLine._lineTop(box, text.line) -
          (text.top - found.first.top) -
          at.offset;
      final apart = _apart(now, place, found.skip(i + 1));
      if (best == null ||
          apart < best.$1 ||
          apart == best.$1 && by.abs() < best.$2.abs()) {
        best = (apart, by);
      }
    }
    if (best != null) return best.$2;
  }
  return null;
}

/// How much stands between the text at [place] of [now] and [next], one after the other.
/// One that doesn't come soon counts as the furthest.
int _apart(
  List<(String, RenderParagraph, double)> now,
  int place,
  Iterable<_Text> next,
) {
  const furthest = 8;
  var apart = 0;
  for (final text in next) {
    final until = min(place + 1 + furthest, now.length);
    final at = now.indexWhere((it) => it.$1 == text.words, place + 1);
    if (at < 0 || at >= until) {
      apart += furthest;
    } else {
      apart += at - place - 1;
      place = at;
    }
  }
  return apart;
}

/// [top] is of [line] in it, or of the text itself where that is null.
typedef _Text = ({
  RenderParagraph? box,
  String words,
  TextPosition? line,
  double top,
});

/// Every text under [box] with its top, until [visit] says it is enough.
bool _visitTexts(
  RenderObject box,
  double top,
  bool Function(RenderParagraph text, double top) visit,
) {
  // A code block is marked again while its row is laid out: what it measures then is of
  // the last time, which only a debug build refuses to say.
  var isMarked = false;
  assert(() {
    isMarked = box.debugNeedsLayout;
    return true;
  }());
  if (isMarked) return true;
  if (box is RenderParagraph) return visit(box, top);
  var more = true;
  // Leaves out what is there and not shown.
  box.visitChildrenForSemantics((child) {
    if (more) more = _visitTexts(child, top + _offsetInParent(child), visit);
  });
  return more;
}
