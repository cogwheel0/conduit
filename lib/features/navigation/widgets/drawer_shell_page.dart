import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show kNativeScreensBuilt;
import 'package:conduit_core/services/settings_service.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:flutter/services.dart';

import '../../settings/settings_opener.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/sidebar_layout_constants.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart'
    show SidebarTabId;
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show TerminalAvailability;
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart'
    show hermesOpenRoomProvider;
import 'package:conduit_core/providers/app_providers.dart';

import '../../../platform/android_keyboard_shortcuts.dart';
import '../../../platform/native_drawer.dart';
import '../../../platform/native_screen_launch.dart' show nativeDrawerHandOffs;
import '../providers/sidebar_providers.dart';
import '../../chat/widgets/composer_keys.dart';
import '../utils/app_shortcuts.dart';
import '../utils/chat_list_back.dart';
import 'responsive_drawer_layout.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import 'sidebar_page.dart';
import 'sidebar_user_pill.dart'
    show
        flutterSettingsShowing,
        sidebarNativeProfilePresenterProvider,
        watchSidebarProfileImage;
import 'sidebar_tab_registry.dart';
import '../../terminal/providers/terminal_providers.dart';

/// Shell widget that wraps child routes with a persistent
/// [ResponsiveDrawerLayout] + [SidebarPage] drawer.
///
/// Used inside a [ShellRoute] so the drawer survives navigation
/// between chat, channel, and note-editor pages on tablets.
///
/// This shell intentionally does not own an `AdaptiveRouteShell` because the
/// child routes still need route-specific app bars, native tab bars, and
/// fullscreen overlays.
class DrawerShellPage extends ConsumerWidget {
  final Widget child;

