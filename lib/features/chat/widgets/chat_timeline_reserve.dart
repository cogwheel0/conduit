import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Lays out the transcript from the center row down (and what follows it)
/// and reserves blank scroll extent after it, so a pinned prompt can rest
/// under the toolbar while its reply is shorter than the screen.
///
/// The reserve is `max(0, usable - (contentEnd - pinnedTop))`, computed in
/// the same layout pass as the rows: `maxScrollExtent` holds steady while a
/// reply streams, and the reserve reaches zero once the reply fills the
/// screen. It wraps the rows rather than following them because a sibling
/// sliver is skipped when its own constraints are unchanged, even though
/// the rows above it resized. Adapted from `SliverTurnReserve` in the MIT
/// licensed `turns` package.
class SliverTimelineReserve extends MultiChildRenderObjectWidget {
  const SliverTimelineReserve({
    required this.anchorId,
    required this.anchorTopOf,
    required this.topInset,
    required this.bottomInset,
    required this.onAttach,
    required super.children,
    super.key,
  });

  final String? anchorId;

  /// Where a row is laid out, and the height of the time line it begins with.
  final ({double top, double lead})? Function(String id) anchorTopOf;
  final double topInset;
  final double bottomInset;
  final void Function(RenderSliverTimelineReserve reserve, bool attached)
  onAttach;

  @override
  RenderSliverTimelineReserve createRenderObject(BuildContext context) =>
      RenderSliverTimelineReserve(
        anchorId: anchorId,
        anchorTopOf: anchorTopOf,
        topInset: topInset,
        bottomInset: bottomInset,
        onAttach: onAttach,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSliverTimelineReserve renderObject,
  ) {
    renderObject
      ..anchorId = anchorId
      ..anchorTopOf = anchorTopOf
      ..topInset = topInset
      ..bottomInset = bottomInset
      ..onAttach = onAttach;
  }
}

class _TimelineReserveParentData extends SliverPhysicalParentData
    with ContainerParentDataMixin<RenderSliver> {
  double layoutOffset = 0;
}

