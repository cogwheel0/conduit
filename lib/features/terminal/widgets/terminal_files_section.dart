import 'dart:async';

import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../shared/services/raster_media_policy.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/utility_components.dart';
import '../controllers/terminal_coordinator.dart';
import '../models/terminal_models.dart';
import '../services/terminal_service.dart';
import 'html_file_preview.dart';
import 'long_terminal_text.dart';
import 'terminal_section_components.dart';

class TerminalFilesSection extends StatelessWidget {
  const TerminalFilesSection({
    required this.coordinator,
    required this.scrollController,
    required this.selectedServer,
    required this.currentPath,
    required this.entries,
    required this.noServersConfigured,
    required this.serversState,
    required this.onRetryServers,
    required this.state,
    this.searching = false,
    super.key,
  });

  final TerminalCoordinator coordinator;
  final ScrollController scrollController;
  final TerminalServerInfo? selectedServer;
  final String currentPath;
  final List<TerminalFileEntry> entries;
  final bool noServersConfigured;

  /// Whether no [selectedServer] means that none is selected.
  final TerminalListState serversState;
  final VoidCallback onRetryServers;
  final TerminalListState state;

  /// Whether [entries] are only those a search left.
  final bool searching;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final filesLabelStyle = AppTypography.labelStyle.copyWith(
      color: theme.textSecondary,
      fontWeight: FontWeight.w700,
    );

