import 'dart:math' as math;
import 'dart:ui' show DisplayFeatureType;

import 'package:flutter/widgets.dart';

import 'foldable_scope.dart';

/// The edge of iPhone Duo's system bar strip that [context]'s pane reaches,
/// or null when the window has no strip or the pane stops short of it, as
/// one beside a docked sidebar can.
///
/// The strip is the side safe area iOS keeps on that edge. This depends on
/// the view padding, not on the keyboard or the display features, so a page
/// can read it in its build.
SystemBarEdge? systemBarStripEdgeOf(BuildContext context) {
  final edge = FoldableScope.systemBarEdgeOf(context);
  if (edge == null) return null;
  final padding = MediaQuery.viewPaddingOf(context);
  final width = edge == SystemBarEdge.left ? padding.left : padding.right;
  return width > 0 ? edge : null;
}

// Where iOS puts its own bars in the strip, measured on the iPhone Duo
// simulator (iOS 27.2) in Files, Health and Photos, on both displays: their
// items line up with the status bar, this far in from the strip's centre;
// the first starts where the status bar's region ends, the last ends this
// far above the window's bottom edge, and separate items keep this gap.
const double _kStripInwardOffset = 6;
const double _kStripBottomMargin = 24;

/// The gap between separate items in the strip.
const double kSystemBarStripGap = 12;

/// The room something at the bottom of the strip takes, such as the
/// sidebar's sections, which a stack from the top of it leaves free.
class SystemBarStripReserve extends InheritedWidget {
  const SystemBarStripReserve({
    super.key,
    required this.bottom,
    required super.child,
  });

  final double bottom;

  static double bottomOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<SystemBarStripReserve>()
          ?.bottom ??
      0;

  @override
  bool updateShouldNotify(SystemBarStripReserve oldWidget) =>
      bottom != oldWidget.bottom;
}

/// Stacks [children] down iPhone Duo's system bar strip, as iOS stacks its
/// own bars there: from the top, below the status bar and the camera, or
/// from the bottom, above the home indicator, when [atBottom].
///
/// A stack from the top keeps clear of the [SystemBarStripReserve] above it,
/// and scrolls when it runs into it.
///
/// Fills its parent, which should span the pane from the top of the window
/// to the bottom, and shows nothing where the pane does not reach the strip.
class SystemBarStripRail extends StatelessWidget {
  const SystemBarStripRail({
    super.key,
    required this.children,
    this.atBottom = false,
  });

  final List<Widget> children;
  final bool atBottom;

  @override
  Widget build(BuildContext context) {
    final edge = systemBarStripEdgeOf(context);
    if (edge == null || children.isEmpty) return const SizedBox.shrink();
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.viewPaddingOf(context);
    final onLeft = edge == SystemBarEdge.left;
    final width = onLeft ? padding.left : padding.right;
    // Display features are in window coordinates, and the pane reaches the
    // window's edge on the strip's side.
    final strip = onLeft
        ? Rect.fromLTWH(0, 0, width, size.height)
        : Rect.fromLTWH(size.width - width, 0, width, size.height);
    var top = 0.0;
    var bottom = _kStripBottomMargin;
    for (final feature in MediaQuery.displayFeaturesOf(context)) {
      final bounds = feature.bounds;
      if (feature.type != DisplayFeatureType.cutout ||
          !bounds.overlaps(strip)) {
        continue;
      }
      if (bounds.center.dy < size.height / 2) {
        top = math.max(top, bounds.bottom);
      } else {
        bottom = math.max(bottom, size.height - bounds.top);
      }
    }
    final column = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (index, child) in children.indexed) ...[
          if (index > 0) const SizedBox(height: kSystemBarStripGap),
          child,
        ],
      ],
    );
    // Centred on the status bar's column, a little in from the strip's.
    Widget inColumn(Widget child) => SizedBox(
      width: width,
      child: Padding(
        padding: onLeft
            ? const EdgeInsets.only(left: _kStripInwardOffset * 2)
            : const EdgeInsets.only(right: _kStripInwardOffset * 2),
        child: Center(heightFactor: 1, child: child),
      ),
    );
    if (atBottom) {
      return Padding(
        padding: EdgeInsets.only(bottom: bottom),
        child: Align(
          alignment: onLeft ? Alignment.bottomLeft : Alignment.bottomRight,
          child: inColumn(column),
        ),
      );
    }
    // A stack from the top hangs from the top: a page that the keyboard
    // shortens keeps it, and its room is the window's, not the page's.
    final room =
        size.height - top - bottom - SystemBarStripReserve.bottomOf(context);
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: Align(
        alignment: onLeft ? Alignment.topLeft : Alignment.topRight,
        child: inColumn(
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: math.max(0, room)),
            child: SingleChildScrollView(child: column),
          ),
        ),
      ),
    );
  }
}
