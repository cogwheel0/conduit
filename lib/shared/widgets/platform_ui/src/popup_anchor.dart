import 'package:flutter/widgets.dart';

/// The anchor point for a dialog or sheet opened from [context]: the middle
/// of the widget that opened it, in window coordinates.
///
/// Flutter's popup routes open in the part of a window a fold splits that is
/// nearest this point, so on a device half open like a book a popup opens on
/// the side the person acted in. Without a fold it changes nothing.
Offset? popupAnchorOf(BuildContext context) {
  if (!context.mounted) return null;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  return box.localToGlobal(box.size.center(Offset.zero));
}
