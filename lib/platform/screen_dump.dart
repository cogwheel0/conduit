import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Debug builds only: registers `ext.conduit.screenDump`, which answers
/// with what the app's view shows as the screen dump
/// `tool/screen_check.dart` judges (its header describes the shape).
/// `dart tool/screen_check.dart flutter-dump <vm-service-url> <path>`
/// calls it and writes the answer to `<path>`; the app writes nothing.
///
/// [brightness] is the app's own choice of light or dark, null while it
/// follows the device.
void installScreenDump({Brightness? Function()? brightness}) {
  if (!kDebugMode) return;
  developer.registerExtension('ext.conduit.screenDump', (_, _) async {
    final handle = SemanticsBinding.instance.ensureSemantics();
    try {
      WidgetsBinding.instance.scheduleFrame();
      // No frame comes while the screen is off.
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(seconds: 5),
      );
      return developer.ServiceExtensionResponse.result(
        jsonEncode(buildScreenDump(brightness: brightness?.call())),
      );
    } on TimeoutException {
      return developer.ServiceExtensionResponse.error(
        developer.ServiceExtensionResponse.extensionError,
        'no frame was drawn in 5 seconds; is the screen on?',
      );
    } finally {
      handle.dispose();
    }
  });
}

/// Widgets that are a screen's bars, by name: the app's and the platform
/// libraries', which this file may not import.
const _bars = {
  'AppBar',
  'BottomAppBar',
  'BottomNavigationBar',
  'NavigationBar',
  'CupertinoNavigationBar',
  'CupertinoTabBar',
  'ConduitAdaptiveCupertinoNavigationBar',
  'FloatingAppBar',
  'AdaptiveFloatingTabBar',
  'AdaptiveBottomToolbar',
  'NoteBottomToolbar',
};

/// The dump of the first view's element, render and semantics trees as
/// they were last laid out and painted. Semantics must be on for controls
/// to be found.
Map<String, Object?> buildScreenDump({Brightness? brightness}) {
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final dpr = view.devicePixelRatio;
  final size = view.physicalSize / dpr;
  final padding = view.padding;
  final keyboard = view.viewInsets.bottom / dpr;
  final dark =
      (brightness ??
          WidgetsBinding.instance.platformDispatcher.platformBrightness) ==
      Brightness.dark;
  final walk = _Walk(dark: dark);
  final root = WidgetsBinding.instance.rootElement;
  if (root != null) walk.element(root, const _At());
  return {
    'platform': defaultTargetPlatform == TargetPlatform.android
        ? 'android'
        : 'ios',
    'source': 'flutter',
    'screen': {'w': size.width, 'h': size.height},
    'safeArea': {
      'top': padding.top / dpr,
      'left': padding.left / dpr,
      'bottom': padding.bottom / dpr,
      'right': padding.right / dpr,
    },
    'keyboard': keyboard > 0
        ? _rect(Rect.fromLTWH(0, size.height - keyboard, size.width, keyboard))
        : null,
    'scheme': dark ? 'dark' : 'light',
    'nodes': walk.nodes,
  };
}

/// Where the walk is: the nearest node written, what ancestors that clip
/// leave (in the view's space, scrollers excepted), what those inside the
/// nearest scroller leave ([fixed]: no scrolling brings the rest in), and
/// whether an ancestor hides what it holds.
class _At {
  const _At({this.parent, this.clip, this.fixed, this.hidden = false});

  final String? parent;
  final Rect? clip;
  final Rect? fixed;
  final bool hidden;
}

class _Walk {
  _Walk({required this.dark});

  final bool dark;
  final nodes = <Map<String, Object?>>[];

  /// Every fill painted so far, back to front.
  final _fills = <(Rect, Color)>[];
  final _seenSemantics = <int>{};
  final _seenRenders = <RenderObject>{};
  int _next = 0;

  String _id() => '${++_next}';

  void element(Element e, _At at) {
    var here = at;
    final widget = e.widget;
    if (widget is Visibility && !widget.visible && !here.hidden) {
      here = _At(
        parent: here.parent,
        clip: here.clip,
        fixed: here.fixed,
        hidden: true,
      );
    }
    if (_bars.contains(widget.runtimeType.toString())) {
      final box = e.renderObject;
      if (box is RenderBox && box.hasSize && box.attached) {
        here = _add(here, {'kind': 'bar', 'frame': _rect(_global(box))});
      }
    }
    if (e is RenderObjectElement && _seenRenders.add(e.renderObject)) {
      here = _render(e.renderObject, widget, here);
    }
    e.visitChildren((child) => element(child, here));
  }

