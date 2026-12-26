import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A [SliverList] that keeps what is on screen in place when a row it has
/// scrolled past changes height.
///
/// A long answer comes in above the screen with its first blocks and gets the
/// rest over the next frames. A plain list pushes the rows after it down, and
/// can drop the one on screen for having left its cache area.
class ChatTimelineSliverList extends SliverList {
  const ChatTimelineSliverList({
    required super.delegate,
    required this.holdsPlace,
    super.key,
  });

  /// Whether to do so in the layout under way.
  final ValueGetter<bool> holdsPlace;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderChatTimelineSliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
        holdsPlace: holdsPlace,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderSliverList renderObject,
  ) => (renderObject as _RenderChatTimelineSliverList).holdsPlace = holdsPlace;
}

class _RenderChatTimelineSliverList extends RenderSliverList {
  _RenderChatTimelineSliverList({
    required super.childManager,
    required this.holdsPlace,
  });

  ValueGetter<bool> holdsPlace;

  @override
  void performLayout() {
    final growth = holdsPlace() ? _growthBeforeScreen() : 0.0;
    if (growth.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: growth);
      return;
    }
    super.performLayout();
  }

  /// Lays out the rows that ended before the screen, and returns how much
  /// taller they are than they were.
  double _growthBeforeScreen() {
    final rowConstraints = constraints.asBoxConstraints();
    var growth = 0.0;
    for (var row = firstChild; row != null; row = childAfter(row)) {
      final offset = childScrollOffset(row);
      if (offset == null || !row.hasSize) break;
      final extent = paintExtentOf(row);
      if (offset + extent > constraints.scrollOffset) break;
      row.layout(rowConstraints, parentUsesSize: true);
      growth += paintExtentOf(row) - extent;
    }
    return growth;
  }
}