class RenderSliverTimelineReserve extends RenderSliver
    with ContainerRenderObjectMixin<RenderSliver, _TimelineReserveParentData> {
  RenderSliverTimelineReserve({
    required String? anchorId,
    required this.anchorTopOf,
    required double topInset,
    required double bottomInset,
    required this.onAttach,
  }) : _anchorId = anchorId,
       _topInset = topInset,
       _bottomInset = bottomInset;

  ({double top, double lead})? Function(String id) anchorTopOf;
  void Function(RenderSliverTimelineReserve reserve, bool attached) onAttach;

  String? _anchorId;
  set anchorId(String? value) {
    if (_anchorId == value) return;
    _anchorId = value;
    reserved = 0;
    anchorMeasured = false;
    _anchorHadNoLead = false;
    markNeedsLayout();
  }

  double _topInset;
  set topInset(double value) {
    if (_topInset == value) return;
    _topInset = value;
    markNeedsLayout();
  }

  double _bottomInset;
  set bottomInset(double value) {
    if (_bottomInset == value) return;
    _bottomInset = value;
    markNeedsLayout();
  }

  /// Blank extent kept after the content for the pinned prompt. Keeps its
  /// last value while the prompt is not laid out.
  double reserved = 0;

  /// Whether the pinned prompt has been laid out since it was pinned.
  bool anchorMeasured = false;
  bool _anchorHadNoLead = false;

  /// Whether [id] is the pinned prompt and had no time line above it as it was
  /// first laid out. It rests by its words: a line that comes in later stands
  /// above them.
  bool restsByWords(String id) => _anchorHadNoLead && id == _anchorId;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    onAttach(this, true);
  }

  @override
  void detach() {
    onAttach(this, false);
    super.detach();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! _TimelineReserveParentData) {
      child.parentData = _TimelineReserveParentData();
    }
  }

  @override
  void performLayout() {
    final constraints = this.constraints;
    var offset = 0.0;
    var maxPaintExtent = 0.0;
    var childHasVisualOverflow = false;
    final cacheStart = constraints.scrollOffset + constraints.cacheOrigin;
    final cacheEnd = cacheStart + constraints.remainingCacheExtent;

    var child = firstChild;
    while (child != null) {
      final beforePaintExtent = calculatePaintOffset(
        constraints,
        from: 0,
        to: offset,
      );
      final childScrollOffset = math.max(
        0.0,
        constraints.scrollOffset - offset,
      );
      final childRemainingPaintExtent = math.max(
        0.0,
        constraints.remainingPaintExtent - beforePaintExtent,
      );
      final childCacheStart = math.max(0.0, cacheStart - offset);
      final childCacheEnd = math.max(childCacheStart, cacheEnd - offset);
      child.layout(
        constraints.copyWith(
          scrollOffset: childScrollOffset,
          overlap: math.max(0.0, constraints.overlap - beforePaintExtent),
          precedingScrollExtent: constraints.precedingScrollExtent + offset,
          remainingPaintExtent: childRemainingPaintExtent,
          cacheOrigin: math.min(0.0, childCacheStart - childScrollOffset),
          remainingCacheExtent: math.max(
            childRemainingPaintExtent,
            childCacheEnd - childCacheStart,
          ),
        ),
        parentUsesSize: true,
      );
      final childGeometry = child.geometry!;
      if (childGeometry.scrollOffsetCorrection != null) {
        geometry = SliverGeometry(
          scrollOffsetCorrection: childGeometry.scrollOffsetCorrection,
        );
        return;
      }
      final parentData = child.parentData! as _TimelineReserveParentData
        ..layoutOffset = offset
        ..paintOffset = switch (constraints.axis) {
          Axis.vertical => Offset(0, beforePaintExtent),
          Axis.horizontal => Offset(beforePaintExtent, 0),
        };
      offset += childGeometry.scrollExtent;
      maxPaintExtent += childGeometry.maxPaintExtent;
      childHasVisualOverflow =
          childHasVisualOverflow || childGeometry.hasVisualOverflow;
      child = parentData.nextSibling;
    }

    final anchorId = _anchorId;
    final viewport = parent;
    if (anchorId == null) {
      reserved = 0;
    } else if (viewport is RenderViewport) {
      // The prompt's list (this one, or the older list the viewport laid
      // out before it) is laid out by now.
      if (anchorTopOf(anchorId) case (:final top, :final lead)) {
        if (!anchorMeasured) _anchorHadNoLead = lead == 0;
        anchorMeasured = true;
        final anchorTop = _anchorHadNoLead ? top + lead : top;
        final usable = math.max(
          0.0,
          constraints.viewportMainAxisExtent - _topInset - _bottomInset,
        );
        final contentFromAnchor =
            offset - (anchorTop - viewport.scrollOffsetOf(this, 0));
        reserved = math.max(0.0, usable - contentFromAnchor);
      }
    }

    final scrollExtent = offset + reserved;
    final paintExtent = math.min(
      calculatePaintOffset(constraints, from: 0, to: scrollExtent),
      constraints.remainingPaintExtent,
    );
    geometry = SliverGeometry(
      scrollExtent: scrollExtent,
      paintExtent: paintExtent,
      maxPaintExtent: math.max(scrollExtent, maxPaintExtent),
      cacheExtent: math.max(
        paintExtent,
        math.min(
          calculateCacheOffset(constraints, from: 0, to: scrollExtent),
          constraints.remainingCacheExtent,
        ),
      ),
      hasVisualOverflow:
          childHasVisualOverflow ||
          scrollExtent > constraints.remainingPaintExtent ||
          constraints.scrollOffset > 0,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _TimelineReserveParentData;
      if (child.geometry!.visible) {
        context.paintChild(child, offset + parentData.paintOffset);
      }
      child = parentData.nextSibling;
    }
  }

  @override
  bool hitTestChildren(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) {
    var child = lastChild;
    while (child != null) {
      final parentData = child.parentData! as _TimelineReserveParentData;
      if (child.geometry!.hitTestExtent > 0 &&
          result.addWithAxisOffset(
            paintOffset: parentData.paintOffset,
            mainAxisOffset: childMainAxisPosition(child),
            crossAxisOffset: 0,
            mainAxisPosition: mainAxisPosition,
            crossAxisPosition: crossAxisPosition,
            hitTest: child.hitTest,
          )) {
        return true;
      }
      child = parentData.previousSibling;
    }
    return false;
  }

  @override
  double childMainAxisPosition(RenderSliver child) {
    final paintOffset =
        (child.parentData! as _TimelineReserveParentData).paintOffset;
    return switch (constraints.axis) {
      Axis.vertical => paintOffset.dy,
      Axis.horizontal => paintOffset.dx,
    };
  }

  @override
  double childScrollOffset(RenderSliver child) =>
      (child.parentData! as _TimelineReserveParentData).layoutOffset;

  @override
  void applyPaintTransform(RenderSliver child, Matrix4 transform) {
    (child.parentData! as _TimelineReserveParentData).applyPaintTransform(
      transform,
    );
  }
}
