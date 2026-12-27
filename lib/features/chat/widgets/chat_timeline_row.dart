import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A row of the chat timeline: [lead], when there is one, above [child].
///
/// The timeline holds the content in place, not the row's top, so a lead can
/// come or go without moving it. The content keeps its state meanwhile.
class ChatTimelineRow extends StatelessWidget {
  const ChatTimelineRow({super.key, this.lead, required this.child});

  final Widget? lead;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (lead case final lead?) _RowLead(child: lead),
      KeyedSubtree(key: const ValueKey('chat-row-content'), child: child),
    ],
  );
}

class _RowLead extends SingleChildRenderObjectWidget {
  const _RowLead({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRowLead();
}

/// Tells its row how high it is, before the row's own layout ends.
class _RenderRowLead extends RenderProxyBox {
  RenderTimelineRowLayout? _row;
  double extent = 0;

  @override
  void performLayout() {
    super.performLayout();
    extent = size.height;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    RenderObject? above = parent;
    while (above != null && above is! RenderTimelineRowLayout) {
      above = above.parent;
    }
    _row = above as RenderTimelineRowLayout?;
    _row?._lead = this;
  }

  @override
  void detach() {
    if (identical(_row?._lead, this)) _row?._lead = null;
    _row = null;
    super.detach();
  }
}

/// Reports a row's laid-out extent and [RenderBox] directly during layout,
/// avoiding per-message [GlobalKey] allocation and post-frame-only discovery.
class TimelineRowLayout extends SingleChildRenderObjectWidget {
  const TimelineRowLayout({
    required this.messageId,
    required this.onLayout,
    required this.onAttach,
    required this.onDetach,
    required super.child,
  });

  final String messageId;
  final void Function(String id, double extent, RenderTimelineRowLayout box)
  onLayout;
  final void Function(String id, RenderTimelineRowLayout box) onAttach;
  final void Function(String id, RenderTimelineRowLayout box) onDetach;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderTimelineRowLayout(
        messageId: messageId,
        onLayout: onLayout,
        onAttach: onAttach,
        onDetach: onDetach,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderTimelineRowLayout renderObject,
  ) {
    renderObject
      ..messageId = messageId
      ..onLayout = onLayout
      ..onAttach = onAttach
      ..onDetach = onDetach;
  }
}

class RenderTimelineRowLayout extends RenderProxyBox {
  RenderTimelineRowLayout({
    required String messageId,
    required this.onLayout,
    required this.onAttach,
    required this.onDetach,
  }) : _messageId = messageId;

  String _messageId;
  String get messageId => _messageId;
  set messageId(String value) {
    if (_messageId == value) return;
    if (attached) onDetach(_messageId, this);
    _messageId = value;
    markNeedsLayout();
  }

  void Function(String id, double extent, RenderTimelineRowLayout box) onLayout;
  void Function(String id, RenderTimelineRowLayout box) onAttach;
  void Function(String id, RenderTimelineRowLayout box) onDetach;
  double extent = 0;

  _RenderRowLead? _lead;

  /// The height of what stands above the row's content ([ChatTimelineRow.lead]).
  double get leadExtent => _lead?.extent ?? 0;

  /// [leadExtent] as of the row's last layout: a lead that goes is out of the
  /// tree before the next one.
  double laidOutLeadExtent = 0;

  /// The list entry this row belongs to (the delegate's repaint boundary,
  /// whose only child the row is), or `null` outside a list.
  RenderObject? get _listEntry {
    RenderObject entry = this;
    while (entry.parent is! RenderSliver) {
      final parent = entry.parent;
      if (parent == null) return null;
      entry = parent;
    }
    return entry;
  }

  /// Whether the row's list holds it in its keep-alive bucket, attached but
  /// neither laid out nor painted.
  bool get parked => switch (_listEntry?.parentData) {
    final SliverMultiBoxAdaptorParentData data => data.keptAlive,
    _ => false,
  };

  /// This row's top as a scroll offset in its viewport, read from the
  /// sliver layout offsets rather than any size, so it is safe while the
  /// viewport lays out. `null` when the row is not laid out.
  ///
  /// The row is the only child of its list entry's proxies (the delegate's
  /// repaint boundary), so its top is the entry's.
  double? get laidOutTop {
    if (!attached) return null;
    final entry = _listEntry;
    if (entry == null) return null;
    final list = entry.parent! as RenderSliver;
    final parentData = entry.parentData;
    if (parentData is! SliverMultiBoxAdaptorParentData ||
        parentData.keptAlive) {
      return null;
    }
    final layoutOffset = parentData.layoutOffset;
    if (layoutOffset == null) return null;
    var top = list;
    while (top.parent is RenderSliver) {
      top = top.parent! as RenderSliver;
    }
    final viewport = top.parent;
    if (viewport is! RenderViewport) return null;
    final leadingEdge = viewport.scrollOffsetOf(
      top,
      layoutOffset +
          list.constraints.precedingScrollExtent -
          top.constraints.precedingScrollExtent,
    );
    return switch (list.constraints.growthDirection) {
      GrowthDirection.forward => leadingEdge,
      GrowthDirection.reverse => leadingEdge - extent,
    };
  }

  @override
  void performLayout() {
    super.performLayout();
    extent = size.height;
    laidOutLeadExtent = leadExtent;
    onLayout(_messageId, extent, this);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    // A row back from its list's keep-alive bucket keeps its old layout when
    // its constraints are unchanged, so it may never reach [performLayout].
    // Its parked flag is cleared only after this, so readers check [parked].
    if (hasSize) onAttach(_messageId, this);
  }

  @override
  void detach() {
    onDetach(_messageId, this);
    super.detach();
  }
}
