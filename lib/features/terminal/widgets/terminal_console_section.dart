import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/utility_components.dart';
import '../models/terminal_models.dart';
import 'terminal_connection_badge.dart';
import 'terminal_console_surface.dart';
import 'terminal_section_components.dart';

class TerminalConsoleSection extends StatefulWidget {
  const TerminalConsoleSection({
    required this.terminal,
    required this.terminalController,
    required this.portsScrollController,
    required this.selectedServer,
    required this.connectionState,
    required this.ports,
    required this.noServersConfigured,
    required this.serversState,
    required this.onRetryServers,
    required this.portsState,
    required this.onRetryPorts,
    required this.terminalSupported,
    required this.fullscreen,
    required this.onConnect,
    required this.onDisconnect,
    required this.onOpenFullscreen,
    required this.onOpenPort,
    this.onShowShells,
    this.portsNoBrowser = false,
    super.key,
  });

  final Terminal terminal;
  final TerminalController terminalController;
  final ScrollController portsScrollController;
  final TerminalServerInfo? selectedServer;
  final TerminalConnectionState connectionState;
  final List<TerminalListeningPort> ports;
  final bool noServersConfigured;

  /// Whether no [selectedServer] means that none is selected.
  final TerminalListState serversState;
  final VoidCallback onRetryServers;
  final TerminalListState portsState;
  final VoidCallback onRetryPorts;
  final bool terminalSupported;
  final bool fullscreen;
  final VoidCallback? onConnect;
  final VoidCallback onDisconnect;
  final VoidCallback onOpenFullscreen;

  /// Null where the server doesn't list the page's own shells.
  final VoidCallback? onShowShells;

  /// Null when the ports are listed but not opened in the app.
  final ValueChanged<TerminalListeningPort>? onOpenPort;

  /// The ports are listed only because the machine has no browser, which
  /// the list then says.
  final bool portsNoBrowser;

  @override
  State<TerminalConsoleSection> createState() => _TerminalConsoleSectionState();
}