    return CustomScrollView(
      key: const PageStorageKey<String>('terminal_tab_files_scroll'),
      controller: scrollController,
      primary: false,
      physics: platformAlwaysScrollablePhysics(context),
      slivers: [
        SliverToBoxAdapter(
          child: SizedBox(height: sidebarTabContentTopPadding(context)),
        ),
        SliverToBoxAdapter(child: _buildPathCard(context, l10n)),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.md)),
        SliverToBoxAdapter(child: Text(l10n.files, style: filesLabelStyle)),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
        if (state == TerminalListState.loading ||
            selectedServer == null && serversState == TerminalListState.loading)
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
        else if (selectedServer == null &&
            serversState == TerminalListState.failed)
          SliverToBoxAdapter(
            child: TerminalInfoCard(l10n.errorMessage, onRetry: onRetryServers),
          )
        else if (selectedServer == null)
          SliverToBoxAdapter(
            child: TerminalInfoCard(
              noServersConfigured
                  ? l10n.terminalNoServersConfigured
                  : l10n.terminalSelectServer,
            ),
          )
        else if (state == TerminalListState.failed)
          SliverToBoxAdapter(
            child: TerminalInfoCard(
              l10n.terminalFailedToLoadFiles,
              onRetry: () => unawaited(coordinator.reloadBrowser()),
            ),
          )
        else if (state == TerminalListState.read && entries.isEmpty)
          SliverToBoxAdapter(
            child: TerminalInfoCard(
              searching ? l10n.noResults : l10n.terminalNoFiles,
            ),
          )
        else if (state == TerminalListState.read)
          DecoratedSliver(
            decoration: BoxDecoration(
              color: theme.surfaceContainer.withValues(alpha: 0.68),
              borderRadius: BorderRadius.circular(AppBorderRadius.card),
              border: Border.all(color: theme.cardBorder),
            ),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) => _buildEntryTile(
                  context,
                  l10n,
                  entries[index],
                  showDivider: index != entries.length - 1,
                ),
                childCount: entries.length,
              ),
            ),
          ),
        SliverToBoxAdapter(
          child: SizedBox(height: sidebarTabContentBottomPadding(context)),
        ),
      ],
    );
  }

  Widget _buildPathCard(BuildContext context, AppLocalizations l10n) {
    final theme = context.conduitTheme;
    final pathStyle = AppTypography.codeStyle.copyWith(color: theme.codeText);
    final canInteract = selectedServer != null;
    final parentPath = parentTerminalPath(currentPath);
    final canGoUp = canInteract && parentPath != currentPath;

    return InsetGroupedSection(
      padding: const EdgeInsets.all(Spacing.md),
      color: theme.groupedSurfaceOnPage,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          TerminalIconActionButton(
            tooltip: l10n.back,
            iosIcon: CupertinoIcons.arrow_up,
            materialIcon: Icons.arrow_upward_rounded,
            onPressed: canGoUp
                ? () => coordinator.navigateTo(parentPath)
                : null,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.terminalCurrentPathLabel,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textSecondary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: Spacing.xs),
                // A path not shown as it is would be copied as another one.
                if (undisguisedName(currentPath) case final shown
                    when shown != currentPath)
                  Text(sanitizeUtf16(shown), style: pathStyle)
                else
                  SelectableText(
                    sanitizeUtf16(currentPath),
                    magnifierConfiguration:
                        nativeIosTextMagnifierConfiguration,
                    style: pathStyle,
                    contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
                  ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.xs),
          if (canInteract)
            AdaptiveTooltip(
              message: l10n.more,
              excludeFromSemantics: true,
              child: AdaptivePopupMenuButton.icon<String>(
                semanticLabel: l10n.more,
                icon: conduitAdaptivePopupMenuIcon(
                  iosSymbol: 'ellipsis',
                  materialIcon: Icons.more_horiz_rounded,
                ),
                items: _buildPathDirectoryMenuItems(l10n),
                onSelected: (_, selected) =>
                    _handlePathAction(context, l10n, selected.value),
                buttonStyle: conduitSupportsNativeGlass()
                    ? PopupButtonStyle.glass
                    : PopupButtonStyle.plain,
                tint: theme.iconSecondary,
                size: TouchTarget.medium,
              ),
            )
          else
            SizedBox(width: TouchTarget.medium, height: TouchTarget.medium),
        ],
      ),
    );
  }

  Future<void> _handlePathAction(
    BuildContext context,
    AppLocalizations l10n,
    String? action,
  ) async {
    final operationContext = coordinator.captureOperationContext();
    if (operationContext == null) return;
    switch (action) {
      case 'upload':
        await coordinator.pickAndUploadFile(operationContext);
      case 'new-folder':
        final folderName = await ThemedDialogs.promptTextInput(
          context,
          title: l10n.newFolder,
          hintText: l10n.terminalFolderNameHint,
        );
        if (folderName != null && context.mounted) {
          await coordinator.createFolder(operationContext, folderName);
        }
      case 'home':
        await coordinator.navigateTo('/');
      case 'refresh':
        await coordinator.reloadBrowser();
      case null:
        return;
    }
  }

  Widget _buildEntryTile(
    BuildContext context,
    AppLocalizations l10n,
    TerminalFileEntry entry, {
    required bool showDivider,
  }) {
    final subtitle = entry.isDirectory
        ? undisguisedName(entry.path)
        : [
            if (entry.size != null)
              LocaleDisplayFormatters.bytes(context, entry.size!),
            if (entry.modifiedAt != null)
              MaterialLocalizations.of(context)
                  .formatShortDate(entry.modifiedAt!),
          ].join(' • ');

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
        onTap: () => _openEntry(context, entry),
        leading: Icon(
          entry.isDirectory
              ? UiUtils.folderIcon
              : UiUtils.platformIcon(
                  ios: CupertinoIcons.doc,
                  android: Icons.insert_drive_file_outlined,
                ),
        ),
        title: sanitizeUtf16(entry.displayName),
        subtitle: subtitle.isEmpty ? null : sanitizeUtf16(subtitle),
        trailing: AdaptiveTooltip(
          message: l10n.more,
          excludeFromSemantics: true,
          child: AdaptivePopupMenuButton.icon<String>(
            semanticLabel: l10n.more,
            icon: conduitAdaptivePopupMenuIcon(
              iosSymbol: 'ellipsis',
              materialIcon: Icons.more_horiz_rounded,
            ),
            items: _buildEntryMenuItems(l10n, entry),
            onSelected: (_, selected) =>
                _handleEntryAction(context, l10n, entry, selected.value),
            buttonStyle: conduitSupportsNativeGlass()
                ? PopupButtonStyle.glass
                : PopupButtonStyle.plain,
            size: TouchTarget.medium,
          ),
        ),
      ),
    );
  }

  Future<void> _openEntry(BuildContext context, TerminalFileEntry entry) async {
    if (entry.isDirectory) {
      await coordinator.navigateTo(entry.path);
      return;
    }
    await showTerminalFilePreview(context, coordinator, entry);
  }

  Future<void> _handleEntryAction(
    BuildContext context,
    AppLocalizations l10n,
    TerminalFileEntry entry,
    String? action,
  ) async {
    final operationContext = coordinator.captureOperationContext();
    if (operationContext == null) return;
    switch (action) {
      case 'download':
        await coordinator.downloadEntry(operationContext, entry);
      case 'rename':
        final newName = await ThemedDialogs.promptTextInput(
          context,
          title: l10n.rename,
          hintText: l10n.rename,
          initialValue: sanitizeUtf16(entry.name),
        );
        if (newName != null && context.mounted) {
          await coordinator.renameEntry(operationContext, entry, newName);
        }
      case 'delete':
        final confirmed = await ThemedDialogs.confirm(
          context,
          title: l10n.delete,
          message: sanitizeUtf16(
            spelledOutName(entry.name.trim().isEmpty ? entry.path : entry.name),
          ),
          isDestructive: true,
        );
        if (confirmed && context.mounted) {
          await coordinator.deleteEntry(operationContext, entry);
        }
      case null:
        return;
    }
  }

  List<AdaptivePopupMenuEntry> _buildPathDirectoryMenuItems(
    AppLocalizations l10n,
  ) {
    return [
      AdaptivePopupMenuItem<String>(
        value: 'upload',
        label: l10n.terminalUploadAction,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'arrow.up.doc',
          materialIcon: Icons.upload_file_rounded,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'new-folder',
        label: l10n.newFolder,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'folder.badge.plus',
          materialIcon: Icons.create_new_folder_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'home',
        label: l10n.terminalHomeAction,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'house',
          materialIcon: Icons.home_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'refresh',
        label: l10n.retry,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'arrow.clockwise',
          materialIcon: Icons.refresh_rounded,
        ),
      ),
    ];
  }

  List<AdaptivePopupMenuEntry> _buildEntryMenuItems(
    AppLocalizations l10n,
    TerminalFileEntry entry,
  ) {
    return [
      if (!entry.isDirectory)
        AdaptivePopupMenuItem<String>(
          value: 'download',
          label: l10n.download,
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'square.and.arrow.down',
            materialIcon: Icons.download_outlined,
          ),
        ),
      AdaptivePopupMenuItem<String>(
        value: 'rename',
        label: l10n.rename,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'pencil',
          materialIcon: Icons.edit_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'delete',
        label: l10n.delete,
        isDestructive: true,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'trash',
          materialIcon: Icons.delete_outline,
        ),
      ),
    ];
  }
}

