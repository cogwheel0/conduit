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
  @override
  void initState() {
    super.initState();
    _revealSoon();
  }

  @override
  void didUpdateWidget(RevealOnShow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message != widget.message) _revealSoon();
  }

  void _revealSoon() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) revealInScrollable(context);
  });

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Scrolls the list around [context] just far enough to show all of it,
/// clear of the bar a page on iOS scrolls under. Moves nothing that shows.
void revealInScrollable(BuildContext context) {
  final position = Scrollable.maybeOf(context)?.position;
  final box = context.findRenderObject();
  final viewport = RenderAbstractViewport.maybeOf(box);
  if (position == null || box == null || viewport == null) return;
  final bar = context.usesCupertinoChrome
      ? MediaQuery.viewPaddingOf(context).top +
            conduitAdaptiveToolbarHeightOf(context)
      : 0.0;
  final atTop = viewport.getOffsetToReveal(box, 0).offset - bar - Spacing.sm;
  final atBottom = viewport.getOffsetToReveal(box, 1).offset + Spacing.sm;
  final target = math
      .min(math.max(position.pixels, atBottom), atTop)
      .clamp(position.minScrollExtent, position.maxScrollExtent);
  if ((target - position.pixels).abs() < 1) return;
  final duration = context.motionDuration(AnimationDuration.medium);
  if (duration == Duration.zero) return position.jumpTo(target);
  position.animateTo(target, duration: duration, curve: Curves.easeOutCubic);
}
