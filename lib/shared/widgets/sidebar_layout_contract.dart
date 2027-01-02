import 'package:material_ui/material_ui.dart';

import '../../features/navigation/widgets/drawer_shell_page.dart'
    show restFocusInAppShortcuts;
import '../theme/theme_extensions.dart';
import 'adaptive_toolbar_components.dart' show conduitAdaptiveToolbarHeightOf;
import 'platform_ui/platform_ui.dart' show FoldableScope;
import 'sidebar_layout_constants.dart';

/// Commands exposed by the active sidebar drawer without leaking its concrete
/// navigation implementation into feature code.
abstract interface class SidebarDrawerController {
  bool get isOpen;

  void open({double velocity = 0.0});

  void close({double velocity = 0.0});

  /// Closes, then runs [action] once an overlay sidebar has gone: until then
  /// the page behind it takes no focus. Opened again first, it never runs.
  void closeThen(VoidCallback action);

  void toggle();
}

/// A phone drawer drawn outside Flutter, such as the native chat list on an
/// iPhone, that the drawer layout drives in place of its own panel. The
/// layout still recognises the opening drag, by the same rules for what owns
/// a sideways drag, and streams it here; its own panel stays closed.
abstract interface class ExternalDrawer {
  /// From the moment it is asked to show until it has gone.
  bool get isOpen;

  void open(TextDirection direction);

  void close();

  /// Closes, and completes once it has gone.
  Future<void> closeAndWait();

  void dragStarted(TextDirection direction);

  /// The drag is [offset] points toward open from where it began, at the
  /// touch's [timeStamp].
  void dragMoved(double offset, Duration timeStamp);

  /// The drag ended at [velocity] points a second toward open, or was
  /// cancelled (0).
  void dragEnded(double velocity);
}

/// Publishes the active drawer command surface to descendant features.
class SidebarDrawerControllerScope extends InheritedWidget {
  const SidebarDrawerControllerScope({
    super.key,
    required this.controller,
    required super.child,
  });

  final SidebarDrawerController controller;

  static SidebarDrawerController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SidebarDrawerControllerScope>()
      ?.controller;

  @override
  bool updateShouldNotify(SidebarDrawerControllerScope oldWidget) =>
      !identical(controller, oldWidget.controller);
}

/// Shared breakpoint for the persistent tablet sidebar presentation.
bool usesPersistentTabletSidebar(BuildContext context) {
  final size = MediaQuery.maybeSizeOf(context);
  return size != null &&
      usesPersistentTabletSidebarFor(
        width: size.width,
        height: size.height,
        foldablePhone: FoldableScope.isFoldablePhoneOf(context),
      );
}

/// Whether the sidebar is fully open over the main pane, as on a phone,
/// rather than docked beside it. Status bar taps then belong to the sidebar.
bool sidebarCoversMainPane(BuildContext context) {
  if (usesPersistentTabletSidebar(context)) return false;
  return context
          .getInheritedWidgetOfExactType<SidebarDrawerControllerScope>()
          ?.controller
          .isOpen ??
      false;
}

/// Marks the sidebar's search field, for [sidebarSearchHasFocus].
class SidebarSearchFocusScope extends InheritedWidget {
  const SidebarSearchFocusScope({super.key, required super.child});

  @override
  bool updateShouldNotify(SidebarSearchFocusScope oldWidget) => false;
}

bool sidebarSearchHasFocus() =>
    FocusManager.instance.primaryFocus?.context
        ?.getInheritedWidgetOfExactType<SidebarSearchFocusScope>() !=
    null;

/// Takes the keyboard from the sidebar's search field, and leaves focus
/// anywhere else alone, a sidebar row's included. The sidebar stays mounted
/// while it is closed, so its field would otherwise keep taking what is typed.
void releaseSidebarSearchFocus() {
  if (sidebarSearchHasFocus()) restFocusInAppShortcuts();
}

/// Makes way for what a sidebar row opened: an overlay sidebar closes, and
/// one docked beside it stays, without the search's keyboard.
void closeSidebarDrawerIfOverlay(BuildContext context) {
  releaseSidebarSearchFocus();
  dismissSidebarOverlay(context);
}

