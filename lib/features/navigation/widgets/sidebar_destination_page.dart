import 'dart:async';

import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show TerminalAvailability;

import '../../terminal/providers/terminal_providers.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../platform/native_drawer.dart' show nativeDrawerChosenProvider;
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveAppBarAction;
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../providers/sidebar_providers.dart';
import '../providers/sidebar_tab_scroll_registry.dart';
import '../utils/chat_list_back.dart';
import 'sidebar_page_leading_button.dart';
import 'sidebar_tab_registry.dart';

/// Keeps retained destination bodies informed of the visible route.
class SidebarDestinationScope extends InheritedWidget {
  const SidebarDestinationScope({
    super.key,
    required this.destination,
    required super.child,
  });

  final SidebarTabId destination;

  static bool isActive(BuildContext context, SidebarTabId destination) =>
      context
          .dependOnInheritedWidgetOfExactType<SidebarDestinationScope>()
          ?.destination ==
      destination;

  @override
  bool updateShouldNotify(SidebarDestinationScope oldWidget) =>
      destination != oldWidget.destination;
}

/// A full main-pane destination, independent of the chat-history sidebar.
class SidebarDestinationPage extends ConsumerStatefulWidget {
  const SidebarDestinationPage({super.key, required this.destination});

  final SidebarTabId destination;

  @override
  ConsumerState<SidebarDestinationPage> createState() =>
      _SidebarDestinationPageState();
}