  const DrawerShellPage({super.key, required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isTablet = usesPersistentTabletSidebar(context);
    final sliding = ref.watch(
      appSettingsProvider.select((s) => s.slidingSidebarEnabled),
    );
    final tabletWidth = ref.watch(sidebarTabletWidthProvider);
    final localizations = AppLocalizations.of(context)!;
    final scrim = Platform.isIOS
        ? context.colorTokens.scrimMedium
        : context.colorTokens.scrimStrong;
    final nativeDrawer = !isTablet && ref.watch(nativeDrawerChosenProvider);
    // iPhone Duo's inner display held upright: the list opens over the page
    // at a sidebar's width rather than covering it.
    final sidebarWideDrawer =
        !isTablet &&
        FoldableScope.isFoldablePhoneOf(context) &&
        MediaQuery.sizeOf(context).shortestSide >= persistentSidebarBreakpoint;

    return ResponsiveDrawerLayout(
      maxFraction: isTablet
          ? 0.42
          : sidebarWideDrawer
          ? 0.5
          : sliding
          ? 0.84
          : 1.0,
      roundPushedContent: sliding,
      settleHaptics: sliding,
      edgeFraction: isTablet ? 0.36 : 1.0,
      settleFraction: 0.06,
      scrimColor: scrim,
      pushContent: true,
      contentScaleDelta: 0.0,
      mobileBottomDragGestureExclusion: isTablet
          ? 0.0
          : sidebarBottomBarGestureExclusionHeight(context),
      tabletDrawerWidth: tabletWidth,
      tabletDrawerMinWidth: minimumSidebarTabletWidth,
      tabletDrawerMaxWidth: maximumSidebarTabletWidth,
      tabletMinimumContentWidth: defaultSidebarTabletWidth,
      tabletResizable: isTablet,
      tabletResizeSemanticsLabel: localizations.sidebarResizeHandle,
      tabletResizeSemanticsHint: localizations.sidebarResizeResetHint,
      tabletResizeSemanticsValueBuilder: (width) =>
          localizations.sidebarWidthValue(width.round()),
      onTabletDrawerWidthChanged: (width) {
        ref.read(sidebarTabletWidthProvider.notifier).setWidth(width);
        ConduitHaptics.selectionClick();
      },
      onOpenStart: () {
        // Suppress composer auto-focus when drawer opens on mobile
        try {
          ref.read(composerAutofocusEnabledProvider.notifier).set(false);
        } catch (_) {}
      },
      externalDrawer: nativeDrawer ? NativeDrawer.instance : null,
      drawer: const SidebarPage(),
      layoutBuilder: (layout) => SidebarOverlayDismissListener(
        child: AppKeyboardShortcuts(
          child: _StripSections(
            child: kNativeScreensBuilt
                ? _NativeDrawerHandOffScope(child: layout)
                : layout,
          ),
        ),
      ),
      child: NestedNavigatorBackScope(child: child),
    );
  }
}

/// On iPhone Duo, the sidebar's sections at the bottom of the system bar
/// strip, over the page and over the open sidebar alike. Choosing one shows
/// its list in the sidebar, which opens if it is closed.
class _StripSections extends ConsumerWidget {
  const _StripSections({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shown = stripHoldsSidebarSections(context, ref);
    final navigation = shown
        ? ref.watch(sidebarNavigationSnapshotProvider)
        : null;
    final l10n = AppLocalizations.of(context)!;
    // The Stack stays either way, so the layout keeps its state as the strip
    // comes and goes with the pose.
    return Stack(
      fit: StackFit.expand,
      children: [
        // Pages' buttons at the top of the strip keep clear of the sections.
        SystemBarStripReserve(
          bottom: stripSectionsExtent(context, ref),
          child: child,
        ),
        if (navigation != null)
          Positioned.fill(
            child: SystemBarStripRail(
              atBottom: true,
              children: [
                // The rail's glass shows what is under it. Over the page's
                // own colour it stays the same while the sidebar's scrim
                // sweeps under the strip, instead of greying for a moment.
                DecoratedBox(
                  decoration: ShapeDecoration(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    shape: const StadiumBorder(),
                  ),
                  child: AdaptiveTabRail(
                    items: [
                      for (final id in navigation.tabs)
                        _stripSectionItem(shownSidebarTab(ref.watch, id), l10n),
                    ],
                    selectedIndex: navigation.selectedIndex,
                    tint: context.conduitTheme.accentText,
                    onTap: (index) {
                      ConduitHaptics.selectionClick();
                      selectSidebarTab(context, ref, index);
                      final drawer = SidebarDrawerControllerScope.maybeOf(
                        context,
                      );
                      if (drawer != null && !drawer.isOpen) drawer.open();
                    },
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  static AdaptiveNavigationDestination _stripSectionItem(
    SidebarTabDescriptor tab,
    AppLocalizations l10n,
  ) {
    final asset = tab.nativeAssetName;
    return AdaptiveNavigationDestination(
      icon: asset != null
          ? AdaptiveNavigationIcon.asset(
              asset,
              size: tab.nativeAssetIconSize ?? 24.0,
            )
          : AdaptiveNavigationIcon.symbol(tab.sfSymbol),
      selectedIcon: asset != null
          ? AdaptiveNavigationIcon.asset(
              asset,
              size: tab.nativeAssetIconSize ?? 24.0,
            )
          : AdaptiveNavigationIcon.symbol(tab.selectedSfSymbol),
      label: tab.label(l10n),
    );
  }
}

/// Hands what the native drawer asks for to the pages under it, from where
/// the drawer's controller is in scope, and tells it which chat is open and
/// which destinations the sidebar offers.
class _NativeDrawerHandOffScope extends ConsumerStatefulWidget {
  const _NativeDrawerHandOffScope({required this.child});

  final Widget child;

  @override
  ConsumerState<_NativeDrawerHandOffScope> createState() =>
      _NativeDrawerHandOffScopeState();
}

class _NativeDrawerHandOffScopeState
    extends ConsumerState<_NativeDrawerHandOffScope> {
  late final NativeDrawerHandOffs _handOffs = nativeDrawerHandOffs(
    context,
    ref,
  );

  @override
  void initState() {
    super.initState();
    final drawer = NativeDrawer.instance..handOffs = _handOffs;
    ref.listenManual(
      activeConversationProvider.select((chat) => chat?.id),
      (_, chatId) => drawer.showChat(chatId),
      fireImmediately: true,
    );
    ref.listenManual(
      sidebarNavigationSnapshotProvider.select((navigation) => navigation.tabs),
      (_, tabs) => drawer.showDestinations(tabs),
      fireImmediately: true,
    );
    ref.listenManual(
      sidebarSelectedHistoryTabProvider,
      (_, history) => drawer.showHistory(history),
      fireImmediately: true,
    );
    ref.listenManual(
      hermesOpenRoomProvider,
      (_, roomId) => drawer.showRoom(roomId),
      fireImmediately: true,
    );
  }

  @override
  void dispose() {
    if (identical(NativeDrawer.instance.handOffs, _handOffs)) {
      NativeDrawer.instance.handOffs = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(nativeDrawerChosenProvider)) {
      // What the drawer draws as the sliding sidebar does: the profile
      // button's own image, and the pushed page's corners and colours.
      final theme = context.conduitTheme;
      NativeDrawer.instance
        ..showProfile(
          watchSidebarProfileImage(
            context,
            ref,
            raster: true,
          )?.nativeAvatarBytes,
        )
        ..showPage(
          cornerRadius: pushedContentCornerRadius(context),
          color: theme.surfaceBackground.toARGB32(),
          textColor: theme.textPrimary.toARGB32(),
        );
    }
    return widget.child;
  }
}

/// Closes the overlay sidebar when [sidebarOverlayDismissRequestProvider]
/// asks. It sits under the drawer, where the drawer's controller is in scope.
class SidebarOverlayDismissListener extends ConsumerStatefulWidget {
  const SidebarOverlayDismissListener({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<SidebarOverlayDismissListener> createState() =>
      _SidebarOverlayDismissListenerState();
}

class _SidebarOverlayDismissListenerState
    extends ConsumerState<SidebarOverlayDismissListener> {
  /// The file request this listener last saw, and the route and backend
  /// choices when it did, until it is handled. Opening Terminal for it after
  /// the person chose another page or history would override that choice.
  Object? _request;
  int? _requestRouteRevision;
  int? _requestHistoryRevision;

  /// Counts backend history choices, which leave the route as it is.
  int _historyRevision = 0;

  void _displayRequestedFile() {
    final request = ref.read(terminalDisplayFileProvider);
    // Where Terminal is a page: the sliding layout, and under the native
    // list, whose hidden tabbed sidebar keeps its Terminal tab idle.
    if (request == null ||
        !(ref.read(appSettingsProvider).slidingSidebarEnabled ||
            ref.read(nativeDrawerChosenProvider))) {
      return;
    }
    if (!identical(request, _request)) {
      _request = request;
      _requestRouteRevision = NavigationService.currentRouteRevision;
      _requestHistoryRevision = _historyRevision;
    }
    final availability = ref.read(terminalRouteAvailabilityProvider);
    if (availability == TerminalAvailability.pending) return;
    if (availability == TerminalAvailability.unavailable) {
      ref.read(terminalDisplayFileProvider.notifier).clear();
      return;
    }
    final requestedRoute = _requestRouteRevision;
    final requestedHistory = _requestHistoryRevision;
    _requestRouteRevision = null;
    _requestHistoryRevision = null;
    // Terminal still shows the file when the person opens it.
    if (requestedRoute != NavigationService.currentRouteRevision ||
        requestedHistory != _historyRevision) {
      return;
    }
    if (NavigationService.currentRoute != Routes.terminal) {
      NavigationService.router.go(Routes.terminal);
    }
    dismissSidebarOverlay(context);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(sidebarOverlayDismissRequestProvider, (_, _) {
      dismissSidebarOverlay(context);
    });
    ref.listen(sidebarHistoryTabProvider, (_, _) => _historyRevision++);
    // A folder gone from the list, deleted from any sidebar or another
    // device, is no page for Back to return to.
    ref.listen(foldersProvider, (previous, next) {
      final before = previous?.asData?.value;
      final after = next.asData?.value;
      if (before == null || after == null) return;
      final kept = {for (final folder in after) folder.id};
      for (final folder in before) {
        if (!kept.contains(folder.id)) {
          NavigationService.forgetPath('/folder/${folder.id}');
        }
      }
    });
    ref.listen(terminalDisplayFileProvider, (_, _) => _displayRequestedFile());
    ref.listen(
      terminalRouteAvailabilityProvider,
      (_, _) => _displayRequestedFile(),
    );
    ref.listen(
      sidebarNavigationSnapshotProvider,
      (_, _) => _displayRequestedFile(),
    );
    return widget.child;
  }
}

/// Opens Settings as Command-comma does: on iOS and iPadOS, the app's native
/// sheet, as the account button opens it, whether or not the sidebar is
/// showing.
void openAppSettings(WidgetRef ref) {
  final open = ref.read(settingsOpenerProvider).open;
  final sheet =
      open != null && ref.read(sidebarNativeProfilePresenterProvider) != null;
  if (settingsShortcutDestination(nativeSheetAvailable: sheet) ==
      SettingsDestination.nativeSheet) {
    unawaited(open!());
    return;
  }
  if (flutterSettingsShowing()) return;
  unawaited(NavigationService.pushTo(Routes.profile));
}

/// Takes focus from a field into the app's keyboard shortcuts, as Escape
/// does, so Command-K and the rest still reach them once something native,
/// such as the Settings sheet, takes over. Unfocusing instead hands focus to
/// the enclosing scope, which can sit above them. Where the shortcuts are not
/// on screen, it unfocuses.
void restFocusInAppShortcuts() {
  final resting = _AppKeyboardShortcutsState._shown?._restingFocus;
  if (resting != null && resting.context != null) {
    resting.requestFocus();
  } else {
    FocusManager.instance.primaryFocus?.unfocus();
  }
}

/// Hardware keyboard shortcuts, as [AppShortcut] lists them. On iOS, Escape
/// also closes search, then an overlay sidebar, then leaves the focused field.
///
/// On an iPad, iPhone or Android device with a keyboard attached, and the
/// iPad app on a Mac. None of these keys edits text, so a focused field
/// keeps its own editing shortcuts. Escape is left to whatever in front
/// owns it: an input method still composing text cancels the composition,
/// and a dialog, sheet or menu dismisses itself.
class AppKeyboardShortcuts extends ConsumerStatefulWidget {
  const AppKeyboardShortcuts({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AppKeyboardShortcuts> createState() =>
      _AppKeyboardShortcutsState();
}

class _AppKeyboardShortcutsState extends ConsumerState<AppKeyboardShortcuts> {
  /// Where Escape leaves focus when it takes it from a field: inside these
  /// bindings, so the next shortcut still reaches them. Unfocusing instead
  /// hands focus to the enclosing scope, which can sit above them, where
  /// Command-K and the rest would never see a key.
  final FocusNode _restingFocus = FocusNode(
    debugLabel: 'AppKeyboardShortcuts',
    skipTraversal: true,
  );

  /// The shortcuts on screen, for [restFocusInAppShortcuts].
  static _AppKeyboardShortcutsState? _shown;

  @override
  void initState() {
    super.initState();
    _shown = this;
    FocusManager.instance.addLateKeyEventHandler(_onKeyWithoutFocus);
  }

  @override
  void dispose() {
    FocusManager.instance.removeLateKeyEventHandler(_onKeyWithoutFocus);
    if (identical(_shown, this)) _shown = null;
    _restingFocus.dispose();
    super.dispose();
  }

  SidebarTabId _activeTab(T Function<T>(ProviderListenable<T>) read) =>
      read(appSettingsProvider).slidingSidebarEnabled
      ? read(sidebarSelectedHistoryTabProvider)
      : read(sidebarNavigationSnapshotProvider).selectedTab;

  void _createForActiveTab() {
    final action = shownSidebarTab(
      ref.read,
      _activeTab(ref.read),
    ).createAction;
    if (action != null) unawaited(action.run(context, ref));
  }

  void _focusSidebarSearch() {
    final drawer = SidebarDrawerControllerScope.maybeOf(context);
    if (drawer?.isOpen == false) drawer?.open();
    openSidebarSearch(ref);
  }

  void _dismissTopLayer() {
    if (ref.read(sidebarHeaderSearchExpandedProvider)) {
      closeSidebarSearch(ref);
      return;
    }
    final drawer = SidebarDrawerControllerScope.maybeOf(context);
    if (!usesPersistentTabletSidebar(context) && drawer?.isOpen == true) {
      drawer?.close();
      return;
    }
    _restingFocus.requestFocus();
  }

  /// [action] in the message box on screen, clear of an overlay sidebar. A
  /// page without one does nothing.
  void _inMessageBox(void Function(ComposerKeys box) action) {
    final boxes = ref.read(composerKeysProvider);
    if (boxes.shown == null) return;
    void run() {
      if (boxes.shown case final box?) action(box);
    }

    final drawer = SidebarDrawerControllerScope.maybeOf(context);
    if (drawer == null || usesPersistentTabletSidebar(context)) {
      run();
    } else {
      drawer.closeThen(run);
    }
  }

  void _run(AppShortcut shortcut) => switch (shortcut) {
    AppShortcut.create => _createForActiveTab(),
    AppShortcut.search => _focusSidebarSearch(),
    AppShortcut.settings => openAppSettings(ref),
    AppShortcut.messageBox => _inMessageBox((box) => box.focus()),
    AppShortcut.dictation => _inMessageBox((box) => box.dictate()),
    AppShortcut.voiceCall => _inMessageBox((box) => box.call()),
    _ => selectSidebarTab(context, ref, AppShortcut.tabs.indexOf(shortcut)),
  };

  /// What each shortcut is called now, for those that would do something.
  Map<AppShortcut, String> _titles(AppLocalizations l10n) {
    final create = shownSidebarTab(
      ref.watch,
      _activeTab(ref.watch),
    ).createAction;
    final tabs = ref.watch(sidebarNavigationSnapshotProvider).tabs;
    return {
      AppShortcut.create: ?create?.label(l10n),
      AppShortcut.search: MaterialLocalizations.of(context).searchFieldLabel,
      for (final (index, tab) in tabs.indexed)
        if (index < AppShortcut.tabs.length)
          AppShortcut.tabs[index]: shownSidebarTab(
            ref.watch,
            tab,
          ).label(l10n),
      AppShortcut.settings: l10n.settingsTitle,
      AppShortcut.messageBox: l10n.shortcutFocusMessageBox,
      if (ref.watch(dictationAllowedProvider))
        AppShortcut.dictation: l10n.shortcutDictate,
      if (ref.watch(voiceCallAllowedProvider))
        AppShortcut.voiceCall: l10n.voiceCallTitle,
    };
  }

  Map<ShortcutActivator, VoidCallback> _bindings = const {};

  /// A key while no control has focus. A tap can leave it with a scope above
  /// the bindings (opening the sidebar does), where they hear nothing.
  KeyEventResult _onKeyWithoutFocus(KeyEvent event) {
    if (!_restingFocus.ancestors.contains(FocusManager.instance.primaryFocus) ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return KeyEventResult.ignored;
    }
    for (final MapEntry(key: keys, value: run) in _bindings.entries) {
      if (!keys.accepts(event, HardwareKeyboard.instance)) continue;
      run();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Map<AppShortcut, String> _listed = const {};

  void _listForAndroid() {
    final l10n = AppLocalizations.of(context);
    if (l10n == null) return;
    final titles = _titles(l10n);
    if (mapEquals(titles, _listed)) return;
    _listed = titles;
    unawaited(
      showAndroidKeyboardShortcuts([
        for (final MapEntry(key: shortcut, value: title) in titles.entries)
          (title, shortcut.android),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final android = PlatformInfo.isAndroid;
    if (!android && !PlatformInfo.isIOS) return widget.child;
    if (android) _listForAndroid();

    return CallbackShortcuts(
      bindings: _bindings = <ShortcutActivator, VoidCallback>{
        for (final shortcut in AppShortcut.values)
          (android ? shortcut.android : shortcut.apple): () => _run(shortcut),
        // Android turns an Escape nobody takes into Back, which does this.
        if (!android) const _ShellEscape(): _dismissTopLayer,
      },
      child: Focus(focusNode: _restingFocus, child: widget.child),
    );
  }
}

/// Escape, unless what has focus owns it. The refused key then reaches the
/// app's default Escape (`DismissIntent`), as it would without the shell.
class _ShellEscape extends ShortcutActivator {
  const _ShellEscape();

  static const SingleActivator _escape = SingleActivator(
    LogicalKeyboardKey.escape,
  );

  @override
  Iterable<LogicalKeyboardKey> get triggers => _escape.triggers;

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) =>
      _escape.accepts(event, state) && !_focusOwnsEscape();

  @override
  String debugDescribeKeys() => _escape.debugDescribeKeys();
}

/// Whether Escape belongs to what has focus rather than to the shell:
/// - a field whose input method is still composing text, which Escape
///   cancels;
/// - a route the app's default Escape would pop: one whose barrier
///   dismisses it, as `DismissIntent` checks;
/// - a dialog, sheet or menu route in front even when Escape cannot dismiss
///   it, which keeps the layers behind it out of reach;
/// - a selection's menu that is showing (the menu over selected reply
///   text), which Escape hides first: the selection's own `DismissIntent`
///   does that.
///
/// Widgets that merely pass `DismissIntent` on (a text field or selectable
/// message text with no toolbar showing) do not own Escape: the shell's
/// order (close search, then the overlay sidebar, then leave the focus)
/// still runs there. An open menu needs no check: its anchor and panel map
/// Escape themselves, nearer the focus than these bindings.
bool _focusOwnsEscape() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  final composing = context
      .findAncestorStateOfType<EditableTextState>()
      ?.textEditingValue
      .composing;
  if (composing != null && composing.isValid && !composing.isCollapsed) {
    return true;
  }
  if (AdaptiveTextSelectionMenu.isShowing) return true;
  final route = ModalRoute.of(context);
  return route is PopupRoute || (route?.barrierDismissible ?? false);
}