Future<void> showTerminalFilePreview(
  BuildContext context,
  TerminalCoordinator coordinator,
  TerminalFileEntry entry, {
  int? page,
  bool Function()? isCurrent,
  void Function(ModalRoute<dynamic> route)? onShown,
}) async {
  final operationContext = coordinator.captureOperationContext();
  if (operationContext == null) return;
  final preview = await coordinator.readEntry(operationContext, entry);
  if (preview == null || !context.mounted || isCurrent?.call() == false) {
    return;
  }
  // The file previewed: a tool may have named it by its name alone, and the
  // session's folder may be another by then.
  final read = TerminalFileEntry(
    name: entry.name,
    path: preview.path ?? entry.path,
    isDirectory: false,
  );
  await showTerminalFileDialog(
    context,
    title: entry.displayName,
    preview: preview,
    page: page,
    onDownload: () => coordinator.downloadEntry(operationContext, read),
    onShown: onShown,
  );
}

/// Shows [preview], a terminal's file already read. [path] says where the
/// file is, for one the person did not pick from the list themselves.
Future<void> showTerminalFileDialog(
  BuildContext context, {
  required String title,
  required TerminalFileReadResult preview,
  required VoidCallback onDownload,
  String? path,
  int? page,
  void Function(ModalRoute<dynamic> route)? onShown,
}) async {
  final l10n = AppLocalizations.of(context)!;

  final navigator = Navigator.of(context, rootNavigator: true);
  if (!navigator.mounted) return;
  final route = DialogRoute<void>(
    context: context,
    // An HTML file is a page that can be in use.
    settings: _isHtml(preview) ? null : const ClosesForChat(),
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (dialogContext) {
      return ThemedDialogs.buildBase(
        context: dialogContext,
        title: sanitizeUtf16(undisguisedName(title)),
        // Any text size or a phone on its side: the whole scrolls.
        scrollable:
            path != null ||
            _isHtml(preview) ||
            (preview.text?.length ?? 0) > kLongTerminalText,
        content: path == null
            ? _terminalPreviewContent(dialogContext, l10n, preview, page: page)
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sanitizeUtf16(undisguisedName(path)),
                    textDirection: TextDirection.ltr,
                    style: AppTypography.codeStyle.copyWith(
                      color: dialogContext.conduitTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: Spacing.sm),
                  _terminalPreviewContent(
                    dialogContext,
                    l10n,
                    preview,
                    page: page,
                  ),
                ],
              ),
        actions: [
          ConduitTextButton(
            text: l10n.close,
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
          ConduitTextButton(
            text: l10n.download,
            onPressed: () {
              Navigator.of(dialogContext).pop();
              onDownload();
            },
            isPrimary: true,
          ),
        ],
      );
    },
  );
  onShown?.call(route);
  await navigator.push(route);
}

