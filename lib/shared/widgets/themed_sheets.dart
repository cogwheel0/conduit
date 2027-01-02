import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:stupid_simple_sheet/stupid_simple_sheet.dart';

import '../../platform/touch_exploration.dart';
import '../theme/theme_extensions.dart';
import '../utils/adaptive_glass.dart';
import '../utils/platform_page_route.dart';
import 'modal_safe_area.dart';
import 'sheet_handle.dart';

/// Default size fractions for [DraggableScrollableSheet] inside modal sheets.
///
/// [maxChildSize] stops below the top safe area so sheets do not sit under the
/// status bar or dynamic island when fully expanded.
abstract final class DraggableModalSheetSizes {
  static const double initialChildSize = 0.6;
  static const double minChildSize = 0.3;
  static const double maxChildSize = 0.92;
}

/// How tall a [DraggableScrollableSheet] opens: [size], and all of [full] where
/// a screen reader reads. Such a sheet grows before its list scrolls, and "the
/// next page" of a screen reader only makes it taller: no row comes, and its
/// cursor stays where it is.
double sheetOpenSize(
  BuildContext context,
  double size, {
  required double full,
}) => readsByTouch(context) ? full : size;

/// How low a sheet with a heading above its list can be dragged: [size], or at a large
/// text size as low as the heading still fits.
double sheetLeastSize(BuildContext context, double size) =>
    MediaQuery.textScalerOf(context).scale(1) > 1.3
    ? math.max(size, 0.6)
    : size;

/// Centralized helper for modal bottom sheets.
///
/// Use [showCustom] when the sheet widget draws its own rounded surface. Use
/// [showSurface] when the route should provide the standard Conduit sheet
/// chrome around simpler content.
class ThemedSheets {
  ThemedSheets._();

  static final ValueNotifier<int> _activeSheetCount = ValueNotifier<int>(0);

  /// The open tracked sheets, bottom first.
  static final List<_SheetCoverageToken> _openSheets = [];

  /// Whether a Conduit bottom sheet currently covers application content.
  ///
  /// This is independent of navigator nesting. Native UIKit platform views on
  /// an inner route can otherwise remain composited above a sheet presented by
  /// the root navigator.
  static bool get hasActiveSheet => _openSheets.isNotEmpty;

  static Listenable get activeSheetListenable => _activeSheetCount;

  /// Whether a Conduit bottom sheet covers [context].
  ///
  /// Content inside a sheet is not covered by that sheet itself, only by the
  /// sheets presented above it, so a composer hosted in a sheet keeps its
  /// native controls.
  static bool isCoveredBySheet(BuildContext context) {
    final own = _SheetScope.tokenOf(context);
    if (own == null) {
      if (_openSheets.isEmpty) return false;
      // The top route of the root navigator is above every sheet already
      // shown: a page pushed over a sheet. Only a sheet still on its way,
      // hidden for ahead of its route, covers it.
      final route = ModalRoute.of(context);
      if (route != null &&
          route.isCurrent &&
          identical(
            route.navigator,
            Navigator.maybeOf(context, rootNavigator: true),
          )) {
        return _openSheets.any((sheet) => !sheet.shown);
      }
      return true;
    }
    final index = _openSheets.indexOf(own);
    if (index < 0) return false;
    // Root-navigator routes draw above nested ones, whenever they opened.
    // Within one level, a later sheet is above an earlier one.
    return _openSheets.indexed.any((entry) {
      final (otherIndex, other) = entry;
      if (otherIndex == index) return false;
      if (other.onRootNavigator != own.onRootNavigator) {
        return other.onRootNavigator;
      }
      return otherIndex > index;
    });
  }

  /// Removes UIKit-backed chrome before a tracked root sheet is presented.
  ///
  /// Native glass controls use platform views whose compositor layer can sit
  /// above Flutter modal routes. The tracked sheet presenter updates this
  /// signal one frame before pushing the route so covered controls are gone
  /// before the sheet starts animating.
  static Widget hideNativeChromeWhileCovered({
    required Widget child,
    Widget replacement = const SizedBox.shrink(),
  }) {
    return ListenableBuilder(
      listenable: activeSheetListenable,
      builder: (context, _) => isCoveredBySheet(context) ? replacement : child,
    );
  }

