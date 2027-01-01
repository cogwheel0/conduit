import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

/// Shared adaptive page shell for routes that only need common scaffold
/// configuration.
///
/// Pages with custom drawer behavior, native tab bars, or route-specific
/// overlays should continue using `AdaptiveScaffold` directly.
class AdaptiveRouteShell extends StatelessWidget {
  /// Creates a route shell with shared adaptive scaffold defaults.
  const AdaptiveRouteShell({
    super.key,
    this.appBar,
    required this.body,
    this.backgroundColor,
    this.extendBodyBehindAppBar = false,
    this.floatingActionButton,
    this.bodySafeArea = false,
    this.safeAreaTop = true,
    this.safeAreaBottom = true,
    this.safeAreaLeft = true,
    this.safeAreaRight = true,
  });

  /// App bar configuration for the route.
  final AdaptiveAppBar? appBar;

  /// Body content shown inside the scaffold.
  final Widget body;

  /// Optional solid background for the route body.
  final Color? backgroundColor;

  /// Whether the body should extend behind the app bar.
  final bool extendBodyBehindAppBar;

  /// Optional floating action button.
  final Widget? floatingActionButton;

  /// Whether the body keeps clear of the top and bottom safe areas.
  final bool bodySafeArea;

  /// Whether to apply top safe-area padding when [bodySafeArea] is true.
  final bool safeAreaTop;

  /// Whether to apply bottom safe-area padding when [bodySafeArea] is true.
  final bool safeAreaBottom;

  /// Whether the body keeps clear of a left safe area, whatever [bodySafeArea] says: a
  /// notch in landscape, or Android's buttons at the side. A page that draws up to the
  /// edge there turns it off and keeps its content clear itself.
  final bool safeAreaLeft;

  /// As [safeAreaLeft], on the right.
  final bool safeAreaRight;

  @override
  Widget build(BuildContext context) {
    Widget content = SafeArea(
      top: bodySafeArea && safeAreaTop,
      bottom: bodySafeArea && safeAreaBottom,
      left: safeAreaLeft,
      right: safeAreaRight,
      child: body,
    );

    if (backgroundColor case final color?) {
      content = ColoredBox(color: color, child: content);
    }

    final scaffold = AdaptiveScaffold(
      appBar: appBar,
      backgroundColor: backgroundColor,
      body: content,
      extendBodyBehindAppBar: extendBodyBehindAppBar,
      floatingActionButton: floatingActionButton,
    );
    final color = backgroundColor;
    if (color == null) return scaffold;
    // Material app bars and the scaffold default to the plain page color;
    // match them to the route background (e.g. the grouped settings page) so
    // the bar does not sit as a separate band above the content.
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        scaffoldBackgroundColor: color,
        appBarTheme: theme.appBarTheme.copyWith(backgroundColor: color),
      ),
      child: scaffold,
    );
  }
}
