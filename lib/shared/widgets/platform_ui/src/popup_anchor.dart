import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

Offset? _lastTouch;
GestureBinding? _routedBinding;

void _noteTouch(PointerEvent event) {
  if (event is PointerDownEvent) _lastTouch = event.position;
}

bool _forgetTouch(KeyEvent event) {
  if (event is KeyDownEvent) _lastTouch = null;
  return false;
}

/// Notes where each touch lands, for [popupAnchorOf], and forgets it at a
/// key press, after which a popup was opened from the keyboard. Safe to call
/// again.
///
/// The touch is not timed out: a native menu opened by a touch reports its
/// choice to Flutter with no touch of its own, however long the person took.
void trackPopupAnchorTouches() {
  final binding = GestureBinding.instance;
  if (!identical(_routedBinding, binding)) {
    binding.pointerRouter.addGlobalRoute(_noteTouch);
    _routedBinding = binding;
  }
  // Added again each time, so it is there exactly once even after the
  // keyboard's handlers were reset.
  HardwareKeyboard.instance
    ..removeHandler(_forgetTouch)
    ..addHandler(_forgetTouch);
}

/// The anchor point for a dialog or sheet opened from [context], in window
/// coordinates: where the touch that opened it landed, when it landed on the
/// widget of [context], else the middle of that widget.
///
/// Flutter's popup routes open in the part of a window a fold splits that is
/// nearest this point, so on a device half open like a book a popup opens on
/// the side the person acted in, also when a whole page's context is passed,
/// as a menu's callbacks do. A popup opened from the keyboard anchors at the
/// middle. Without a fold it changes nothing.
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
