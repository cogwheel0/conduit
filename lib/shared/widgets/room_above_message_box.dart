import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';
import 'adaptive_toolbar_components.dart';

/// What a card above the message box keeps inside, whatever is typed below it.
const double _kLeastRoom = 160;

/// A card's own padding and border.
const double _kCardFrame = Spacing.md * 2 + 2;

/// The least height of a whole card: the message box gives way to it.
const double kLeastCardHeight = _kLeastRoom + _kCardFrame;

/// What the chat page's top bar and the keyboard, or the [panel] that stands in
/// for it, leave to the message box and what stands over it. The composer lays
/// out from the bottom of a full-height stack, so it is never told.
double roomOverKeyboard(BuildContext context, {double panel = 0}) {
  // The page takes the keyboard and, on Android, the status bar out of what it
  // tells its body, and adds its own bar to the padding: read them from the view.
  final view = MediaQueryData.fromView(View.of(context));
  final keyboard = [
    panel,
    MediaQuery.viewInsetsOf(context).bottom,
    view.viewInsets.bottom,
  ].reduce(math.max);
  final topBar =
      view.viewPadding.top +
      conduitAdaptiveToolbarHeightOf(context) +
      Spacing.md;
  final below = keyboard > 0
      ? Spacing.sm
      : math.max(MediaQuery.viewPaddingOf(context).bottom, Spacing.md * 2);
  return MediaQuery.sizeOf(context).height - keyboard - topBar - below;
}

/// The tallest a card above the message box may be inside, over a box of one
/// row. Over a higher one it is laid out with less.
double roomAboveMessageBox(BuildContext context) => math.max(
  _kLeastRoom,
  roomOverKeyboard(context) -
      conduitScaledControlExtent(context) -
      Spacing.sm * 2 -
      Spacing.xs -
      _kCardFrame,
);
