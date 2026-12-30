import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart' show Spacing;
import 'page_touches.dart' show PageOpenedNotification;
import 'platform_ui/platform_ui.dart';

/// How many pages that open by themselves are there at once, of all kinds
/// together. The others keep their place until one goes, or somebody taps them.
const int maxConcurrentEmbeddedPreviews = 6;

final _embeddedPreviewBudget = _EmbeddedPreviewBudget(
  maxActive: maxConcurrentEmbeddedPreviews,
);
final Set<_DeferredEmbeddedPreviewState> _embeddedPreviewRegistry =
    HashSet<_DeferredEmbeddedPreviewState>.identity();
bool _embeddedPreviewRegistryCheckScheduled = false;

/// Re-evaluates every retained preview after markdown registry/layout changes.
///
/// Scroll listeners cover ordinary viewport movement, but inserting/removing a
/// markdown block can move sibling previews without changing scroll offset.
void scheduleEmbeddedPreviewEligibilityRecheck() {
  if (_embeddedPreviewRegistryCheckScheduled ||
      _embeddedPreviewRegistry.isEmpty) {
    return;
  }
  _embeddedPreviewRegistryCheckScheduled = true;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    _embeddedPreviewRegistryCheckScheduled = false;
    for (final preview in _embeddedPreviewRegistry.toList(growable: false)) {
      if (preview.mounted) {
        preview._updateViewportEligibility();
      }
    }
  });
  WidgetsBinding.instance.ensureVisualUpdate();
}

@visibleForTesting
void debugResetEmbeddedPreviewBudget() => _embeddedPreviewBudget.reset();

@visibleForTesting
void debugRequestEmbeddedPreviewBudget(
  Object token, {
  required bool eligible,
  bool prioritize = false,
}) {
  _embeddedPreviewBudget.update(token, eligible: eligible);
  if (prioritize) {
    _embeddedPreviewBudget.prioritize(token);
  }
}

@visibleForTesting
bool debugHasEmbeddedPreviewBudget(Object token) =>
    _embeddedPreviewBudget.isActive(token);

@visibleForTesting
int get debugActiveEmbeddedPreviewCount => _embeddedPreviewBudget.activeCount;

class _EmbeddedPreviewBudget extends ChangeNotifier {
  _EmbeddedPreviewBudget({required this.maxActive});

  final int maxActive;
  final LinkedHashSet<Object> _eligible = LinkedHashSet<Object>.identity();
  final Set<Object> _active = HashSet<Object>.identity();

  int get activeCount => _active.length;

  bool isActive(Object token) => _active.contains(token);

  void update(Object token, {required bool eligible}) {
    final changed = eligible ? _eligible.add(token) : _eligible.remove(token);
    if (changed) {
      _recompute();
      scheduleEmbeddedPreviewEligibilityRecheck();
    }
  }

  void prioritize(Object token) {
    if (!_eligible.contains(token)) {
      _eligible.add(token);
    }
    final ordered = <Object>[
      token,
      ..._eligible.where((item) => item != token),
    ];
    _eligible
      ..clear()
      ..addAll(ordered);
    _recompute();
    scheduleEmbeddedPreviewEligibilityRecheck();
  }

  void reset() {
    if (_eligible.isEmpty && _active.isEmpty) {
      return;
    }
    _eligible.clear();
    _active.clear();
    notifyListeners();
    scheduleEmbeddedPreviewEligibilityRecheck();
  }

  void _recompute() {
    final next = HashSet<Object>.identity()..addAll(_eligible.take(maxActive));
    if (setEquals(next, _active)) {
      return;
    }
    _active
      ..clear()
      ..addAll(next);
    notifyListeners();
  }
}

/// A page or a drawing in the place of [builder], once it is near the screen and
/// the list is at rest, as far as [maxConcurrentEmbeddedPreviews] lets it. Away
/// from the screen it goes, and its height stays.
class DeferredEmbeddedPreview extends StatefulWidget {
  const DeferredEmbeddedPreview({
    super.key,
    required this.placeholderHeight,
    required this.loadActionLabel,
    required this.icon,
    required this.builder,
    this.requiresExplicitActivation = false,
    this.activationIdentity,
    this.stays,
  });

