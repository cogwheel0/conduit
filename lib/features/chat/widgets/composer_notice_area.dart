import 'dart:math' as math;

import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show conduitAdaptiveToolbarHeightOf;
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

import 'context_attachment_widget.dart';

/// What the message box leaves free below itself where it keeps clear of the
/// system by its own means (Android): the open keyboard, else the system's
/// bar. Never less than its small margin.
double composerSystemInset(BuildContext context) {
  final keyboard = MediaQuery.viewInsetsOf(context).bottom;
  if (keyboard > 0) return keyboard + Spacing.sm;
  final view = View.of(context);
  return math.max(view.viewPadding.bottom / view.devicePixelRatio, Spacing.sm);
}

/// The height between the page's bar and what [composerSystemInset] or the page's
/// safe area keeps free, for what stands instead of the message box.
double _roomForNotice(BuildContext context) {
  // A scaffold that resizes for the keyboard takes it out of its body's
  // insets, but not out of the screen's height: read it from the view.
  final keyboard = math.max(
    MediaQuery.viewInsetsOf(context).bottom,
    MediaQueryData.fromView(View.of(context)).viewInsets.bottom,
  );
  final below = PlatformUiCapabilities.isAndroid
      ? composerSystemInset(context)
      : math.max(
              keyboard,
              MediaQueryData.fromView(View.of(context)).viewPadding.bottom,
            ) +
            Spacing.sm;
  final above =
      MediaQueryData.fromView(View.of(context)).viewPadding.top +
      conduitAdaptiveToolbarHeightOf(context) +
      // What the page leaves over the message box.
      Spacing.xl;
  return math.max(96, MediaQuery.sizeOf(context).height - above - below);
}

/// Places a notice shown instead of the message box where that would be: clear
/// of the system's bar or the keyboard, and of a notch in landscape. One higher
/// than the page has room for scrolls.
class ComposerNoticeArea extends StatelessWidget {
  const ComposerNoticeArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final sides = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.only(
        left: sides.left,
        right: sides.right,
        // Elsewhere the page's safe area does this for whatever is here.
        bottom: PlatformUiCapabilities.isAndroid
            ? composerSystemInset(context)
            : 0,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: _roomForNotice(context)),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [const ComposerAttachments(), child],
          ),
        ),
      ),
    );
  }
}
