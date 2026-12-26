import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';
import 'adaptive_toolbar_components.dart';

/// Scrolls [child] into view when it appears and whenever its [message]
/// changes: an error belongs to a place on its page, and the button that
/// brought it on may be a screen away from there.
class RevealOnShow extends StatefulWidget {
  const RevealOnShow({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  @override
  State<RevealOnShow> createState() => _RevealOnShowState();
}

class _RevealOnShowState extends State<RevealOnShow> {
  String? _revealed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reveal();
  }

  @override
  void didUpdateWidget(RevealOnShow oldWidget) {
    super.didUpdateWidget(oldWidget);
    _reveal();
  }

  /// Not in a form kept behind another one: once that one is shown.
  void _reveal() {
    if (_revealed == widget.message || !Visibility.of(context)) return;
    _revealed = widget.message;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) revealInScrollable(context);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Whether every field of [form] is valid; if not, the first that isn't comes
/// into view with what is said under it.
bool validateAndReveal(FormState form) {
  final failed = form.validateGranularly().firstOrNull;
  if (failed == null) return true;
  // The message is laid out with the next frame.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (failed.mounted) revealInScrollable(failed.context);
  });
  return false;
}

/// Scrolls the list around [context] just far enough to show all of it, clear
/// of the bar a page on iOS scrolls under and of the home indicator, where the
/// list reaches them. Moves nothing that shows.
void revealInScrollable(BuildContext context) {
  final position = Scrollable.maybeOf(context)?.position;
  final box = context.findRenderObject();
  final viewport = RenderAbstractViewport.maybeOf(box);
  if (position == null || box == null || viewport == null) return;
  final insets = MediaQuery.viewPaddingOf(context);
  final bar = context.usesCupertinoChrome
      ? insets.top + conduitAdaptiveToolbarHeightOf(context)
      : 0.0;
  final list = MatrixUtils.transformRect(
    viewport.getTransformTo(null),
    viewport.paintBounds,
  );
  final screenEnd = MediaQuery.sizeOf(context).height - insets.bottom;
  final above = math.max(0, bar - list.top) + Spacing.sm;
  final below = math.max(0, list.bottom - screenEnd) + Spacing.sm;
  final atTop = viewport.getOffsetToReveal(box, 0).offset - above;
  final atBottom = viewport.getOffsetToReveal(box, 1).offset + below;
  final target = math
      .min(math.max(position.pixels, atBottom), atTop)
      .clamp(position.minScrollExtent, position.maxScrollExtent);
  if ((target - position.pixels).abs() < 1) return;
  final duration = context.motionDuration(AnimationDuration.medium);
  if (duration == Duration.zero) return position.jumpTo(target);
  position.animateTo(target, duration: duration, curve: Curves.easeOutCubic);
}
