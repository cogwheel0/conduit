import 'dart:math' as math;

import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

/// What the message box leaves free below itself where it keeps clear of the
/// system by its own means (Android): the open keyboard, else the system's
/// bar. Never less than its small margin.
double composerSystemInset(BuildContext context) {
  final keyboard = MediaQuery.viewInsetsOf(context).bottom;
  if (keyboard > 0) return keyboard + Spacing.sm;
  final view = View.of(context);
  return math.max(view.viewPadding.bottom / view.devicePixelRatio, Spacing.sm);
}

/// Places a notice shown instead of the message box where that would be: clear
/// of the system's bar or the keyboard, and of a notch in landscape.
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
      child: child,
    );
  }
}
