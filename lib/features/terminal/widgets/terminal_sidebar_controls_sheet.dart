import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/features/terminal/widgets/terminal_pick.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/adaptive_dropdown_field.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../models/terminal_models.dart';
import '../providers/terminal_providers.dart';
import 'terminal_section_components.dart';

const _nativeServerActionPrefix = 'server:';
const _nativeRetryServersAction = 'retry-servers';

/// Max height of the Material fallback sheet (server picker + Terminal / Files).
const _kTerminalSidebarControlsSheetMaxHeightFraction = 0.46;

/// Sidebar Terminal tab: view (console vs files) + optional server picker,
/// opened from the app bar overflow action.
///
/// On iOS uses [NativeSheetBridge] when server data is ready; otherwise falls
/// back to a Material bottom sheet. The Material sheet closes after each
/// selection.
Future<void> showTerminalSidebarControlsSheet(BuildContext context) async {
  if (Platform.isIOS) {
    try {
      final usedNative = await _tryPresentNativeTerminalSidebarControlsSheet(
        context,
      );
      if (usedNative) {
        return;
      }
    } catch (_) {
      if (!context.mounted) {
        return;
      }
    }
  }

  if (!context.mounted) {
    return;
  }

  final viewSize = MediaQuery.sizeOf(context);
  final maxSheetHeight =
      viewSize.height * _kTerminalSidebarControlsSheetMaxHeightFraction;

  await ThemedSheets.showSurface<void>(
    context: context,
    routeSettings: const ClosesForChat(),
    isScrollControlled: true,
    constraints: BoxConstraints(maxHeight: maxSheetHeight),
    padding: EdgeInsets.zero,
    builder: (_) => const TerminalSidebarControlsSheet(),
  );
}

Future<bool> _tryPresentNativeTerminalSidebarControlsSheet(
  BuildContext context,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final l10n = AppLocalizations.of(context)!;
  final folderMachine = container.read(chatFolderMachineProvider);
  final fixed = folderMachine != null && folderMachine.fixed
      ? folderMachine
      : null;

  final (:servers, :list) = terminalChoices(
    container.read(terminalAvailableServersProvider),
    container.read(terminalSelectedServerProvider),
    container.read(terminalServersRetriedProvider),
  );
  // The native sheet stays as it was opened; the other one shows how it ends,
  // with what there is to choose from meanwhile.
  if (list == TerminalListState.loading) return false;

  final failed = list == TerminalListState.failed;
  final failure = [
    NativeSheetItemConfig(
      id: 'terminal-servers-error',
      title: l10n.errorMessage,
      sfSymbol: 'exclamationmark.triangle',
      kind: NativeSheetItemKind.info,
    ),
    NativeSheetItemConfig(
      id: _nativeRetryServersAction,
      title: l10n.retry,
      sfSymbol: 'arrow.clockwise',
    ),
  ];
  if (failed && servers.isEmpty) {
    final result = await NativeSheetBridge.instance.presentSheet(
      root: NativeSheetDetailConfig(
        id: 'terminal-sidebar-controls',
        title: l10n.sidebarTerminalTab,
        maxHeightFraction: _kTerminalSidebarControlsSheetMaxHeightFraction,
        items: failure,
      ),
      rethrowErrors: true,
    );
    if (!context.mounted) return true;
    _applyNativeTerminalControlsResult(context, container, result?.actionId);
    return true;
  }

  if (servers.isEmpty) {
    await NativeSheetBridge.instance.presentSheet(
      root: NativeSheetDetailConfig(
        id: 'terminal-sidebar-controls',
        title: l10n.sidebarTerminalTab,
        maxHeightFraction: _kTerminalSidebarControlsSheetMaxHeightFraction,
        items: [
          NativeSheetItemConfig(
            id: 'terminal-no-servers',
            title: l10n.terminalNoServersConfigured,
            sfSymbol: 'exclamationmark.triangle',
            kind: NativeSheetItemKind.info,
          ),
        ],
      ),
      rethrowErrors: true,
    );
    return true;
  }

  final sections = <NativeSheetSectionConfig>[
    if (failed) NativeSheetSectionConfig(items: failure),
    if (servers.length > 1 || failed)
      NativeSheetSectionConfig(
        title: l10n.terminalSelectServer,
        items: [
          for (final s in servers)
            NativeSheetItemConfig(
              id: '$_nativeServerActionPrefix${s.actionToken}',
              title: sanitizeUtf16(s.displayName),
              subtitle: fixed != null && fixed.explainsLockOn(s)
                  ? l10n.folderMachineOnly(fixed.name)
                  : null,
              sfSymbol: s.isSystem
                  ? 'server.rack'
                  : 'chevron.left.forwardslash.chevron.right',
              disabled: fixed != null,
            ),
        ],
      ),
    NativeSheetSectionConfig(
      items: [
        NativeSheetItemConfig(
          id: 'panel-console',
          title: l10n.terminal,
          sfSymbol: 'terminal',
        ),
        NativeSheetItemConfig(
          id: 'panel-files',
          title: l10n.files,
          sfSymbol: 'folder',
        ),
      ],
    ),
  ];

  final result = await NativeSheetBridge.instance.presentSheet(
    root: NativeSheetDetailConfig(
      id: 'terminal-sidebar-controls',
      title: l10n.sidebarTerminalTab,
      maxHeightFraction: _kTerminalSidebarControlsSheetMaxHeightFraction,
      sections: sections,
    ),
    rethrowErrors: true,
  );

  if (!context.mounted) {
    return true;
  }

  _applyNativeTerminalControlsResult(context, container, result?.actionId);
  return true;
}

