import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_page_route.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/on_screen_scope.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_port_preview.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../navigation/providers/sidebar_search_providers.dart';
import '../../navigation/providers/sidebar_tab_scroll_registry.dart';
import '../controllers/terminal_browser_controller.dart';
import '../controllers/terminal_context_controller.dart';
import '../controllers/terminal_controller_gateways.dart';
import '../controllers/terminal_coordinator.dart';
import '../controllers/xterm_terminal_screen.dart';
import '../models/terminal_models.dart';
import '../providers/terminal_providers.dart';
import '../services/terminal_service.dart';
import 'computer_page.dart';
import 'terminal_console_section.dart';
import 'terminal_files_section.dart';
import 'terminal_fullscreen_page.dart';
import 'terminal_shells_sheet.dart';
import 'terminal_port_preview_page.dart';

class TerminalTab extends ConsumerStatefulWidget {
  const TerminalTab({super.key, this.isActive = true, this.searchController});

  final TextEditingController? searchController;

  final bool isActive;

  @override
  ConsumerState<TerminalTab> createState() => _TerminalTabState();
}

class _TerminalTabState extends ConsumerState<TerminalTab>
    with
        AutomaticKeepAliveClientMixin,
        SidebarTabScrollRegistration<TerminalTab> {
  final ScrollController _filesScrollController = ScrollController();
  final ScrollController _portsScrollController = ScrollController();

  late final TerminalCoordinator<XtermTerminalScreen> _coordinator;

  bool _fullscreen = false;
  bool _started = false;
  bool _onScreen = false;

  /// Whether the selected tab was on screen, or shows a file a chat asked for. Before
  /// that nobody has asked for a terminal: its tab is built behind a closed sidebar
  /// too. From then on its shell stays, also while the sidebar is closed.
  bool _opened = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _coordinator = TerminalCoordinator<XtermTerminalScreen>(
      read: ref.read,
      listen: ref.listenManual,
      screen: XtermTerminalScreen(),
      isActive: () => mounted && widget.isActive && _opened,
      disconnectedLabel: () =>
          AppLocalizations.of(context)!.terminalDisconnectedStatus,
      shellGoesOnLabel: () =>
          AppLocalizations.of(context)!.terminalShellStillRuns,
      onBrowserFailure: _handleBrowserFailure,
      onContextFailure: _handleContextFailure,
      platformGateway: DefaultTerminalBrowserPlatformGateway(
        showPreview: _showPortPreview,
        showComputerPort: _showComputerPort,
      ),
      schedulePostFrame: (callback) =>
          WidgetsBinding.instance.addPostFrameCallback((_) => callback()),
    );
    _coordinator.addListener(_handleControllerChanged);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _started = true;
      _coordinator.start();
    });
    ref.listenManual<TerminalFileRequest?>(terminalDisplayFileProvider, (
      _,
      request,
    ) {
      final route = _displayRoute;
      _displayRoute = null;
      if (route?.isActive == true) route!.navigator?.removeRoute(route);
      if (request == null) return;
      _openOnceAsked();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_displayFile(request));
      });
    }, fireImmediately: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onScreen = OnScreenScope.of(context);
    _openOnceAsked();
  }

  void _openOnceAsked() {
    if (_opened ||
        !widget.isActive ||
        !_onScreen && ref.read(terminalDisplayFileProvider) == null) {
      return;
    }
    _opened = true;
    // Else the start does.
    if (!_started) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _opened) _coordinator.activate();
    });
  }

  @override
  void didUpdateWidget(covariant TerminalTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive == widget.isActive) {
      return;
    }

    if (widget.isActive) {
      _openOnceAsked();
      final request = ref.read(terminalDisplayFileProvider);
      if (request != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_displayFile(request));
        });
      }
      return;
    }

    _opened = false;
    _coordinator.deactivate();
  }

  @override
  void dispose() {
    _coordinator
      ..removeListener(_handleControllerChanged)
      ..dispose();
    _filesScrollController.dispose();
    _portsScrollController.dispose();
    super.dispose();
  }

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.terminal;

  @override
  ScrollController get sidebarScrollController =>
      _filesScrollController.hasClients
      ? _filesScrollController
      : _portsScrollController;

  void _handleControllerChanged() {
    if (mounted) {
      setState(() {});
      final request = ref.read(terminalDisplayFileProvider);
      if (request != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_displayFile(request));
        });
      }
    }
  }

  Future<bool> _showPortPreview(TerminalPortPreview preview) async {
    if (!mounted) return false;
    unawaited(
      Navigator.of(context, rootNavigator: true).push(
        buildPlatformPageRoute<void>(
          fullscreenDialog: true,
          builder: (_) => TerminalPortPreviewPage(preview: preview),
        ),
      ),
    );
    return true;
  }

  /// Opens [port] in the Computer page, held to what it was listed for
  /// (`computerViewerPort`): not presented, nor started, once that changed.
  /// The checks read the app's state, not this tab's, as an open can
  /// outlive the page.
  Future<bool> _showComputerPort(TerminalComputerPort port) async {
    if (!mounted) return false;
    final shown = computerViewerPort(
      ProviderScope.containerOf(context, listen: false),
      port,
    );
    unawaited(
      ThemedSheets.showFullscreenPage<void>(
        context: context,
        canPresent: shown.live,
        builder: (_) => ComputerPage(
          service: port.service,
          capabilities: const ComputerCapabilities(browser: true),
          port: shown,
        ),
      ),
    );
    return true;
  }

  Future<void> _openFullscreen() async {
    if (_fullscreen) {
      return;
    }
    setState(() => _fullscreen = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) {
        return;
      }
      await Navigator.of(context, rootNavigator: true).push(
        buildPlatformPageRoute<void>(
          settings: const ClosesForChat(),
          fullscreenDialog: true,
          builder: (_) => TerminalFullscreenPage(
            terminal: _coordinator.screen.terminal,
            controller: _coordinator.screen.controller,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _fullscreen = false);
      }
    }
  }

  /// What the page read or connected by itself failed: told only to somebody who looks
  /// at it. Its lists and the console say it too, once they are.
  bool get _isSeen => _onScreen || _fullscreen;

  void _handleBrowserFailure(TerminalBrowserFailure failure) {
    if (!mounted ||
        failure == TerminalBrowserFailure.loadPorts && !_isSeen ||
        // The list of ports says it, once it is opened.
        failure == TerminalBrowserFailure.loadPorts &&
            _coordinator.portsState == TerminalListState.failed) {
      return;
    }
    if (failure == TerminalBrowserFailure.loadFiles) return _tellFilesFailed();
    final l10n = AppLocalizations.of(context)!;
    final message = switch (failure) {
      TerminalBrowserFailure.loadFiles ||
      TerminalBrowserFailure.open => l10n.terminalFailedToLoadFiles,
      TerminalBrowserFailure.loadPorts => l10n.terminalFailedToLoadPorts,
      TerminalBrowserFailure.download => l10n.terminalDownloadFailed,
      TerminalBrowserFailure.rename => l10n.terminalRenameFailed,
      TerminalBrowserFailure.delete => l10n.terminalDeleteFailed,
      TerminalBrowserFailure.upload => l10n.terminalUploadFailed,
      TerminalBrowserFailure.uploadNeedsHttps => l10n.serverTakesFilesHttpsOnly,
      TerminalBrowserFailure.createFolder => l10n.terminalFolderCreateFailed,
      TerminalBrowserFailure.openPort =>
        l10n.openWebUiElicitationOpenLinkFailed,
    };
    _showSnackBar(message);
  }

  /// Leaves it to the list of files where that says it on the screen. After the frame: a lone server's files may be about to open.
  void _tellFilesFailed() {
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (!mounted ||
            !_isSeen ||
            _coordinator.filesState == TerminalListState.failed &&
                ref.read(terminalSidebarPanelProvider) ==
                    TerminalSidebarPanel.files) {
          return;
        }
        _showSnackBar(AppLocalizations.of(context)!.terminalFailedToLoadFiles);
      })
      ..scheduleFrame();
  }

  void _handleContextFailure(TerminalContextFailure failure) {
    if (!mounted) return;
    switch (failure) {
      case TerminalContextFailure.load:
        _tellFilesFailed();
      case TerminalContextFailure.connect:
        if (!_isSeen) return;
        _showSnackBar(AppLocalizations.of(context)!.terminalFailedToConnect);
    }
  }

  void _showSnackBar(String message) {
    AdaptiveSnackBar.show(
      context,
      message: sanitizeUtf16(message),
      type: AdaptiveSnackBarType.error,
    );
  }

  TerminalFileRequest? _displayingRequest;
  ModalRoute<dynamic>? _displayRoute;

  Future<void> _displayFile(TerminalFileRequest request) async {
    // Discovery and fallback selection can still be loading when the event
    // first mounts this tab. Controller updates retry the pending request.
    if (!widget.isActive ||
        _coordinator.loadingFiles ||
        _coordinator.loadingPorts ||
        _coordinator.captureOperationContext() == null ||
        _displayingRequest == request ||
        ref.read(terminalDisplayFileProvider) != request) {
      return;
    }
    _displayingRequest = request;
    try {
      await _showRequestedFile(request);
    } finally {
      if (_displayingRequest == request) _displayingRequest = null;
    }
  }

  Future<void> _showRequestedFile(TerminalFileRequest request) async {
    final path = normalizeTerminalPath(request.path);
    await _coordinator.navigateTo(parentTerminalPath(path));
    if (!mounted) return;

    final entries = ref.read(terminalEntriesProvider).items;
    TerminalFileEntry? entry;
    for (final candidate in entries) {
      if (normalizeTerminalPath(candidate.path) == path) {
        entry = candidate;
        break;
      }
    }
    final pathParts = path.split('/').where((part) => part.isNotEmpty).toList();
    entry ??= TerminalFileEntry(
      name: pathParts.isEmpty ? path : pathParts.last,
      path: path,
      isDirectory: false,
    );
    if (ref.read(terminalDisplayFileProvider) != request) return;
    await showTerminalFilePreview(
      context,
      _coordinator,
      entry,
      page: request.page,
      onShown: (route) => _displayRoute = route,
      isCurrent: () =>
          mounted && ref.read(terminalDisplayFileProvider) == request,
    );
    // Read failures are handled by the coordinator. Consume the attempt so a
    // later tab activation cannot unexpectedly reopen an old failed request.
    if (mounted && ref.read(terminalDisplayFileProvider) == request) {
      ref.read(terminalDisplayFileProvider.notifier).clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final selectedServerAsync = ref.watch(terminalSelectedServerProvider);
    final serversAsync = ref.watch(terminalAvailableServersProvider);
    final connectionState = ref.watch(terminalConnectionStateProvider);
    final currentPath = ref.watch(terminalCurrentPathProvider);
    final entries = ref.watch(terminalEntriesProvider).items;
    final ports = ref.watch(terminalListeningPortsProvider).items;
    final TextEditingController searchController =
        widget.searchController ??
        ref.watch(sidebarSearchFieldControllerProvider);

    final selectedServer = selectedServerAsync.asData?.value;
    final serversState = terminalServersState(
      serversAsync,
      selectedServerAsync,
      ref.watch(terminalServersRetriedProvider),
    );
    void retryServers() =>
        ref.read(terminalSelectionControllerProvider).retryAvailableServers();
    final noServersConfigured =
        serversState == TerminalListState.read &&
        (serversAsync.asData?.value.isEmpty ?? false);

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: searchController,
      builder: (context, value, _) {
        final query = value.text.trim().toLowerCase();
        final filteredEntries = query.isEmpty
            ? entries
            : entries
                  .where(
                    (entry) =>
                        sanitizeUtf16(entry.displayName)
                            .toLowerCase()
                            .contains(query),
                  )
                  .toList(growable: false);
        final sidebarPanel = ref.watch(terminalSidebarPanelProvider);

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          child: sidebarPanel == TerminalSidebarPanel.console
              ? TerminalConsoleSection(
                  terminal: _coordinator.screen.terminal,
                  terminalController: _coordinator.screen.controller,
                  portsScrollController: _portsScrollController,
                  selectedServer: selectedServer,
                  connectionState: connectionState,
                  ports: ports,
                  noServersConfigured: noServersConfigured,
                  serversState: serversState,
                  onRetryServers: retryServers,
                  portsState: _coordinator.portsState,
                  onRetryPorts: () => unawaited(_coordinator.reloadBrowser()),
                  terminalSupported: _coordinator.terminalSupported,
                  fullscreen: _fullscreen,
                  onConnect: selectedServer == null
                      ? null
                      : () => unawaited(_coordinator.connect()),
                  onDisconnect: () => unawaited(_coordinator.disconnect()),
                  onOpenFullscreen: () => unawaited(_openFullscreen()),
                  onShowShells: _coordinator.shellsPage == null
                      ? null
                      : () => unawaited(
                          showTerminalShellsSheet(context, _coordinator),
                        ),
                  onOpenPort: _coordinator.canOpenPorts
                      ? (port) => unawaited(_coordinator.openPort(port))
                      : null,
                  portsNoBrowser: _coordinator.portsNoBrowser,
                )
              : TerminalFilesSection(
                  coordinator: _coordinator,
                  scrollController: _filesScrollController,
                  selectedServer: selectedServer,
                  currentPath: currentPath,
                  entries: filteredEntries,
                  noServersConfigured: noServersConfigured,
                  serversState: serversState,
                  onRetryServers: retryServers,
                  state: _coordinator.filesState,
                  searching: query.isNotEmpty,
                ),
        );
      },
    );
  }
}
