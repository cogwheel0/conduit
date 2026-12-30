import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Paints its child only where [test], asked once all is laid out, allows it.
class PaintedWhen extends SingleChildRenderObjectWidget {
  const PaintedWhen(this.test, {super.key, required super.child});

  final bool Function()? test;

  @override
  RenderPaintedWhen createRenderObject(BuildContext context) =>
      RenderPaintedWhen(test);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderPaintedWhen renderObject,
  ) => renderObject.test = test;
}

class RenderPaintedWhen extends RenderProxyBox {
  RenderPaintedWhen(this._test);

  bool Function()? _test;
  set test(bool Function()? value) {
    if (value == _test) return;
    _test = value;
    markNeedsPaint();
  }

  /// What the last paint did: by now something may be moved for the next one.
  bool _painted = false;

  @override
  bool paintsChild(RenderObject child) => _test == null || _painted;

  @override
  void paint(PaintingContext context, Offset offset) {
    _painted = _test?.call() ?? true;
    if (_painted) super.paint(context, offset);
  }
}

/// Whether the frame just painted shows [box]: nothing above it left it out, as
/// full transparency and a [PaintedWhen] do.
bool isPainted(RenderObject box) {
  RenderObject child = box;
  for (var node = box.parent; node != null; node = node.parent) {
    if (!node.paintsChild(child)) return false;
    child = node;
  }
  return true;
}