void _applyNativeTerminalControlsResult(
  BuildContext context,
  ProviderContainer container,
  String? actionId,
) {
  if (actionId == null || actionId.isEmpty) {
    return;
  }
  if (actionId == _nativeRetryServersAction) {
    container.read(terminalSelectionControllerProvider).retryAvailableServers();
    return;
  }
  if (actionId.startsWith(_nativeServerActionPrefix)) {
    final servers = container
        .read(terminalAvailableServersProvider)
        .asData
        ?.value;
    if (servers == null ||
        container.read(chatFolderMachineProvider)?.fixed == true) {
      return;
    }
    final server = terminalForAction(
      servers,
      actionId.substring(_nativeServerActionPrefix.length),
    );
    if (server != null) {
      unawaited(
        sayTerminalPickRefused(
          context,
          container.read(terminalSelectionControllerProvider).select(server),
        ),
      );
    }
    return;
  }
  if (actionId == 'panel-console') {
    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.console);
    return;
  }
  if (actionId == 'panel-files') {
    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.files);
  }
}

class TerminalSidebarControlsSheet extends ConsumerWidget {
  const TerminalSidebarControlsSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final panel = ref.watch(terminalSidebarPanelProvider);
    final selectedAsync = ref.watch(terminalSelectedServerProvider);
    final (:servers, :list) = terminalChoices(
      ref.watch(terminalAvailableServersProvider),
      selectedAsync,
      ref.watch(terminalServersRetriedProvider),
    );
    final selectedServer = selectedAsync.asData?.value;
    final controller = ref.read(terminalSelectionControllerProvider);
    final folderMachine = ref.watch(chatFolderMachineProvider);
    final fixed = folderMachine != null && folderMachine.fixed
        ? folderMachine
        : null;

    final showServerPicker =
        list != TerminalListState.read || servers.length != 1;

