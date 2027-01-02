import 'dart:async';

import 'package:cupertino_native_better/cupertino_native_better.dart'
    show PlatformVersion;
import 'package:flutter/rendering.dart' show RenderUiKitView;
import 'package:material_ui/material_ui.dart';

import 'adaptive_glass_controls.dart';
import 'platform_ui_capabilities.dart';

/// What an iPhone notice stands on: glass from iOS 26, [color] before.
class NoticePane extends StatelessWidget {
  const NoticePane({super.key, required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final glass = PlatformUiCapabilities.usesNativeIOS26;
    final pane = DecoratedBox(
      decoration: BoxDecoration(
        color: glass ? null : color,
        borderRadius: BorderRadius.circular(14),
        boxShadow: const [
          BoxShadow(
            color: Color(0x26000000),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          if (glass)
            Positioned.fill(
              child: AdaptiveGlassBackdrop(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          child,
        ],
      ),
    );
    final comes = glass && PlatformVersion.shouldUseNativeControls;
    return comes ? ShownWithNativeView(child: pane) : pane;
  }
}

/// Draws [child] from the frame the native view in it is there: UIKit makes one
/// some frames after Flutter asks for it. Until then touches go to what is behind it,
/// while a screen reader has it at once.
class ShownWithNativeView extends StatefulWidget {
  const ShownWithNativeView({super.key, required this.child});

  /// When [child] is drawn anyway: no view comes while a dialog hides it, say.
  static const atLatest = Duration(milliseconds: 200);

  final Widget child;

  @override
  State<ShownWithNativeView> createState() => _ShownWithNativeViewState();
}

class _ShownWithNativeViewState extends State<ShownWithNativeView> {
  late final Timer _timer;
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(ShownWithNativeView.atLatest, _show);
    _lookAfterFrame();
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  void _lookAfterFrame() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted || _shown) return;
    if (_hasView(context.findRenderObject())) {
      _show();
    } else {
      _lookAfterFrame();
    }
  });

  static bool _hasView(RenderObject? object) {
    if (object is RenderUiKitView) return true;
    var found = false;
    object?.visitChildren((child) => found = found || _hasView(child));
    return found;
  }

  void _show() {
    if (_shown) return;
    _timer.cancel();
    setState(() => _shown = true);
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: !_shown,
    child: Opacity(
      opacity: _shown ? 1 : 0,
      alwaysIncludeSemantics: true,
      child: widget.child,
    ),
  );
}