class _TerminalConsoleSectionState extends State<TerminalConsoleSection> {
  bool _portsCollapsed = true;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    // The sidebar keeps its tab bar fixed and does not resize for the
    // keyboard, so lift the console and its key toolbar above it here. A
    // scaffold that does resize removes the inset from its body's media
    // query, so this reads zero there and nothing is lifted twice.
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(
        top: sidebarTabContentTopPadding(context),
        bottom: math.max(
          sidebarTabContentBottomPadding(context),
          keyboardInset + Spacing.sm,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: _buildTerminalPane(l10n)),
          const SizedBox(height: Spacing.md),
          _buildPortsToggleHeader(l10n),
          if (!_portsCollapsed) ...[
            const SizedBox(height: Spacing.xs),
            _buildPortsSection(l10n),
          ],
        ],
      ),
    );
  }

  Widget _buildTerminalPane(AppLocalizations l10n) {
    final theme = context.conduitTheme;
    final connectionState = widget.connectionState;
    final selectedServer = widget.selectedServer;
    final serversState = selectedServer == null ? widget.serversState : null;

    return ConduitCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Spacing.md,
              Spacing.sm,
              Spacing.md,
              Spacing.md,
            ),
            // At large text the badge and the buttons take a second line, and
            // a third where even they don't fit beside each other.
            child: SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: Spacing.sm,
                runSpacing: Spacing.xs,
                children: [
                  Text(
                    l10n.terminal,
                    style: AppTypography.labelStyle.copyWith(
                      color: theme.textSecondary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: Spacing.xs,
                    runSpacing: Spacing.xs,
                    children: [
                      TerminalConnectionBadge(state: connectionState),
                      if (selectedServer != null)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (connectionState.isConnected ||
                                connectionState.isConnecting)
                              TerminalIconActionButton(
                                tooltip: l10n.terminalDisconnectAction,
                                iosIcon: Icons.link_off_rounded,
                                materialIcon: Icons.link_off_rounded,
                                compact: true,
                                onPressed: widget.onDisconnect,
                              )
                            else
                              TerminalIconActionButton(
                                tooltip: l10n.terminalConnectAction,
                                iosIcon: CupertinoIcons.link,
                                materialIcon: Icons.link_rounded,
                                compact: true,
                                onPressed: widget.onConnect,
                              ),
                            if (widget.onShowShells != null) ...[
                              const SizedBox(width: Spacing.xs),
                              TerminalIconActionButton(
                                tooltip: l10n.terminalShells,
                                iosIcon: CupertinoIcons.square_stack,
                                materialIcon: Icons.layers_outlined,
                                compact: true,
                                onPressed: widget.onShowShells,
                              ),
                            ],
                            const SizedBox(width: Spacing.xs),
                            TerminalIconActionButton(
                              tooltip: l10n.terminalExpandAction,
                              iosIcon: CupertinoIcons.fullscreen,
                              materialIcon: Icons.fullscreen_rounded,
                              compact: true,
                              onPressed: widget.terminalSupported
                                  ? widget.onOpenFullscreen
                                  : null,
                            ),
                          ],
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: widget.fullscreen
                ? _buildFullscreenPlaceholder(l10n)
                : TerminalConsoleSurface(
                    terminal: widget.terminal,
                    controller: widget.terminalController,
                    connected: connectionState.isConnected,
                    overlayLoading: serversState == TerminalListState.loading,
                    onOverlayRetry: serversState == TerminalListState.failed
                        ? widget.onRetryServers
                        : null,
                    overlayMessage: widget.noServersConfigured
                        ? l10n.terminalNoServersConfigured
                        : serversState == TerminalListState.failed
                        ? l10n.errorMessage
                        : selectedServer == null
                        ? l10n.terminalSelectServer
                        : !widget.terminalSupported
                        ? l10n.terminalFeatureDisabled
                        : null,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildFullscreenPlaceholder(AppLocalizations l10n) {
    final theme = context.conduitTheme;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(
        bottom: Radius.circular(AppBorderRadius.standard),
      ),
      child: SizedBox.expand(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpenFullscreen,
          child: ColoredBox(
            color: theme.codeBackground,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(Spacing.lg),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      UiUtils.platformIcon(
                        ios: CupertinoIcons.fullscreen,
                        android: Icons.fullscreen_rounded,
                      ),
                      color: theme.codeText,
                      size: IconSize.medium,
                    ),
                    const SizedBox(height: Spacing.sm),
                    Text(
                      l10n.terminalReopenFullscreen,
                      textAlign: TextAlign.center,
                      style: AppTypography.bodyMediumStyle.copyWith(
                        color: theme.codeText,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPortsToggleHeader(AppLocalizations l10n) {
    final theme = context.conduitTheme;
    final labelStyle = AppTypography.labelStyle.copyWith(
      color: theme.textSecondary,
      fontWeight: FontWeight.w700,
    );

    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _portsCollapsed = !_portsCollapsed),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
          child: Row(
            children: [
              Icon(
                _portsCollapsed
                    ? Icons.chevron_right_rounded
                    : Icons.expand_more_rounded,
                size: IconSize.medium,
                color: theme.iconSecondary,
              ),
              const SizedBox(width: Spacing.xs),
              Flexible(
                child: Text(l10n.terminalPortsToggle, style: labelStyle),
              ),
              if (widget.ports.isNotEmpty) ...[
                const SizedBox(width: Spacing.xs),
                Text(
                  '(${LocaleDisplayFormatters.integer(context, widget.ports.length)})',
                  style: labelStyle.copyWith(
                    fontWeight: FontWeight.w500,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPortsSection(AppLocalizations l10n) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 180),
      child: CustomScrollView(
        key: const PageStorageKey<String>('terminal_tab_ports_scroll'),
        controller: widget.portsScrollController,
        primary: false,
        shrinkWrap: true,
        physics: platformAlwaysScrollablePhysics(context),
        slivers: [
          if (widget.portsState == TerminalListState.loading)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: Spacing.sm),
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: AdaptiveProgressIndicator(strokeWidth: 2),
                  ),
                ),
              ),
            )
          else if (widget.portsState == TerminalListState.failed)
            SliverToBoxAdapter(
              child: TerminalInfoCard(
                l10n.terminalFailedToLoadPorts,
                onRetry: widget.onRetryPorts,
              ),
            )
          else if (widget.portsState == TerminalListState.read &&
              widget.ports.isEmpty)
            SliverToBoxAdapter(child: TerminalInfoCard(l10n.terminalNoPorts))
          else if (widget.portsState == TerminalListState.read)
            DecoratedSliver(
              decoration: BoxDecoration(
                color: context.conduitTheme.surfaceContainer.withValues(
                  alpha: 0.68,
                ),
                borderRadius: BorderRadius.circular(AppBorderRadius.card),
                border: Border.all(color: context.conduitTheme.cardBorder),
              ),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _buildPortTile(
                    l10n,
                    widget.ports[index],
                    showDivider: index != widget.ports.length - 1,
                  ),
                  childCount: widget.ports.length,
                ),
              ),
            ),
          if (widget.portsNoBrowser &&
              widget.portsState == TerminalListState.read &&
              widget.ports.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.md,
                  Spacing.xs,
                  Spacing.md,
                  0,
                ),
                child: Text(
                  l10n.terminalPortsNoBrowser,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: context.conduitTheme.textSecondary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPortTile(
    AppLocalizations l10n,
    TerminalListeningPort port, {
    required bool showDivider,
  }) {
    final open = widget.onOpenPort;
    final subtitleParts = <String>[
      if (port.process != null && port.process!.trim().isNotEmpty)
        port.process!,
      if (port.pid != null) 'PID ${port.pid}',
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        border: showDivider
            ? Border(
                bottom: BorderSide(
                  color: context.conduitTheme.dividerColor,
                  width: BorderWidth.thin,
                ),
              )
            : null,
      ),
      child: UtilityRow(
        preserveTrailingSemantics: true,
        padding: const EdgeInsets.all(Spacing.md),
        onTap: open == null ? null : () => open(port),
        leading: Icon(
          UiUtils.platformIcon(
            ios: CupertinoIcons.globe,
            android: Icons.lan_outlined,
          ),
        ),
        title: 'localhost:${port.port}',
        subtitle: subtitleParts.isEmpty
            ? null
            : sanitizeUtf16(subtitleParts.join(' • ')),
        trailing: open == null
            ? null
            : TerminalIconActionButton(
                tooltip: l10n.terminalOpenInBrowserAction,
                iosIcon: CupertinoIcons.arrow_up_right,
                materialIcon: Icons.open_in_new_rounded,
                onPressed: () => open(port),
              ),
      ),
    );
  }
}

/// Ends a running shell, in the list of them.
class TerminalEndShellButton extends StatelessWidget {
  const TerminalEndShellButton({required this.onPressed, super.key});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TerminalIconActionButton(
    tooltip: AppLocalizations.of(context)!.terminalEndShell,
    iosIcon: CupertinoIcons.stop_circle,
    materialIcon: Icons.stop_circle_outlined,
    onPressed: onPressed,
  );
}
