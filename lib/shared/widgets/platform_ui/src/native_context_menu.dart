import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../../core/services/haptic_service.dart';
import '../../../../core/services/ios_native_dropdown_bridge.dart';
import 'adaptive_layout.dart';

/// The unobscured part of a viewport containing floating controls.
class NativeContextMenuViewport extends InheritedWidget {
  const NativeContextMenuViewport({
    super.key,
    required this.padding,
    this.bottomOverlay,
    required super.child,
  });

  final EdgeInsets padding;
  final GlobalKey? bottomOverlay;

  /// Global logical bounds after padding and bottom-overlay clipping; null if unmeasurable.
  static Rect? boundsOf(BuildContext context) {
    final element = context
        .getElementForInheritedWidgetOfExactType<NativeContextMenuViewport>();
    final box = element?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final scope = element!.widget as NativeContextMenuViewport;
    final bounds = scope.padding.deflateRect(
      box.localToGlobal(Offset.zero) & box.size,
    );
    final overlay = scope.bottomOverlay?.currentContext?.findRenderObject();
    if (overlay is RenderBox && overlay.hasSize && overlay.size.height > 0) {
      return Rect.fromLTRB(
        bounds.left,
        bounds.top,
        bounds.right,
        math.min(bounds.bottom, overlay.localToGlobal(Offset.zero).dy),
      );
    }
    return bounds;
  }

  @override
  bool updateShouldNotify(NativeContextMenuViewport oldWidget) =>
      padding != oldWidget.padding || bottomOverlay != oldWidget.bottomOverlay;
}

/// Shows UIKit's floating menu without rebuilding or relaying out the child.
/// Flutter's gesture arena continues to own normal taps and scrolling.
class NativeContextMenu extends StatefulWidget {
  const NativeContextMenu({
    super.key,
    required this.actions,
    required this.child,
    required this.fallbackBuilder,
  });

  final List<AdaptiveContextMenuAction> actions;
  final Widget child;
  final WidgetBuilder fallbackBuilder;

  @override
  State<NativeContextMenu> createState() => _NativeContextMenuState();
}

class _NativeContextMenuState extends State<NativeContextMenu> {
  static int _nextRequestId = 0;
  final _bridge = IosNativeDropdownBridge.instance;
  final _boundaryKey = GlobalKey();
  late final Future<bool> _ready;
  int? _requestId;
  _Focus? _focus;
  bool _fallback = false;

  @override
  void initState() {
    super.initState();
    _ready = _bridge.initializeContextMenu();
    unawaited(
      _ready.then((ready) {
        if (!ready && mounted) setState(() => _fallback = true);
      }),
    );
  }

  @override
  void dispose() {
    _focus?.drop();
    final requestId = _requestId;
    if (requestId != null) {
      unawaited(_bridge.cancelContextMenu(requestId));
    }
    super.dispose();
  }

  /// Replaces the current request and activates the fallback on capture or presentation errors.
  Future<void> _show() async {
    _focus?.drop();
    final previous = _requestId;
    if (previous != null) unawaited(_bridge.cancelContextMenu(previous));
    final requestId = _requestId = ++_nextRequestId;
    try {
      await _captureAndShow(requestId);
    } catch (_) {
      if (!mounted) return;
      setState(() => _fallback = true);
    } finally {
      if (mounted && _requestId == requestId) {
        _requestId = null;
      }
    }
  }

