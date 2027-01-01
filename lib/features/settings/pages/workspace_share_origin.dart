import 'dart:ui' show Offset, PlatformDispatcher, Rect;

/// Where the share sheet opens from: the middle of the screen, as iPad asks for an
/// origin.
Rect? workspaceShareOrigin() {
  final view = PlatformDispatcher.instance.views.firstOrNull;
  if (view == null) return null;
  final size = view.physicalSize / view.devicePixelRatio;
  return Rect.fromCenter(
    center: size.center(Offset.zero),
    width: 1,
    height: 1,
  );
}
