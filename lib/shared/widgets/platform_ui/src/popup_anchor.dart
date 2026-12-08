import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

Offset? _lastTouch;
bool _tracking = false;

/// Notes where each touch lands, for [popupAnchorOf]. Safe to call again.
void trackPopupAnchorTouches() {
  if (_tracking) return;
  _tracking = true;
  GestureBinding.instance.pointerRouter.addGlobalRoute((event) {
    if (event is PointerDownEvent) _lastTouch = event.position;
  });
}

/// The anchor point for a dialog or sheet opened from [context], in window
/// coordinates: where the touch that opened it landed, when it landed on the
/// widget of [context], else the middle of that widget.
///
/// Flutter's popup routes open in the part of a window a fold splits that is
/// nearest this point, so on a device half open like a book a popup opens on
/// the side the person acted in, also when a whole page's context is passed,
/// as a menu's callbacks do. Without a fold it changes nothing.
Offset? popupAnchorOf(BuildContext context) {
  if (!context.mounted) return null;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  final bounds = MatrixUtils.transformRect(
    box.getTransformTo(null),
    Offset.zero & box.size,
  );
  final touch = _lastTouch;
  if (touch != null && bounds.contains(touch)) return touch;
  return bounds.center;
}
