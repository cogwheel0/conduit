import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'chat_timeline_row.dart';
import 'held_line.dart';

/// A [SliverList] that keeps what is on screen in place when a row it has
/// scrolled past changes height, or something comes or goes in the first one on
/// screen above the words read there.
///
/// A long answer comes in above the screen with its first blocks and gets the
/// rest over the next frames. A plain list pushes the rows after it down, and
/// can drop the one on screen for having left its cache area.
class ChatTimelineSliverList extends SliverList {
  const ChatTimelineSliverList({
    required super.delegate,
    required this.holdsPlace,
    required this.isScrolled,
    required this.blocksCome,
    required this.heldRow,
    this.topInset = 0,
    super.key,
  });

  /// Whether to do so in the layout under way.
  final ValueGetter<bool> holdsPlace;

  /// Whether a finger or a fling moves it. At rest the timeline itself holds a
  /// row that is on screen, once those above it are.
  final ValueGetter<bool> isScrolled;

  /// Whether an answer's blocks still come over the next frames. A finger can
  /// begin to move the list in the very layout that takes in some of them.
  final ValueGetter<bool> blocksCome;

  /// That row: none before it moves it, on screen or not.
  final ValueGetter<String?> heldRow;

  /// How much of the screen's top is covered.
  final double topInset;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderChatTimelineSliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
        holdsPlace: holdsPlace,
        isScrolled: isScrolled,
        blocksCome: blocksCome,
        heldRow: heldRow,
        topInset: topInset,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderSliverList renderObject,
  ) => (renderObject as _RenderChatTimelineSliverList)
    ..holdsPlace = holdsPlace
    ..isScrolled = isScrolled
    ..blocksCome = blocksCome
    ..heldRow = heldRow
    ..topInset = topInset;
}

class _RenderChatTimelineSliverList extends RenderSliverList {
  _RenderChatTimelineSliverList({
    required super.childManager,
    required this.holdsPlace,
    required this.isScrolled,
    required this.blocksCome,
    required this.heldRow,
    required this.topInset,
  });

  ValueGetter<bool> holdsPlace;

  ValueGetter<bool> isScrolled;

  ValueGetter<bool> blocksCome;

  ValueGetter<String?> heldRow;

  double topInset;

  @override
  void performLayout() {
    final holds = holdsPlace();
    final growth = holds ? _growthBeforeScreen() : 0.0;
    if (growth.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: growth);
      return;
    }
    super.performLayout();
    if (holds && isScrolled() || blocksCome()) {
      _lookWhatIsRead();
    } else {
      _read = null;
    }
  }

  /// The first row on screen, with the words read in it and where they were:
  /// none where it shows no text. As of the last layout, for a row that is to
  /// be laid out may have a newer copy's words in its boxes already.
  ({RenderTimelineRowLayout row, HeldLine? words, double top})? _read;

  /// How far below the top of a row at [offset] the uncovered screen begins.
  double _screenTopIn(double offset) =>
      topInset -
      (constraints.viewportMainAxisExtent - constraints.remainingPaintExtent) +
      constraints.scrollOffset -
      offset;

  void _lookWhatIsRead() {
    final last = _read;
    _read = null;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final offset = childScrollOffset(child)!;
      if (offset + paintExtentOf(child) <= constraints.scrollOffset) continue;
      final row = _timelineRowOf(child);
      if (row == null) return;
      final from = _screenTopIn(offset);
      final to = from + constraints.viewportMainAxisExtent;
      if (last != null && identical(last.row, row)) {
        // Looked for anew only once it left: a finger lays this out in every
        // frame.
        final top = last.words?.topIn(row);
        if (top != null && top >= from && top < to) {
          _read = (row: row, words: last.words, top: top);
          return;
        }
      }
      final words = HeldLine.of(row, from: from, to: to);
      _read = (row: row, words: words, top: words?.top ?? 0);
      return;
    }
  }

  @override
  void detach() {
    _read = null;
    super.detach();
  }

  RenderBox? _childOf(String? id) {
    if (id == null) return null;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      if (_timelineRowOf(child)?.messageId == id) return child;
    }
    return null;
  }

  /// Lays out the rows that ended before the screen and those on it that others
  /// are held by, and returns how far what is held moved.
  ///
  /// Going back up, that is what follows a row whose end is on screen: it was
  /// read last, while the row comes in from above. Otherwise it is the words
  /// read in the first row on screen.
  double _growthBeforeScreen() {
    final rowConstraints = constraints.asBoxConstraints();
    final screenEnd =
        constraints.scrollOffset + constraints.remainingPaintExtent;
    final scrolled = isScrolled();
    final goesUp =
        scrolled && constraints.userScrollDirection == ScrollDirection.forward;
    final held = scrolled ? null : _childOf(heldRow());
    var growth = 0.0;
    var first = true;
    double? begins;
    for (var row = firstChild; row != null; row = childAfter(row)) {
      final offset = childScrollOffset(row);
      if (offset == null || !row.hasSize) {
        // One that came in between: what is under it moves by all of it.
        if (begins == null ||
            held == null && begins > constraints.scrollOffset) {
          break;
        }
        row.layout(rowConstraints, parentUsesSize: true);
        (row.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset =
            begins;
        growth += paintExtentOf(row);
        continue;
      }
      final extent = paintExtentOf(row);
      begins = offset + extent;
      if (identical(row, held)) {
        if (offset < constraints.scrollOffset) {
          row.layout(rowConstraints, parentUsesSize: true);
          final now = paintExtentOf(row);
          // So much shorter that it would be dropped as one before the screen,
          // and nothing could be held.
          if (offset + now <= constraints.scrollOffset) growth += now - extent;
        }
        break;
      }
      final end = offset + extent;
      if (held != null || end <= constraints.scrollOffset) {
        row.layout(rowConstraints, parentUsesSize: true);
        growth += paintExtentOf(row) - extent;
        continue;
      }
      final timelineRow = scrolled ? _timelineRowOf(row) : null;
      // In a list that grows upwards a row's start moves nothing under it.
      if (timelineRow == null ||
          constraints.growthDirection == GrowthDirection.reverse) {
        break;
      }
      if (goesUp && end < screenEnd && childAfter(row) != null) {
        row.layout(rowConstraints, parentUsesSize: true);
        growth += paintExtentOf(row) - extent;
        first = false;
        continue;
      }
      // Under older rows that are on screen, what comes in this one pushes it
      // down: it is they who are first there.
      if (!first || _screenTopIn(offset) < 0) break;
      final lead = timelineRow.laidOutLeadExtent;
      row.layout(rowConstraints, parentUsesSize: true);
      final read = identical(_read?.row, timelineRow) ? _read : null;
      final now = read?.words?.topIn(timelineRow);
      growth += now != null
          ? now - read!.top
          : timelineRow.laidOutLeadExtent - lead;
      if (now != null) _read = (row: timelineRow, words: read!.words, top: now);
      break;
    }
    return growth;
  }
}

/// The row under the delegate's proxies.
RenderTimelineRowLayout? _timelineRowOf(RenderObject? row) {
  while (row is RenderProxyBox && row is! RenderTimelineRowLayout) {
    row = row.child;
  }
  return row is RenderTimelineRowLayout ? row : null;
}
