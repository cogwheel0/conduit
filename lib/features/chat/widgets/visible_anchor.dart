import 'held_line.dart';

/// What the transcript keeps in its place on screen while rows come, go or change
/// their height.
class VisibleAnchor {
  const VisibleAnchor(
    this.messageId,
    this.offsetFromTopInset, {
    this.line,
    this.below,
    this.recoversCenter = false,
  });

  final String messageId;

  /// Of the row's own content, under its lead: a line that comes or goes above
  /// a message must not move its words.
  final double offsetFromTopInset;

  /// The words first read in the row, which are held instead, and where they are
  /// from the inset.
  final WordsAtTop? line;

  /// The next row with words, held where [line] is there no more: a step of an
  /// answer can lose all it shows to an earlier one.
  final VisibleAnchor? below;

  /// The row the list counted from is gone: this is held even where nothing
  /// else is, until it is laid out from another one.
  final bool recoversCenter;

  VisibleAnchor recovering(bool recoversCenter) => VisibleAnchor(
    messageId,
    offsetFromTopInset,
    line: line,
    below: below,
    recoversCenter: recoversCenter,
  );

  VisibleAnchor over(VisibleAnchor below) => VisibleAnchor(
    messageId,
    offsetFromTopInset,
    line: line,
    below: below,
    recoversCenter: recoversCenter,
  );

  /// The same where the page could not hold it, but [by] further down. The row's
  /// content is at [offset] now.
  VisibleAnchor movedBy(double by, {double? offset}) => VisibleAnchor(
    messageId,
    offset ?? offsetFromTopInset + by,
    line: switch (line) {
      (:final words, offset: final at) => (words: words, offset: at + by),
      null => null,
    },
    below: below?.movedBy(by),
    recoversCenter: recoversCenter,
  );
}