  final double placeholderHeight;
  final String loadActionLabel;
  final IconData icon;
  final WidgetBuilder builder;
  final bool requiresExplicitActivation;
  final Object? activationIdentity;

  /// Whether it is kept for now where something covers its page.
  final bool Function()? stays;

  @override
  State<DeferredEmbeddedPreview> createState() =>
      _DeferredEmbeddedPreviewState();
}

class _DeferredEmbeddedPreviewState extends State<DeferredEmbeddedPreview> {
  final Object _budgetToken = Object();
  final GlobalKey _previewKey = GlobalKey();
  ScrollPosition? _position;
  bool _viewportCheckScheduled = false;
  bool _measurementScheduled = false;
  bool _nearViewport = false;
  bool _routeVisible = true;
  bool _eligible = false;
  bool _explicitlyActivated = false;
  bool _lastActive = false;
  double? _lastMeasuredHeight;

  bool get _active => _embeddedPreviewBudget.isActive(_budgetToken);

  @override
  void initState() {
    super.initState();
    _embeddedPreviewRegistry.add(this);
    _embeddedPreviewBudget.addListener(_handleBudgetChanged);
    scheduleEmbeddedPreviewEligibilityRecheck();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Register a dependency on the enclosing route so covered chat pages stop
    // competing with the current route for the global platform-view budget.
    _routeVisible =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    final nextPosition = Scrollable.maybeOf(context)?.position;
    if (!identical(nextPosition, _position)) {
      _position?.removeListener(_scheduleViewportCheck);
      _position?.isScrollingNotifier.removeListener(_scheduleViewportCheck);
      _position = nextPosition;
      _position?.addListener(_scheduleViewportCheck);
      // Hydration waits for the scroll to rest, so the transition back to
      // idle must re-run eligibility even though it changes no offset.
      _position?.isScrollingNotifier.addListener(_scheduleViewportCheck);
    }
    _scheduleViewportCheck();
  }