  _At _render(RenderObject r, Widget widget, _At at) {
    if (r is! RenderBox || !r.attached || !r.hasSize) return at;
    final frame = _global(r);
    var clip = at.clip;
    var fixed = at.fixed;
    final parent = r.parent;
    if (parent is RenderObject && parent is! RenderAbstractViewport) {
      final local = parent.describeApproximatePaintClip(r);
      if (local != null && parent is RenderBox && parent.hasSize) {
        final g = MatrixUtils.transformRect(_toView(parent), local);
        clip = clip == null ? g : clip.intersect(g);
        fixed = fixed == null ? g : fixed.intersect(g);
      }
    }
    final hidden =
        at.hidden ||
        (parent is RenderObject && !_paints(parent, r)) ||
        (r is RenderOffstage && r.offstage) ||
        (r is RenderOpacity && r.opacity == 0) ||
        (r is RenderAnimatedOpacity && r.opacity.value == 0);
    var here = _At(
      parent: at.parent,
      clip: clip,
      fixed: r is RenderAbstractViewport ? null : fixed,
      hidden: hidden,
    );

    if (r is RenderAbstractViewport) {
      here = _add(here, {'kind': 'scroll', 'frame': _rect(frame)});
    }

    final fill = _fillOf(r, widget);
    if (fill != null && !hidden) {
      here = _add(here, {
        'kind': 'container',
        'frame': _rect(frame),
        'fill': _hex(fill.$1),
        'backdrop': _hex(_backdrop(frame.center)),
        'edge': fill.$2,
      });
      // Only the part a clip leaves is painted.
      final painted = clip == null ? frame : frame.intersect(clip);
      if (painted.width > 0 && painted.height > 0) {
        _fills.add((painted, fill.$1));
      }
    }

    final semantics = r.debugSemantics;
    if (semantics != null && _seenSemantics.add(semantics.id)) {
      final control = _control(semantics, r, here);
      if (control != null) here = _add(here, control);
    }

    if (r is RenderEditable && r.plainText.isNotEmpty) {
      // An obscured field draws its obscuring character: never its text.
      final words = r.obscureText
          ? r.obscuringCharacter * r.plainText.characters.length
          : r.plainText;
      final style = r.text?.style;
      final node = <String, Object?>{
        'kind': 'text',
        'frame': _rect(frame),
        'text': words,
        'fontSize': r.textScaler.scale(style?.fontSize ?? 14),
        'fontWeight': style?.fontWeight?.value ?? 400,
        'bg': _hex(_backdrop(frame.center)),
        // The field's own control node is what a screen reader reaches.
        'a11y': {'role': 'text', 'exposed': false},
      };
      if (style?.color case final color? when style?.foreground == null) {
        node['fg'] = _hex(color);
      }
      _add(here, node);
    }

    if (r is RenderParagraph) {
      final words = r.text.toPlainText(includeSemanticsLabels: false);
      if (words.trim().isNotEmpty) {
        final style = r.text.style;
        final node = <String, Object?>{
          'kind': 'text',
          'frame': _rect(frame),
          'text': words,
          'truncated': r.didExceedMaxLines,
          'fontSize': r.textScaler.scale(style?.fontSize ?? 14),
          'fontWeight': style?.fontWeight?.value ?? 400,
          'bg': _hex(_backdrop(frame.center)),
          'a11y': {'label': words, 'role': 'text', 'exposed': true},
        };
        if (style?.color case final color? when style?.foreground == null) {
          node['fg'] = _hex(color);
        }
        _add(here, node);
      }
    }
    return here;
  }