  /// Prevents compact sheets from stretching across tablet and desktop widths.
  static const double maxSheetWidth = 640;

  /// Presents a full-screen workspace above every pane, removing covered
  /// UIKit chrome before entry and restoring it after the exit transition.
  /// [canPresent] can cancel presentation after the native-chrome handoff.
  static Future<T?> showFullscreenPage<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool Function()? canPresent,
  }) {
    FocusManager.instance.primaryFocus?.unfocus();
    return _showTracked<T>(
      context: context,
      useRootNavigator: true,
      canPresent: canPresent,
      present: (coverage) async {
        final route = buildPlatformPageRoute<T>(
          builder: (_) => _SheetCoverageBoundary(
            coverage: coverage,
            child: Builder(builder: builder),
          ),
        );
        final result = await Navigator.of(
          context,
          rootNavigator: true,
        ).push(route);
        await route.completed;
        return result;
      },
    );
  }

  static const ShapeBorder roundedShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(
      top: Radius.circular(AppBorderRadius.bottomSheet),
    ),
  );

  /// Matches the radius used by Conduit's native-style bottom-sheet theme.
  static double cornerRadiusFor(BuildContext context) =>
      AppBorderRadius.bottomSheet;

  static ShapeBorder roundedShapeFor(BuildContext context) {
    return RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(cornerRadiusFor(context)),
      ),
    );
  }

  static BoxConstraints _sheetConstraints(
    BuildContext context,
    BoxConstraints? requested, {
    bool capWidth = true,
  }) {
    final availableWidth = MediaQuery.sizeOf(context).width;
    var sheetWidth = capWidth
        ? math.min(availableWidth, maxSheetWidth)
        : availableWidth;
    if (requested != null) {
      sheetWidth = math.min(sheetWidth, requested.constrainWidth(sheetWidth));
    }

    return BoxConstraints(
      minWidth: sheetWidth,
      maxWidth: sheetWidth,
      minHeight: requested?.minHeight ?? 0,
      maxHeight: requested?.maxHeight ?? double.infinity,
    );
  }

  /// Presents the iOS 26 glass sheet on iOS and the package's plain sheet
  /// route elsewhere, with a static fallback for reduced motion.
  /// [canPresent] can cancel presentation after the native-chrome handoff.
  static Future<T?> showAdaptive<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool Function()? canPresent,
    RouteSettings? routeSettings,
  }) {
    FocusManager.instance.primaryFocus?.unfocus();
    final theme = context.conduitTheme;
    final backgroundColor = theme.surfaceBackground;
    final platform = Theme.of(context).platform;
    final barrierLabel = MaterialLocalizations.of(context)
        .modalBarrierDismissLabel;
    final outline = BorderSide(
      color: theme.dividerColor,
      width: BorderWidth.regular,
    );
    final glassShape = RoundedSuperellipseBorder(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(36)),
      side: outline,
    );
    final plainShape = RoundedSuperellipseBorder(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      side: outline,
    );

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    // The package's sheet routes span the whole window, across a fold too.
    if (reduceMotion || _splitByFold(context)) {
      return _showTracked<T>(
        context: context,
        useRootNavigator: true,
        canPresent: canPresent,
        present: (coverage) => showModalBottomSheet<T>(
          context: context,
          routeSettings: routeSettings,
          anchorPoint: popupAnchorOf(context),
          useRootNavigator: true,
          isScrollControlled: true,
          backgroundColor: backgroundColor,
          barrierColor: Colors.black54,
          barrierLabel: barrierLabel,
          shape: platform == TargetPlatform.iOS ? glassShape : plainShape,
          clipBehavior: Clip.antiAlias,
          sheetAnimationStyle: reduceMotion ? AnimationStyle.noAnimation : null,
          builder: (sheetContext) {
            final child = _SheetCoverageBoundary(
              coverage: coverage,
              child: Builder(builder: builder),
            );
            return PlatformUiCapabilities.usesNativeIOS26
                ? CNSheetGeometryProbe(child: child)
                : child;
          },
        ),
      );
    }

    return _showTracked<T>(
      context: context,
      useRootNavigator: true,
      canPresent: canPresent,
      present: (coverage) {
        Widget child = _SheetCoverageBoundary(
          coverage: coverage,
          child: Builder(builder: builder),
        );
        if (PlatformUiCapabilities.usesNativeIOS26) {
          child = CNSheetGeometryProbe(child: child);
        }

        final Route<T> route;
        if (platform == TargetPlatform.iOS) {
          route = StupidSimpleGlassSheetRoute<T>(
            settings: routeSettings,
            child: child,
            backgroundColor: backgroundColor,
            blurBehindBarrier: false,
            shape: glassShape,
          );
        } else {
          child = SheetBackground(
            backgroundColor: backgroundColor,
            shape: plainShape,
            child: Material(type: MaterialType.transparency, child: child),
          );
          route = StupidSimpleSheetRoute<T>(
            settings: routeSettings,
            child: child,
            barrierColor: Colors.black54,
            barrierLabel: barrierLabel,
          );
        }

        return Navigator.of(context, rootNavigator: true).push<T>(route);
      },
    );
  }

  /// Whether a fold splits the window of the root navigator, where
  /// [showAdaptive] opens its sheet.
  static bool _splitByFold(BuildContext context) {
    final mediaQuery = Navigator.of(
      context,
      rootNavigator: true,
    ).context.getInheritedWidgetOfExactType<MediaQuery>()?.data;
    if (mediaQuery == null) return false;
    return DisplayFeatureSubScreen.subScreensInBounds(
          Offset.zero & mediaQuery.size,
          DisplayFeatureSubScreen.avoidBounds(mediaQuery),
        ).length >
        1;
  }

  static Future<T?> showCustom<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool isScrollControlled = true,
    bool useSafeArea = false,
    bool enableDrag = true,
    bool isDismissible = true,
    bool useRootNavigator = false,
    Color? barrierColor,
    RouteSettings? routeSettings,
    BoxConstraints? constraints,
    ShapeBorder? shape,
    double? elevation,
    Clip? clipBehavior,
  }) {
    FocusManager.instance.primaryFocus?.unfocus();
    final resolvedShape = shape ?? roundedShapeFor(context);
    return _showTracked<T>(
      context: context,
      useRootNavigator: useRootNavigator,
      present: (coverage) {
        Widget sheetBuilder(BuildContext sheetContext) =>
            _SheetCoverageBoundary(
              coverage: coverage,
              child: Builder(builder: builder),
            );
        if (PlatformUiCapabilities.usesNativeIOS26) {
          return CNBottomSheet.show<T>(
            context: context,
            anchorPoint: popupAnchorOf(context),
            isScrollControlled: isScrollControlled,
            useSafeArea: useSafeArea,
            enableDrag: enableDrag,
            isDismissible: isDismissible,
            useRootNavigator: useRootNavigator,
            backgroundColor: Colors.transparent,
            barrierColor: barrierColor,
            routeSettings: routeSettings,
            constraints: _sheetConstraints(context, constraints),
            shape: resolvedShape,
            elevation: elevation,
            clipBehavior: clipBehavior ?? Clip.antiAlias,
            builder: sheetBuilder,
          );
        }
        return showModalBottomSheet<T>(
          context: context,
          anchorPoint: popupAnchorOf(context),
          isScrollControlled: isScrollControlled,
          useSafeArea: useSafeArea,
          enableDrag: enableDrag,
          isDismissible: isDismissible,
          useRootNavigator: useRootNavigator,
          backgroundColor: Colors.transparent,
          barrierColor: barrierColor,
          routeSettings: routeSettings,
          constraints: _sheetConstraints(context, constraints),
          shape: resolvedShape,
          elevation: elevation,
          clipBehavior: clipBehavior ?? Clip.antiAlias,
          builder: sheetBuilder,
        );
      },
    );
  }

  /// Presents large previews with the same rounded modal route as the rest of
  /// the app while retaining a near-full-screen canvas.
  static Future<T?> showRoundedPage<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool isDismissible = true,
    Color? barrierColor,
    RouteSettings? routeSettings,
  }) {
    FocusManager.instance.primaryFocus?.unfocus();
    return _showTracked<T>(
      context: context,
      useRootNavigator: true,
      present: (coverage) {
        Widget sheetBuilder(BuildContext sheetContext) =>
            _SheetCoverageBoundary(
              coverage: coverage,
              child: FractionallySizedBox(
                heightFactor: DraggableModalSheetSizes.maxChildSize,
                child: Builder(builder: builder),
              ),
            );
        final arguments = (
          context: context,
          useRootNavigator: true,
          isScrollControlled: true,
          isDismissible: isDismissible,
          enableDrag: false,
          barrierColor: barrierColor,
          routeSettings: routeSettings,
          backgroundColor: context.conduitTheme.surfaceBackground,
          shape: roundedShapeFor(context),
          clipBehavior: Clip.antiAlias,
          constraints: _sheetConstraints(context, null, capWidth: false),
        );
        if (PlatformUiCapabilities.usesNativeIOS26) {
          return CNBottomSheet.show<T>(
            context: arguments.context,
            anchorPoint: popupAnchorOf(arguments.context),
            useRootNavigator: arguments.useRootNavigator,
            isScrollControlled: arguments.isScrollControlled,
            isDismissible: arguments.isDismissible,
            enableDrag: arguments.enableDrag,
            barrierColor: arguments.barrierColor,
            routeSettings: arguments.routeSettings,
            backgroundColor: arguments.backgroundColor,
            shape: arguments.shape,
            clipBehavior: arguments.clipBehavior,
            constraints: arguments.constraints,
            builder: sheetBuilder,
          );
        }
        return showModalBottomSheet<T>(
          context: arguments.context,
          anchorPoint: popupAnchorOf(arguments.context),
          useRootNavigator: arguments.useRootNavigator,
          isScrollControlled: arguments.isScrollControlled,
          isDismissible: arguments.isDismissible,
          enableDrag: arguments.enableDrag,
          barrierColor: arguments.barrierColor,
          routeSettings: arguments.routeSettings,
          backgroundColor: arguments.backgroundColor,
          shape: arguments.shape,
          clipBehavior: arguments.clipBehavior,
          constraints: arguments.constraints,
          builder: sheetBuilder,
        );
      },
    );
  }

  static Future<T?> _showTracked<T>({
    required BuildContext context,
    required bool useRootNavigator,
    required Future<T?> Function(_SheetCoverageToken coverage) present,
    bool Function()? canPresent,
  }) async {
    // Coverage follows the order the sheets were opened in, not where the
    // presenting context sits: the route goes onto the root navigator, beside
    // the presenting sheet rather than under it. A sheet on a nested navigator
    // sits below one on the root navigator whenever it was opened.
    final navigator = Navigator.maybeOf(
      context,
      rootNavigator: useRootNavigator,
    );
    late final _SheetCoverageToken coverage;
    coverage = _SheetCoverageToken(
      onRootNavigator:
          navigator == null ||
          identical(navigator, Navigator.maybeOf(context, rootNavigator: true)),
      onClose: () {
        _openSheets.remove(coverage);
        _activeSheetCount.value = _openSheets.length;
      },
    );
    _openSheets.add(coverage);
    _activeSheetCount.value = _openSheets.length;
    try {
      // Let UIKit-backed chrome leave the compositor before presenting the
      // Flutter route. Hiding it after the route is pushed is one frame late.
      await WidgetsBinding.instance.endOfFrame;
      if (!context.mounted || canPresent?.call() == false) return null;
      return await present(coverage);
    } finally {
      coverage.close();
    }
  }

  static Future<T?> showSurface<T>({
    required BuildContext context,
    required WidgetBuilder builder,
    bool isScrollControlled = true,
    bool useSafeArea = false,
    bool enableDrag = true,
    bool isDismissible = true,
    bool useRootNavigator = false,
    Color? barrierColor,
    RouteSettings? routeSettings,
    BoxConstraints? constraints,
    EdgeInsets? padding,
    bool showHandle = true,
    bool useViewInsets = true,
  }) {
    return showCustom<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      useSafeArea: useSafeArea,
      enableDrag: enableDrag,
      isDismissible: isDismissible,
      useRootNavigator: useRootNavigator,
      barrierColor: barrierColor,
      routeSettings: routeSettings,
      constraints: constraints,
      builder: (sheetContext) {
        Widget sheet = ConduitModalSheetSurface(
          padding: padding,
          showHandle: showHandle,
          child: builder(sheetContext),
        );

        if (useViewInsets) {
          sheet = AnimatedPadding(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
            ),
            child: sheet,
          );
        }

        return sheet;
      },
    );
  }
}