    void closeSheet() {
      if (context.mounted) {
        Navigator.of(context).maybePop();
      }
    }

    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        physics: const ClampingScrollPhysics(),
        padding: const EdgeInsets.only(bottom: Spacing.sm),
        children: [
          if (showServerPicker) ...[
            Padding(
              padding: const EdgeInsets.only(
                top: Spacing.md,
                bottom: Spacing.lg,
                left: Spacing.lg,
                right: Spacing.lg,
              ),
              child: Center(
                child: _ServerDropdownBlock(
                  l10n: l10n,
                  theme: theme,
                  list: list,
                  onRetry: controller.retryAvailableServers,
                  servers: servers,
                  selectedServer: selectedServer,
                  fixedNote: fixed == null
                      ? null
                      : l10n.folderMachineOnly(fixed.name),
                  onChanged: (id) {
                    final server = servers.firstWhere(
                      (s) => s.selectionId == id,
                    );
                    unawaited(
                      sayTerminalPickRefused(
                        context,
                        controller.select(server),
                      ),
                    );
                    closeSheet();
                  },
                ),
              ),
            ),
            const Divider(height: 1),
          ],
          for (final (view, icon, name) in [
            (
              TerminalSidebarPanel.console,
              Icons.terminal_rounded,
              l10n.terminal,
            ),
            (TerminalSidebarPanel.files, Icons.folder_outlined, l10n.files),
          ])
            AdaptiveListTile(
              backgroundColor: Colors.transparent,
              hideBottomDivider: true,
              leading: Icon(icon),
              title: Text(
                name,
                style: theme.bodyLarge?.copyWith(color: theme.textPrimary),
              ),
              trailing: panel == view
                  ? Icon(Icons.check_rounded, color: theme.accentText)
                  : null,
              onTap: () {
                ref.read(terminalSidebarPanelProvider.notifier).setPanel(view);
                closeSheet();
              },
            ),
        ],
      ),
    );
  }
}

class _ServerDropdownBlock extends StatelessWidget {
  const _ServerDropdownBlock({
    required this.l10n,
    required this.theme,
    required this.list,
    required this.onRetry,
    required this.servers,
    required this.selectedServer,
    required this.onChanged,
    this.fixedNote,
  });

  final AppLocalizations l10n;
  final ConduitThemeExtension theme;

  /// How reading the list stands, of which a part may be in [servers].
  final TerminalListState list;
  final VoidCallback onRetry;
  final List<TerminalServerInfo> servers;
  final TerminalServerInfo? selectedServer;
  final ValueChanged<String> onChanged;

  /// Why no other server can be chosen: the chat's folder fixes its machine.
  final String? fixedNote;

  @override
  Widget build(BuildContext context) {
    final missing = switch (list) {
      TerminalListState.loading => const Padding(
        padding: EdgeInsets.symmetric(vertical: Spacing.md),
        child: Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: AdaptiveProgressIndicator(strokeWidth: 2),
          ),
        ),
      ),
      TerminalListState.failed => TerminalInfoCard(
        l10n.errorMessage,
        onRetry: onRetry,
      ),
      TerminalListState.read || TerminalListState.unread => null,
    };
    if (missing != null && servers.isEmpty) return missing;

    if (servers.isEmpty) {
      return Text(
        l10n.terminalNoServersConfigured,
        textAlign: TextAlign.center,
        style: AppTypography.bodySmallStyle.copyWith(
          color: theme.textSecondary,
        ),
      );
    }

    final textStyle = AppTypography.titleSmallStyle.copyWith(
      color: theme.textPrimary,
    );

    final picker = AdaptiveDropdownField<String?>(
      value: selectedServer?.selectionId,
      decoration: InputDecoration(
        hintText: l10n.terminalSelectServer,
        helperText: fixedNote,
        border: InputBorder.none,
      ),
      textStyle: textStyle,
      options: [
        for (final server in servers)
          AdaptiveDropdownOption<String?>(
            value: server.selectionId,
            label: sanitizeUtf16(server.displayName),
          ),
      ],
      onChanged: fixedNote != null
          ? null
          : (next) {
              if (next != null) {
                onChanged(next);
              }
            },
    );
    return missing == null
        ? picker
        : Column(mainAxisSize: MainAxisSize.min, children: [picker, missing]);
  }
}