  /// Captures visible painted pixels without relayout, ignoring stale requests.
  /// The captured image and focus overlay are released on every completion path.
  Future<void> _captureAndShow(int requestId) async {
    final actions = List.of(widget.actions);
    final ready = await _ready;
    if (!mounted || !ready || _requestId != requestId) {
      return;
    }
    unawaited(ConduitHaptics.heavyImpact());
    // Capture the latest paint with the same child and constraints.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _requestId != requestId) return;
    final boundary = _boundaryKey.currentContext?.findRenderObject();
    if (boundary is! _PreviewBoundary || !boundary.hasSize) {
      throw StateError('Preview boundary is unavailable');
    }
    final bounds = boundary.localToGlobal(Offset.zero) & boundary.size;
    var rect = bounds;
    final viewport = RenderAbstractViewport.maybeOf(boundary);
    if (viewport case final RenderBox box) {
      rect = rect.intersect(box.localToGlobal(Offset.zero) & box.size);
    }
    if (NativeContextMenuViewport.boundsOf(context) case final visibleBounds?) {
      rect = rect.intersect(visibleBounds);
    }
    rect = rect.intersect(Offset.zero & MediaQuery.sizeOf(context));
    if (rect.isEmpty) {
      throw StateError('Preview capture rectangle is empty');
    }
    // UIKit needs a visible preview to anchor its menu. Capture only the
    // visible pixels; never rebuild the bubble under different constraints.
    final image = await boundary.capture(
      rect.shift(-bounds.topLeft),
      pixelRatio: math.min(View.of(context).devicePixelRatio, 3),
    );
    _Focus? focus;
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (!mounted || _requestId != requestId) return;
      if (bytes == null) {
        throw StateError('Preview capture returned no bytes');
      }
      final overlay = Overlay.of(context, rootOverlay: true);
      final box = overlay.context.findRenderObject()! as RenderBox;
      final previewRect = Rect.fromPoints(
        box.globalToLocal(rect.topLeft),
        box.globalToLocal(rect.bottomRight),
      );
      // Match context-menu focus without rebuilding the selected message.
      // Only its visible pixels stay bright above the dimmed background.
      final shownFocus = focus = _focus = _Focus(
        image: image,
        rect: previewRect,
        onDismiss: () {
          if (_requestId != requestId) return;
          _requestId = null;
          _focus?.drop();
          unawaited(_bridge.cancelContextMenu(requestId));
        },
      );
      overlay.insert(focus.entry);
      // UIKit snapshots the host view when presenting its menu. Paint the
      // focus treatment first so that snapshot includes it.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _requestId != requestId) return;
      final answer = _bridge.showContextMenu(
        requestId: requestId,
        sourceRect: rect,
        previewPng: bytes.buffer.asUint8List(
          bytes.offsetInBytes,
          bytes.lengthInBytes,
        ),
        options: [
          for (var i = 0; i < actions.length; i++)
            IosNativeDropdownOption(
              id: '$i',
              label: actions[i].title,
              sfSymbol: actions[i].iosSymbol,
              enabled: !actions[i].isDisabled,
              destructive: actions[i].isDestructive,
            ),
        ],
      );
      // Asked after the menu itself: none is known before.
      unawaited(
        _bridge.contextMenuCloses(requestId, gone: false).then((closes) {
          if (closes) shownFocus.fade();
        }),
      );
      final selected = await answer;
      shownFocus.fade();
      if (!mounted || _requestId != requestId) return;
      final index = int.tryParse(selected ?? '');
      if (index != null &&
          index >= 0 &&
          index < actions.length &&
          !actions[index].isDisabled) {
        if (actions[index].inPlace) shownFocus.hidePicture();
        actions[index].onPressed();
        if (actions[index].takeKeyboard case final takeKeyboard?) {
          await _bridge.contextMenuCloses(requestId, gone: true);
          // Also where the field has taken the place of this menu.
          if (_requestId == requestId) takeKeyboard();
        }
      }
    } finally {
      focus == null ? image.dispose() : focus.fade();
    }
  }

  @override
  Widget build(BuildContext context) => _fallback
      ? widget.fallbackBuilder(context)
      : Semantics(
          container: true,
          customSemanticsActions: {
            for (final action in widget.actions)
              if (!action.isDisabled)
                CustomSemanticsAction(label: action.title): action.press,
          },
          child: GestureDetector(
            onLongPress: () => unawaited(_show()),
            child: _Preview(key: _boundaryKey, child: widget.child),
          ),
        );
}

/// The dimmed page with the selected message bright on it. It outlives the message
/// while it fades, and lets touches through then.
class _Focus {
  _Focus({
    required ui.Image image,
    required Rect rect,
    required VoidCallback onDismiss,
  }) {
    entry = OverlayEntry(
      builder: (_) => _FocusLayer(
        image: image,
        rect: rect,
        onDismiss: onDismiss,
        fading: _fading,
        picture: _picture,
        onFaded: _remove,
      ),
    );
  }

  late final OverlayEntry entry;
  final _fading = ValueNotifier(false);
  final _picture = ValueNotifier(true);
  bool _removed = false;

  /// Goes with the menu.
  void fade() => _fading.value = true;

  /// The page is dimmed without it from the next frame.
  void hidePicture() => _picture.value = false;

  /// Goes at once, unless it is fading already.
  void drop() {
    if (!_fading.value) _remove();
  }

  void _remove() {
    if (_removed) return;
    _removed = true;
    entry.remove();
    entry.dispose();
  }
}

class _FocusLayer extends StatefulWidget {
  const _FocusLayer({
    required this.image,
    required this.rect,
    required this.onDismiss,
    required this.fading,
    required this.picture,
    required this.onFaded,
  });

  /// Disposed with the layer.
  final ui.Image image;
  final Rect rect;
  final VoidCallback onDismiss;
  final ValueNotifier<bool> fading;
  final ValueNotifier<bool> picture;
  final VoidCallback onFaded;

  @override
  State<_FocusLayer> createState() => _FocusLayerState();
}

class _FocusLayerState extends State<_FocusLayer>
    with SingleTickerProviderStateMixin {
  late final _shown = AnimationController(vsync: this, value: 1);

  @override
  void initState() {
    super.initState();
    widget.fading.addListener(_onFading);
    if (widget.fading.value) _fade();
  }

  @override
  void dispose() {
    widget.fading.removeListener(_onFading);
    _shown.dispose();
    widget.image.dispose();
    super.dispose();
  }

  void _onFading() => setState(_fade);

  /// About as long as UIKit's menu is seen to go.
  void _fade() => unawaited(
    _shown
        .animateBack(
          0,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        )
        .then((_) => widget.onFaded()),
  );

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: widget.fading.value,
    child: FadeTransition(
      opacity: _shown,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: ModalBarrier(
              color: const Color(0x33000000),
              onDismiss: widget.onDismiss,
            ),
          ),
          Positioned.fromRect(
            rect: widget.rect,
            child: ValueListenableBuilder(
              valueListenable: widget.picture,
              builder: (_, shown, _) => shown
                  ? IgnorePointer(
                      child: RawImage(image: widget.image, fit: BoxFit.fill),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Preview extends SingleChildRenderObjectWidget {
  const _Preview({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _PreviewBoundary();
}

class _PreviewBoundary extends RenderRepaintBoundary {
  /// Captures boundary-local bounds after painting; the caller owns image disposal.
  Future<ui.Image> capture(Rect bounds, {required double pixelRatio}) {
    assert(!debugNeedsPaint);
    final currentLayer = layer;
    if (currentLayer is! OffsetLayer) {
      throw StateError('The message has not been painted');
    }
    return currentLayer.toImage(bounds, pixelRatio: pixelRatio);
  }
}