class _SheetCoverageToken {
  _SheetCoverageToken({
    required this.onRootNavigator,
    required VoidCallback onClose,
  }) : _onClose = onClose;

  /// Whether the sheet's route is on the root navigator, whose routes draw
  /// above those of every nested navigator.
  final bool onRootNavigator;
  final VoidCallback _onClose;
  bool _closed = false;

  /// Whether the sheet's route has been built: before, it is about to
  /// cover whatever is on top.
  bool shown = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _onClose();
  }
}

class _SheetCoverageBoundary extends StatefulWidget {
  const _SheetCoverageBoundary({required this.coverage, required this.child});

  final _SheetCoverageToken coverage;
  final Widget child;

  @override
  State<_SheetCoverageBoundary> createState() => _SheetCoverageBoundaryState();
}

class _SheetCoverageBoundaryState extends State<_SheetCoverageBoundary> {
  @override
  void initState() {
    super.initState();
    widget.coverage.shown = true;
  }

  @override
  void dispose() {
    // Restoring covered platform views rebuilds their widgets. Disposal runs
    // while the tree is locked, so notify surviving routes after this frame.
    final coverage = widget.coverage;
    WidgetsBinding.instance.addPostFrameCallback((_) => coverage.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _SheetScope(token: widget.coverage, child: widget.child);
}

/// The tracked sheet that encloses a subtree.
class _SheetScope extends InheritedWidget {
  const _SheetScope({required this.token, required super.child});

  final _SheetCoverageToken token;

  static _SheetCoverageToken? tokenOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_SheetScope>()?.token;

  @override
  bool updateShouldNotify(_SheetScope oldWidget) => token != oldWidget.token;
}

/// The close control of a sheet header.
///
/// The button keeps its compact [buttonSize] look, but taps anywhere in a
/// square of at least [TouchTarget.minimum] around it close the sheet, so the
/// control meets the 44pt touch target.
class SheetCloseButton extends StatelessWidget {
  const SheetCloseButton({
    super.key,
    required this.onPressed,
    this.color,
    this.tooltip,
    this.iconSize = IconSize.md,
    this.buttonSize = 36,
  });

  final VoidCallback? onPressed;
  final Color? color;
  final String? tooltip;
  final double iconSize;
  final double buttonSize;

  @override
  Widget build(BuildContext context) {
    final hitSize = math.max(buttonSize, TouchTarget.minimum);
    // Taps on the margin around the visible button reach it too. The button
    // itself carries the semantics, so the margin adds no second node.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onPressed,
      child: SizedBox.square(
        dimension: hitSize,
        child: Center(child: _button(context)),
      ),
    );
  }

  Widget _button(BuildContext context) {
    final theme = context.conduitTheme;
    final iconColor = color ?? theme.textSecondary;
    final name =
        tooltip ?? MaterialLocalizations.of(context).closeButtonTooltip;
    final icon = Icon(
      Platform.isIOS ? CupertinoIcons.xmark : Icons.close,
      size: iconSize,
      color: iconColor,
    );

    if (!conduitSupportsNativeGlass()) {
      return SizedBox.square(
        dimension: buttonSize,
        child: IconButton(
          tooltip: name,
          onPressed: onPressed,
          icon: icon,
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(
            width: buttonSize,
            height: buttonSize,
          ),
          style: IconButton.styleFrom(
            minimumSize: Size.zero,
            maximumSize: Size.square(buttonSize),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          color: iconColor,
        ),
      );
    }

    final button = AdaptiveButton.sfSymbol(
      onPressed: onPressed,
      enabled: onPressed != null,
      style: AdaptiveButtonStyle.glass,
      size: buttonSize > 36
          ? AdaptiveButtonSize.large
          : AdaptiveButtonSize.medium,
      padding: EdgeInsets.zero,
      minSize: Size.square(buttonSize),
      borderRadius: BorderRadius.circular(buttonSize),
      useSmoothRectangleBorder: false,
      sfSymbol: SFSymbol('xmark', size: iconSize, color: iconColor),
      semanticLabel: name,
    );
    if (tooltip == null) {
      return button;
    }
    return Tooltip(
      message: tooltip!,
      excludeFromSemantics: true,
      child: button,
    );
  }
}

/// A sheet's title, on one line. Large text makes it two, and smaller where they
/// don't hold it, as iOS does with the titles of its bars, rather than cut it.
class SheetTitle extends StatelessWidget {
  const SheetTitle(this.title, {super.key, this.style, this.textAlign});

  final String title;
  final TextStyle? style;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final large = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    final text = Text(
      title,
      style: style,
      textAlign: textAlign,
      maxLines: large ? 2 : 1,
      overflow: TextOverflow.ellipsis,
    );
    return Semantics(
      header: true,
      child: large
          ? LayoutBuilder(
              builder: (context, room) => _holds(context, room.maxWidth)
                  ? text
                  : MediaQuery.withClampedTextScaling(
                      maxScaleFactor: 2,
                      child: text,
                    ),
            )
          : text,
    );
  }

  /// Whether two lines of [width] hold the title, and a line each of its words.
  bool _holds(BuildContext context, double width) {
    final painter = TextPainter(
      text: TextSpan(
        text: title,
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      maxLines: 2,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: width);
    final holds =
        !painter.didExceedMaxLines && painter.minIntrinsicWidth <= width;
    painter.dispose();
    return holds;
  }
}

/// Shared chrome for modal sheet headers.
///
/// Keeping the handle, title row, and close control in one widget
/// prevents platform-view sheets and Flutter-only sheets from drifting apart.
class ConduitModalSheetHeader extends StatelessWidget {
  const ConduitModalSheetHeader({
    super.key,
    required this.leading,
    required this.title,
    required this.titleStyle,
    required this.onClose,
    this.trailing,
    this.closeTooltip,
    this.onVerticalDragEnd,
  });

  final Widget leading;
  final String title;
  final TextStyle titleStyle;
  final VoidCallback onClose;
  final Widget? trailing;
  final String? closeTooltip;
  final GestureDragEndCallback? onVerticalDragEnd;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final header = ColoredBox(
      color: theme.surfaceBackground,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SheetHandle(margin: EdgeInsets.only(top: Spacing.sm)),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.lg,
              vertical: Spacing.sm,
            ),
            child: Row(
              children: [
                leading,
                const SizedBox(width: Spacing.sm),
                Expanded(child: SheetTitle(title, style: titleStyle)),
                if (trailing != null) ...[
                  trailing!,
                  const SizedBox(width: Spacing.xs),
                ],
                SheetCloseButton(
                  onPressed: onClose,
                  color: theme.textSecondary,
                  tooltip: closeTooltip,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: theme.dividerColor.withValues(alpha: 0.3)),
        ],
      ),
    );
    if (onVerticalDragEnd == null) {
      return header;
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragEnd: onVerticalDragEnd,
      child: header,
    );
  }
}