  Map<String, Object?>? _control(SemanticsNode s, RenderBox owner, _At at) {
    final data = s.getSemanticsData();
    final f = data.flagsCollection;
    final interactive =
        f.isButton ||
        f.isLink ||
        f.isTextField ||
        f.isSlider ||
        f.isToggled != ui.Tristate.none ||
        f.isChecked != ui.CheckedState.none ||
        data.hasAction(SemanticsAction.tap);
    if (!interactive) return null;
    final rect = MatrixUtils.transformRect(_toView(owner), s.rect);
    var whole = MatrixUtils.transformRect(
      _toView(owner),
      Offset.zero & owner.size,
    );
    if (at.fixed case final fixed?) whole = whole.intersect(fixed);
    final clipped = at.clip != null && at.clip!.intersect(rect).isEmpty;
    // A field's placeholder is read as its name while it is empty; a hint
    // on anything else, and what was typed, name nothing.
    final label = data.label.trim().isNotEmpty || !f.isTextField
        ? data.label
        : data.hint;
    return {
      'kind': 'control',
      'frame': _rect(rect),
      // A row its list cuts has only the part in view for a frame; a tap
      // lands on the whole of it once it scrolls in.
      if (whole.width - rect.width >= 1 || whole.height - rect.height >= 1)
        'hit': {'w': whole.width, 'h': whole.height},
      'enabled': f.isEnabled != ui.Tristate.isFalse,
      if (at.hidden || f.isHidden || clipped) 'hidden': true,
      'a11y': {
        'label': label,
        'role': f.isTextField
            ? 'textField'
            : f.isLink
            ? 'link'
            : 'button',
        // Whether the semantics tree holds it, which paint does not decide
        // (`Opacity.alwaysIncludeSemantics`).
        'exposed': s.attached,
      },
    };
  }

  _At _add(_At at, Map<String, Object?> node) {
    final id = _id();
    nodes.add({
      'id': id,
      'parent': at.parent,
      if (at.clip != null) 'clip': _rect(at.clip!),
      if (at.hidden) 'hidden': true,
      ...node,
    });
    return _At(
      parent: id,
      clip: at.clip,
      fixed: at.fixed,
      hidden: at.hidden,
    );
  }

  /// Whether `parent` paints `child`: an [IndexedStack] paints only the
  /// child at its index.
  bool _paints(RenderObject parent, RenderObject child) {
    if (parent is RenderIndexedStack) {
      var shown = parent.index == null ? null : parent.firstChild;
      for (var i = 0; shown != null && i < parent.index!; i++) {
        shown = parent.childAfter(shown);
      }
      return identical(shown, child);
    }
    return parent.paintsChild(child);
  }

  /// A box's own fill and whether a border or shadow outlines it.
  (Color, bool)? _fillOf(RenderObject r, Widget widget) {
    if (widget is ColoredBox) return (widget.color, false);
    if (r is RenderDecoratedBox &&
        r.position == DecorationPosition.background &&
        r.decoration is BoxDecoration) {
      final d = r.decoration as BoxDecoration;
      if (d.color case final color?) {
        return (color, d.border != null || (d.boxShadow?.isNotEmpty ?? false));
      }
    }
    if (r is RenderDecoratedBox &&
        r.position == DecorationPosition.background &&
        r.decoration is ShapeDecoration) {
      final d = r.decoration as ShapeDecoration;
      if (d.color case final color?) {
        final outlined = d.shape.dimensions != EdgeInsets.zero;
        return (color, outlined || (d.shadows?.isNotEmpty ?? false));
      }
    }
    if (r is RenderPhysicalModel) return (r.color, r.elevation > 0);
    if (r is RenderPhysicalShape) return (r.color, r.elevation > 0);
    return null;
  }

  /// The colour painted under `point` so far, the fills composited from
  /// the front-most opaque one; under them the scheme's page.
  Color _backdrop(Offset point) {
    var under = dark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
    final over = <Color>[];
    for (final (rect, color) in _fills.reversed) {
      if (!rect.contains(point) || color.a == 0) continue;
      over.add(color);
      if (color.a >= 0.99) break;
    }
    for (final color in over.reversed) {
      under = Color.alphaBlend(color, under);
    }
    return under;
  }

  /// The transform to the view's logical space: the render view's own
  /// transform adds the device pixel ratio.
  Matrix4 _toView(RenderObject r) {
    var top = r;
    while (top.parent is RenderObject && top.parent is! RenderView) {
      top = top.parent!;
    }
    return r.getTransformTo(top);
  }

  Rect _global(RenderBox r) =>
      MatrixUtils.transformRect(_toView(r), Offset.zero & r.size);
}

Map<String, double> _rect(Rect r) => {
  'x': r.left,
  'y': r.top,
  'w': r.width,
  'h': r.height,
};

String _hex(Color c) {
  String byte(double v) =>
      (v * 255).round().clamp(0, 255).toRadixString(16).padLeft(2, '0');
  return '#${byte(c.r)}${byte(c.g)}${byte(c.b)}${byte(c.a)}'.toUpperCase();
}