bool _isHtml(TerminalFileReadResult preview) =>
    preview.isText &&
    isHtmlFile(name: preview.fileName, contentType: preview.contentType);

Widget _terminalPreviewContent(
  BuildContext context,
  AppLocalizations l10n,
  TerminalFileReadResult preview, {
  int? page,
}) {
  final theme = context.conduitTheme;
  if (preview.contentType.split(';').first == 'application/pdf' &&
      preview.bytes != null) {
    return SizedBox(
      width: 520,
      height: 360,
      child: PdfViewer(
        PdfDocumentRefData(
          preview.bytes!,
          sourceName: preview.fileName,
          // A fresh read is a new file revision, even at the same server/path.
          key: PdfDocumentRefKey(preview.fileName, [preview.bytes!]),
        ),
        initialPageNumber: page != null && page > 0 ? page : 1,
        params: const PdfViewerParams(
          buildContextMenu: AdaptiveDocumentSelectionMenu.pdf,
        ),
      ),
    );
  }
  if (preview.isText) {
    final text = preview.text ?? '';
    final source = text.length > kLongTerminalText
        ? LongTerminalText(text: text)
        : SizedBox(
            width: 520,
            height: 360,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.codeBackground,
                borderRadius: BorderRadius.circular(AppBorderRadius.standard),
                border: Border.all(color: theme.codeBorder),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(Spacing.md),
                child: SelectableText(
                  sanitizeUtf16(text),
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  style: AppTypography.codeStyle.copyWith(
                    color: theme.codeText,
                  ),
                  contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
                ),
              ),
            ),
          );
    return _isHtml(preview)
        ? HtmlFilePreview(html: preview.text!, source: source)
        : source;
  }

  if (preview.isImage && preview.bytes != null) {
    final decodeTarget = RasterMediaPolicy.forBox(
      context,
      profile: RasterDecodeProfile.inline,
      logicalWidth: 520,
      logicalHeight: 360,
    );
    return SizedBox(
      width: 520,
      height: 360,
      child: InteractiveViewer(
        child: Image(
          image: RasterMediaPolicy.resizeProvider(
            MemoryImage(preview.bytes!),
            decodeTarget,
          ),
          fit: BoxFit.contain,
          // A drawing (SVG), or a picture no decoder here knows.
          errorBuilder: (_, _, _) =>
              Center(child: _previewUnavailable(l10n, theme)),
        ),
      ),
    );
  }

  return SizedBox(width: 420, child: _previewUnavailable(l10n, theme));
}

Widget _previewUnavailable(
  AppLocalizations l10n,
  ConduitThemeExtension theme,
) => Text(
  l10n.terminalPreviewUnavailable,
  style: AppTypography.bodyMediumStyle.copyWith(color: theme.textSecondary),
);
