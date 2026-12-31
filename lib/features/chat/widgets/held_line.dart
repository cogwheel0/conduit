import 'package:flutter/rendering.dart';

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

/// The words somebody reads in a row of the transcript, found again after the
/// row was laid out anew: something may have come above them by then, and a
/// newer copy of the message is drawn in the older one's boxes.
///
/// Reads no box's size, so it is safe while the transcript lays out.
class HeldLine {
  HeldLine._(this._found);

  /// The first text of [row] that begins between [from] and [to], from the
  /// row's top, and the texts around it; else the one that reaches past [from].
  static HeldLine? of(RenderObject row, {required double from, double? to}) {
    final found = <_Text>[];
    _Text? cut;
    _visitTexts(row, 0, (text, top) {
      if (to != null && top >= to) return false;
      if (top >= from) {
        found.add((box: text, words: text.text.toPlainText(), top: top));
      } else if (top + text.textSize.height > from) {
        cut = (box: text, words: text.text.toPlainText(), top: top);
      }
      return found.length < _kept;
    });
    // One that the screen's top cuts comes second: what stands under it may
    // take the place of the first and be taller, as a formula of its source.
    if (cut case final cut?) found.insert(found.isEmpty ? 0 : 1, cut);
    return found.isEmpty ? null : HeldLine._(found);
  }

  /// One of them may be the very text that changes.
  static const int _kept = 3;

  final List<_Text> _found;

  double get top => _found.first.top;

  /// Where [top] is in [row] now, or null when none of the words are left.
  double? topIn(RenderObject row) {
    final first = _found.first;
    // All of them: a box can hold the same words from another place by now.
    if (_found.every((text) => _isStill(text, row))) {
      return _topWithin(row, first.box);
    }
    final now = <(String, double)>[];
    _visitTexts(row, 0, (box, top) {
      now.add((box.text.toPlainText(), top));
      return true;
    });
    for (final text in _found) {
      final moves = [
        for (final (words, top) in now)
          if (words == text.words) top - text.top,
      ];
      if (moves.isEmpty) continue;
      // The same words can be there twice: those around them tell which.
      int agreeing(double move) => _found
          .where(
            (other) => now.any(
              (it) =>
                  it.$1 == other.words && (it.$2 - other.top - move).abs() < 1,
            ),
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
    if (!text.box.attached || text.box.text.toPlainText() != text.words) {
      return false;
    }
    RenderObject? at = text.box;
    while (at != null && !identical(at, row)) {
      at = at.parent;
    }
    return at != null;
  }
}

typedef _Text = ({RenderParagraph box, String words, double top});

/// Every text under [box] with its top, until [visit] says it is enough.
bool _visitTexts(
  RenderObject box,
  double top,
  bool Function(RenderParagraph text, double top) visit,
) {
  if (box is RenderParagraph) return visit(box, top);
  var more = true;
  // Leaves out what is there and not shown.
  box.visitChildrenForSemantics((child) {
    if (more) more = _visitTexts(child, top + _offsetInParent(child), visit);
  });
  return more;
}