class _SidebarDestinationPageState
    extends ConsumerState<SidebarDestinationPage> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();

  /// Keeps this page's list from standing in for the sidebar's.
  final _scrollRegistry = SidebarTabScrollRegistry();
  bool _searchExpanded = false;
  bool _wasActive = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = SidebarDestinationScope.isActive(
      context,
      widget.destination,
    );
    if (active && !_wasActive && widget.destination == SidebarTabId.hermes) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            SidebarDestinationScope.isActive(context, widget.destination)) {
          ref
              .read(sidebarHistoryTabProvider.notifier)
              .select(SidebarTabId.hermes);
        }
      });
    }
    _wasActive = active;
  }

  void _toggleSearch() {
    setState(() => _searchExpanded = !_searchExpanded);
    if (!_searchExpanded) {
      _searchController.clear();
      _searchFocus.unfocus();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _leaveWhenNoLongerOpened() {
    if (!ref.read(appSettingsProvider).slidingSidebarEnabled &&
        !ref.read(nativeDrawerChosenProvider) &&
        SidebarDestinationScope.isActive(context, widget.destination)) {
      // In the tabbed layout the destination lives on as the sidebar's tab:
      // the person finds it there, as the build's own fallback leaves it.
      if (ref
          .read(sidebarNavigationSnapshotProvider)
          .tabs
          .contains(widget.destination)) {
        ref.read(sidebarActiveTabProvider.notifier).set(widget.destination);
      }
      NavigationService.router.go(Routes.chat);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The sliding sidebar opens these pages, and so does the native chat
    // list in either layout. Either can be turned off while Settings covers
    // this branch.
    ref.listen(appSettingsProvider.select((s) => s.slidingSidebarEnabled), (
      previous,
      enabled,
    ) {
      if (previous == true && !enabled) _leaveWhenNoLongerOpened();
    });
    // The words go with the account they were typed in.
    ref.listen(personInChargeProvider, (_, _) {
      setState(_searchController.clear);
    });
    ref.listen(nativeDrawerChosenProvider, (previous, chosen) {
      if (previous == true && !chosen) _leaveWhenNoLongerOpened();
    });
    final enabled =
        ref.watch(appSettingsProvider.select((s) => s.slidingSidebarEnabled)) ||
        ref.watch(nativeDrawerChosenProvider);
    final navigation = ref.watch(sidebarNavigationSnapshotProvider);
    final active = SidebarDestinationScope.isActive(
      context,
      widget.destination,
    );
    final terminalDiscoveryPending =
        widget.destination == SidebarTabId.terminal &&
        ref.watch(terminalRouteAvailabilityProvider) ==
            TerminalAvailability.pending;
    if (!enabled ||
        (!navigation.tabs.contains(widget.destination) &&
            !terminalDiscoveryPending)) {
      if (active) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              SidebarDestinationScope.isActive(context, widget.destination)) {
            if (!enabled && navigation.tabs.contains(widget.destination)) {
              ref
                  .read(sidebarActiveTabProvider.notifier)
                  .set(widget.destination);
            }
            NavigationService.router.go(Routes.chat);
          }
        });
      }
      return const SizedBox.shrink();
    }
    final tab = shownSidebarTab(ref.watch, widget.destination);
    final l10n = AppLocalizations.of(context)!;
    final color = context.conduitTheme.textPrimary;
    final contextualActions = _searchExpanded
        ? const <AdaptiveAppBarAction>[]
        : tab.behavior.contextualActions(context, color);
    final glyphActionsOnly =
        conduitSupportsNativeGlass() &&
        contextualActions.every(
          (action) => action.iosSymbol != null && action.title == null,
        );
    final nativeActions = <ConduitNativeToolbarAction>[
      ConduitNativeToolbarAction(
        iosSymbol: _searchExpanded ? 'xmark' : 'magnifyingglass',
        accessibilityLabel: _searchExpanded ? l10n.close : tab.searchHint(l10n),
        tintColor: color,
        onPressed: _toggleSearch,
      ),
      if (glyphActionsOnly && !_searchExpanded) ...[
        for (final action in contextualActions)
          ConduitNativeToolbarAction(
            iosSymbol: action.iosSymbol!,
            accessibilityLabel: action.semanticLabel ?? action.iosSymbol!,
            tintColor: color,
            onPressed: action.onPressed,
            enabled: action.onPressed != null,
          ),
        if (tab.createAction case final action?)
          ConduitNativeToolbarAction(
            iosSymbol: action.sfSymbol,
            accessibilityLabel: action.label(l10n),
            tintColor: color,
            onPressed: () => unawaited(action.run(context, ref)),
          ),
      ],
    ];
    // On iOS 26 two or three glyph actions share one glass capsule, as an
    // iOS bar groups them; a titled action, or more than three, keep the
    // separate buttons.
    final groupsActions =
        glyphActionsOnly &&
        nativeActions.length > 1 &&
        nativeActions.length <= 3;
    final page = AdaptiveRouteShell(
      backgroundColor: context.conduitTheme.surfaceBackground,
      appBar: buildConduitCenteredAdaptiveAppBar(
        context: context,
        tintColor: color,
        leading: const SidebarPageLeadingButton(
          fallback: Routes.chat,
          menuButtonKey: ValueKey<String>('destination-menu-button'),
        ),
        title: _searchExpanded
            ? MediaQuery.withClampedTextScaling(
                maxScaleFactor: ConduitGlassSearchField.barMaxTextScaleFactor,
                child: ConduitGlassSearchField(
                  controller: _searchController,
                  focusNode: _searchFocus,
                  hintText: tab.searchHint(l10n),
                  query: _searchController.text,
                  onChanged: (_) => setState(() {}),
                  onClear: () => setState(_searchController.clear),
                ),
              )
            : Text(tab.label(l10n)),
        actions: buildConduitAdaptiveToolbarActionWidgets([
          ConduitAdaptiveAppBarIconButton(
            key: const ValueKey<String>('destination-search-button'),
            icon: _searchExpanded ? Icons.close : Icons.search,
            iosSymbol: _searchExpanded ? 'xmark' : 'magnifyingglass',
            semanticLabel: _searchExpanded ? l10n.close : tab.searchHint(l10n),
            onPressed: _toggleSearch,
          ),
          if (!_searchExpanded) ...[
            for (final action in contextualActions)
              ConduitAdaptiveAppBarIconButton(
                icon: action.icon ?? Icons.more_horiz,
                iosSymbol: action.iosSymbol,
                iconColor: color,
                semanticLabel: action.semanticLabel ?? action.title,
                onPressed: action.onPressed,
              ),
            if (tab.createAction case final action?)
              ConduitAdaptiveAppBarIconButton(
                icon: action.icon,
                iosSymbol: action.sfSymbol,
                semanticLabel: action.label(l10n),
                onPressed: () => unawaited(action.run(context, ref)),
              ),
          ],
        ]),
        cupertinoTrailing: groupsActions
            ? ConduitNativeToolbarActionGroup(
                key: const ValueKey<String>('destination-toolbar-actions'),
                actions: nativeActions,
              )
            : null,
      ),
      bodySafeArea: true,
      body: SidebarTabLayoutScope(
        parentOwnsHeaderInset: true,
        bottomNavigationVisible: false,
        child: SidebarTabScrollRegistryScope(
          registry: _scrollRegistry,
          child: tab.bodyBuilder(
            showBottomNavigation: false,
            active: active,
            searchController: _searchController,
          ),
        ),
      ),
    );
    return ChatListBackScope(fallback: Routes.chat, child: page);
  }
}