class ConduitModalSheetSurface extends StatelessWidget {
  const ConduitModalSheetSurface({
    super.key,
    required this.child,
    this.padding,
    this.showHandle = true,
  });

  final Widget child;
  final EdgeInsets? padding;
  final bool showHandle;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    Widget content = child;
    if (showHandle) {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetHandle(),
          Flexible(child: child),
        ],
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.surfaceBackground,
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ThemedSheets.cornerRadiusFor(context)),
        ),
        border: Border.all(
          color: theme.dividerColor,
          width: BorderWidth.regular,
        ),
        boxShadow: ConduitShadows.modal(context),
      ),
      child: ModalSheetSafeArea(padding: padding, child: content),
    );
  }
}

/// Safe content padding for adaptive sheet routes.
///
/// The route supplies the iOS 26 glass surface on iOS. On other platforms,
/// [ThemedSheets.showAdaptive] wraps this content in [SheetBackground].
class ConduitAdaptiveSheetSurface extends StatelessWidget {
  const ConduitAdaptiveSheetSurface({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Spacing.modalPadding),
    this.bottomSafeArea = true,
  });

  final Widget child;
  final EdgeInsets padding;
  final bool bottomSafeArea;

  @override
  Widget build(BuildContext context) {
    return ModalSheetSafeArea(
      padding: padding,
      bottom: bottomSafeArea,
      child: child,
    );
  }
}
