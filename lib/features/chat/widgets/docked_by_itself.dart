import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// How tall what docks at the message field by itself is, by the last layout.
class DockedHeights {
  DockedHeights({this.onChanged});

  /// Told after a layout that changed one: what they stand in can be as tall as
  /// before.
  final VoidCallback? onChanged;

  final Map<Object, double> _of = {};
  bool _tells = false;

  void _set(Object of, double? height) {
    if (_of[of] == height) return;
    height == null ? _of.remove(of) : _of[of] = height;
    if (_tells) return;
    _tells = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _tells = false;
      onChanged?.call();
    });
  }

  double get total => _of.values.fold(0, (sum, height) => sum + height);
}

/// Gives every [DockedByItself] under it the [heights] to say its own in.
class DockedHeightsScope extends InheritedWidget {
  const DockedHeightsScope({
    required this.heights,
    required super.child,
    super.key,
  });

  final DockedHeights heights;

  @override
  bool updateShouldNotify(DockedHeightsScope oldWidget) =>
      !identical(heights, oldWidget.heights);
}

/// Around what comes and goes over the message field beside what is typed there: a
/// card with a question, the queue, a list of tasks, Read Aloud. It lies over the
/// page, which the field alone moves.
class DockedByItself extends SingleChildRenderObjectWidget {
  const DockedByItself({required super.child, super.key});

  static DockedHeights? _heightsOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<DockedHeightsScope>()
      ?.heights;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDockedByItself(_heightsOf(context));

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderDockedByItself).heights = _heightsOf(context);
}

class _RenderDockedByItself extends RenderProxyBox {
  _RenderDockedByItself(this._heights);

  DockedHeights? _heights;
  set heights(DockedHeights? value) {
    if (identical(value, _heights)) return;
    _heights?._set(this, null);
    _heights = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    _heights?._set(this, size.height);
  }

  @override
  void detach() {
    _heights?._set(this, null);
    super.detach();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    markNeedsLayout();
  }
}