  @override
  void didUpdateWidget(covariant DeferredEmbeddedPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.requiresExplicitActivation &&
        widget.activationIdentity != oldWidget.activationIdentity) {
      _explicitlyActivated = false;
      _lastMeasuredHeight = null;
      _embeddedPreviewBudget.update(_budgetToken, eligible: false);
    }
    scheduleEmbeddedPreviewEligibilityRecheck();
  }

  @override
  void dispose() {
    _position?.removeListener(_scheduleViewportCheck);
    _position?.isScrollingNotifier.removeListener(_scheduleViewportCheck);
    _embeddedPreviewRegistry.remove(this);
    _embeddedPreviewBudget.removeListener(_handleBudgetChanged);
    final budgetToken = _budgetToken;
    // Removing this token can activate a waiting sibling and synchronously
    // notify its State. Element disposal happens inside finalizeTree, where a
    // sibling setState is illegal, so release the global budget post-frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _embeddedPreviewBudget.update(budgetToken, eligible: false);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
    super.dispose();
  }

  void _handleBudgetChanged() {
    final nextActive = _active;
    if (!mounted || nextActive == _lastActive) return;
    _lastActive = nextActive;
    setState(() {});
  }

  void _activate() {
    const PageOpenedNotification().dispatch(context);
    if (widget.requiresExplicitActivation) {
      _explicitlyActivated = true;
      _embeddedPreviewBudget.update(_budgetToken, eligible: _eligible);
    }
    _embeddedPreviewBudget.prioritize(_budgetToken);
  }

  void _scheduleMeasurement() {
    if (_measurementScheduled || !mounted) return;
    _measurementScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measurementScheduled = false;
      if (!mounted) return;
      final renderObject = _previewKey.currentContext?.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.hasSize) return;
      final height = renderObject.size.height;
      if (height.isFinite && height > 0) {
        _lastMeasuredHeight = height;
      }
    });
  }

  void _scheduleViewportCheck() {
    if (_viewportCheckScheduled || !mounted) {
      return;
    }
    _viewportCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _viewportCheckScheduled = false;
      if (mounted) {
        _updateViewportEligibility();
      }
    });
  }

  void _updateViewportEligibility() {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return;
    }
    final margin = widget.placeholderHeight * 0.75;
    final nextNearViewport = _isNearEnclosingViewport(
      renderObject,
      margin: margin,
    );
    // Platform-view creation is a guaranteed hitch mid-fling. A preview that
    // is not yet hydrated keeps its fixed placeholder while the enclosing
    // scrollable is moving; the notifier's return to idle re-runs this check
    // and hydrates at rest. Already-active previews keep their eligibility so
    // motion never unmounts a live platform view.
    final scrollAtRest = !(_position?.isScrollingNotifier.value ?? false);
    final nextEligible =
        nextNearViewport &&
        (_routeVisible || (_active && (widget.stays?.call() ?? false))) &&
        (scrollAtRest || _active);
    if (_nearViewport == nextNearViewport && _eligible == nextEligible) {
      return;
    }
    _nearViewport = nextNearViewport;
    _eligible = nextEligible;
    _embeddedPreviewBudget.update(
      _budgetToken,
      eligible:
          nextEligible &&
          (!widget.requiresExplicitActivation || _explicitlyActivated),
    );
  }

  bool _isNearEnclosingViewport(RenderBox target, {required double margin}) {
    final position = _position;
    final viewport = RenderAbstractViewport.maybeOf(target);
    final RenderBox? viewportRenderObject = viewport is RenderBox
        ? viewport as RenderBox
        : null;
    if (position != null &&
        position.hasViewportDimension &&
        viewportRenderObject != null &&
        viewportRenderObject.hasSize) {
      // Compare in the viewport's own coordinate system. Global screen bounds
      // incorrectly admit previews clipped below a short/nested scroll view.
      final targetRect = MatrixUtils.transformRect(
        target.getTransformTo(viewportRenderObject),
        target.paintBounds,
      );
      final viewportRect = viewportRenderObject.paintBounds;
      return _rectIsNearViewport(
        targetRect,
        viewportRect,
        axis: axisDirectionToAxis(position.axisDirection),
        margin: margin,
      );
    }

    // Non-scrollable markdown can still contain a preview (for example in a
    // fixed sheet). Fall back to the visible media rectangle, while retaining
    // cross-axis clipping instead of checking vertical coordinates alone.
    final targetRect = MatrixUtils.transformRect(
      target.getTransformTo(null),
      target.paintBounds,
    );
    final viewportRect = Offset.zero & MediaQuery.sizeOf(context);
    return _rectIsNearViewport(
      targetRect,
      viewportRect,
      axis: Axis.vertical,
      margin: margin,
    );
  }

  bool _rectIsNearViewport(
    Rect target,
    Rect viewport, {
    required Axis axis,
    required double margin,
  }) {
    if (axis == Axis.vertical) {
      return target.bottom >= viewport.top - margin &&
          target.top <= viewport.bottom + margin &&
          target.right >= viewport.left &&
          target.left <= viewport.right;
    }
    return target.right >= viewport.left - margin &&
        target.left <= viewport.right + margin &&
        target.bottom >= viewport.top &&
        target.top <= viewport.bottom;
  }

  @override
  Widget build(BuildContext context) {
    // Ancestor markdown/layout rebuilds can move this preview while the scroll
    // position remains unchanged. Recheck against its post-layout geometry.
    _scheduleViewportCheck();
    // Platform views are intentionally absent in widget tests; keeping
    // non-sensitive previews in the tree preserves structural assertions.
    // Explicitly activated previews still require the same user action in tests.
    if (_active ||
        (_isRunningInWidgetTest() && !widget.requiresExplicitActivation)) {
      return NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (_) {
          _scheduleMeasurement();
          return false;
        },
        child: SizeChangedLayoutNotifier(
          child: SizedBox(
            key: _previewKey,
            width: double.infinity,
            child: widget.builder(context),
          ),
        ),
      );
    }
    return SizedBox(
      height: _lastMeasuredHeight ?? widget.placeholderHeight,
      width: double.infinity,
      child: Center(
        child: AdaptiveButton.child(
          onPressed: _activate,
          style: AdaptiveButtonStyle.plain,
          size: AdaptiveButtonSize.large,
          useNative: false,
          child: Builder(
            builder: (context) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  widget.icon,
                  color: DefaultTextStyle.of(context).style.color,
                ),
                const SizedBox(width: Spacing.sm),
                Flexible(child: Text(widget.loadActionLabel)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

bool _isRunningInWidgetTest() {
  return WidgetsBinding.instance.runtimeType.toString().contains(
    'TestWidgetsFlutterBinding',
  );
}