/// Closes the sidebar only when it is presented as a mobile overlay. A docked
/// one is left as it is, a search in progress included.
void dismissSidebarOverlay(BuildContext context) {
  if (usesPersistentTabletSidebar(context)) return;
  SidebarDrawerControllerScope.maybeOf(context)?.close();
}

/// Describes which surrounding chrome has already been reserved for sidebar
/// tab content.
class SidebarTabLayoutScope extends InheritedWidget {
  const SidebarTabLayoutScope({
    super.key,
    required this.parentOwnsHeaderInset,
    required this.bottomNavigationVisible,
    this.floatingChromeInsets,
    required super.child,
  });

  final bool parentOwnsHeaderInset;
  final bool bottomNavigationVisible;

  /// Extents of a header and bottom bar that float over the content on every
  /// platform. When set, content scrolls beneath them instead of beginning
  /// below platform-specific chrome.
  final EdgeInsets? floatingChromeInsets;

  static SidebarTabLayoutScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SidebarTabLayoutScope>();

  @override
  bool updateShouldNotify(SidebarTabLayoutScope oldWidget) =>
      parentOwnsHeaderInset != oldWidget.parentOwnsHeaderInset ||
      bottomNavigationVisible != oldWidget.bottomNavigationVisible ||
      floatingChromeInsets != oldWidget.floatingChromeInsets;
}

/// The scrollbar [builder] puts around sidebar tab content, with its track
/// between a header and bottom bar that float over the content instead of
/// beneath them.
///
/// Scrollbars inset their track by the media padding, so the scrollbar is
/// given the floating chrome's extents as its padding, and [child] keeps the
/// padding around this widget.
class SidebarTabScrollbar extends StatelessWidget {
  const SidebarTabScrollbar({
    super.key,
    required this.builder,
    required this.child,
  });

  /// Builds the scrollbar around the given scrollable.
  final Widget Function(Widget child) builder;

  /// The scrollable content.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final insets = SidebarTabLayoutScope.maybeOf(context)?.floatingChromeInsets;
    if (insets == null) return builder(child);
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(
        padding: media.padding.copyWith(top: insets.top, bottom: insets.bottom),
      ),
      child: builder(MediaQuery(data: media, child: child)),
    );
  }
}

/// Rows that scroll at the top of a sidebar history list, above its first
/// section.
class SidebarHistoryHeaderScope extends InheritedWidget {
  const SidebarHistoryHeaderScope({
    super.key,
    required this.header,
    required super.child,
  });

  final Widget header;

  static Widget? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SidebarHistoryHeaderScope>()
      ?.header;

  @override
  bool updateShouldNotify(SidebarHistoryHeaderScope oldWidget) =>
      header != oldWidget.header;
}

/// The [SidebarHistoryHeaderScope] rows as slivers, or none.
List<Widget> sidebarHistoryHeaderSlivers(BuildContext context) => [
  if (SidebarHistoryHeaderScope.maybeOf(context) case final header?)
    SliverToBoxAdapter(child: header),
];

/// Keeps the [SidebarHistoryHeaderScope] rows above a loading, empty, or
/// error [state] that a history list shows in place of its scroll view.
Widget sidebarHistoryStateBelowHeader(BuildContext context, Widget state) {
  final header = SidebarHistoryHeaderScope.maybeOf(context);
  if (header == null) return state;
  return CustomScrollView(
    slivers: [
      SliverToBoxAdapter(
        child: SizedBox(height: sidebarTabContentTopPadding(context)),
      ),
      SliverToBoxAdapter(child: header),
      // Fills the rest of the viewport without scrolling further. The
      // sliver sizes itself from its child's intrinsic height, which a
      // positioned child does not report, so [state] may hold scroll views
      // and layout builders; the spacer keeps it visible below a tall
      // header.
      SliverFillRemaining(
        hasScrollBody: false,
        child: Stack(
          children: [
            const SizedBox(height: _kSidebarHistoryStateMinHeight),
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.only(
                  bottom: sidebarTabContentBottomPadding(context),
                ),
                child: state,
              ),
            ),
          ],
        ),
      ),
    ],
  );
}

