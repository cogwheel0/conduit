import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';
import 'adaptive_toolbar_components.dart';

/// The tallest a card above the message box may be inside: the room between the chat page's top bar
/// and its message box, above the keyboard when it is up. The composer lays
/// out from the bottom of a full-height stack, so the card is never told
/// that room and works it out from what the page and the message box
/// measure themselves by.
double roomAboveMessageBox(BuildContext context) {
  // A scaffold that resizes for the keyboard takes it out of its body's
  // insets, but not out of the screen's height: read it from the view.
  final keyboard = math.max(
    MediaQuery.viewInsetsOf(context).bottom,
    MediaQueryData.fromView(View.of(context)).viewInsets.bottom,
  );
  final topBar =
      MediaQuery.paddingOf(context).top +
      conduitAdaptiveToolbarHeightOf(context) +
      Spacing.md;
  final messageBox =
      conduitScaledControlExtent(context) +
      Spacing.sm * 2 +
      Spacing.xs +
      (keyboard > 0
          ? Spacing.sm
          : math.max(MediaQuery.viewPaddingOf(context).bottom, Spacing.md * 2));
  // The card's own padding and border.
  const card = Spacing.md * 2 + 2;
  return math.max(
    160.0,
    MediaQuery.sizeOf(context).height - keyboard - topBar - messageBox - card,
  );
}