const double _kSidebarHistoryStateMinHeight = 160;

/// Marks sidebar content mounted in the persistent tablet pane.
class PersistentTabletSidebarScope extends InheritedWidget {
  const PersistentTabletSidebarScope({
    super.key,
    required this.active,
    required super.child,
  });

  final bool active;

  static bool isActive(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PersistentTabletSidebarScope>()
          ?.active ??
      false;

  @override
  bool updateShouldNotify(PersistentTabletSidebarScope oldWidget) =>
      active != oldWidget.active;
}

/// Controls whether native sidebar chrome is composed by the current drawer.
class DrawerChromeCompositionScope extends InheritedWidget {
  const DrawerChromeCompositionScope({
    super.key,
    required this.composeNativeChrome,
    required super.child,
  });

  final bool composeNativeChrome;

  static bool shouldCompose(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<DrawerChromeCompositionScope>()
          ?.composeNativeChrome ??
      true;

  /// Whether [context] is in no closed drawer, asked once: later changes do
  /// not rebuild it.
  static bool isOpenAround(BuildContext context) =>
      context
          .getInheritedWidgetOfExactType<DrawerChromeCompositionScope>()
          ?.composeNativeChrome ??
      true;

  @override
  bool updateShouldNotify(DrawerChromeCompositionScope oldWidget) =>
      composeNativeChrome != oldWidget.composeNativeChrome;
}

bool _usesNativeSidebarChrome(BuildContext context) =>
    Theme.of(context).platform == TargetPlatform.iOS;

/// Top inset so sidebar tab content starts below native sidebar chrome.
double sidebarTabContentTopPadding(BuildContext context) {
  final layout = SidebarTabLayoutScope.maybeOf(context);
  if (layout?.floatingChromeInsets case final insets?) {
    return insets.top + Spacing.sm;
  }
  if (layout?.parentOwnsHeaderInset ?? false) return Spacing.sm;
  if (!_usesNativeSidebarChrome(context)) return Spacing.sm;
  return MediaQuery.viewPaddingOf(context).top +
      conduitAdaptiveToolbarHeightOf(context) +
      Spacing.sm;
}

/// Edge offset so pull-to-refresh indicators appear below sidebar chrome.
double sidebarRefreshIndicatorEdgeOffset(BuildContext context) {
  final layout = SidebarTabLayoutScope.maybeOf(context);
  if (layout?.floatingChromeInsets case final insets?) return insets.top;
  if (layout?.parentOwnsHeaderInset ?? false) return 0.0;
  if (!_usesNativeSidebarChrome(context)) return 0.0;
  return MediaQuery.viewPaddingOf(context).top + conduitAdaptiveToolbarHeightOf(context);
}

/// Bottom inset so sidebar tab content clears native sidebar chrome.
double sidebarTabContentBottomPadding(
  BuildContext context, {
  bool includeNativeBottomBar = true,
}) {
  final layout = SidebarTabLayoutScope.maybeOf(context);
  if (layout?.floatingChromeInsets case final insets?) {
    return insets.bottom + Spacing.md;
  }
  if (!_usesNativeSidebarChrome(context)) return Spacing.md;

  final bottomPadding = MediaQuery.viewPaddingOf(context).bottom;
  final bottomNavigationVisible =
      layout?.bottomNavigationVisible ?? includeNativeBottomBar;
  final navigationBarHeight = includeNativeBottomBar && bottomNavigationVisible
      ? sidebarNativeBottomBarContentHeight
      : 0.0;
  return bottomPadding + navigationBarHeight + Spacing.md;
}

/// Height excluded from drawer drag gestures above the native sidebar tab bar.
double sidebarBottomBarGestureExclusionHeight(BuildContext context) {
  if (!_usesNativeSidebarChrome(context)) return 0.0;
  return sidebarTabContentBottomPadding(context);
}
