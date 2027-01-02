import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/file_type_utils.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/modal_safe_area.dart';
import '../../../shared/widgets/sheet_column.dart';
import '../../../shared/widgets/sheet_handle.dart';
import '../../../shared/widgets/themed_sheets.dart';

/// Has the user pick one of the account's files on the server: in the iPhone's
/// own list, or in [ServerFilePickerSheet], which also says that there are
/// none or that they could not be read.
///
/// [sayInstead] says that where the sheet would not be seen, and answers
/// whether it did.
Future<void> showServerFilePicker(
  BuildContext context, {
  required ValueChanged<FileInfo> onSelected,
  bool Function(String message)? sayInstead,
}) async {
  if (PlatformUiCapabilities.isIOS) {
    final l10n = AppLocalizations.of(context)!;
    var nothing = l10n.noItemsToDisplay;
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      forgetFailure(container, userFilesProvider);
      final files = await readFirstAnswer(container, userFilesProvider);
      if (!context.mounted) return;
      if (files.isNotEmpty) {
        // From the top view controller: over the native chat page too.
        final selectedId = await NativeSheetBridge.instance
            .presentOptionsSelector(
              title: l10n.files,
              options: [
                for (final file in files)
                  NativeSheetOptionConfig(
                    id: file.id,
                    label: file.displayName,
                    subtitle: file.filename,
                    sfSymbol: 'doc',
                  ),
              ],
              rethrowErrors: true,
            );
        if (selectedId == null || !context.mounted) return;
        final picked = files.where((file) => file.id == selectedId).firstOrNull;
        if (picked != null) onSelected(picked);
        return;
      }
    } catch (_) {
      if (!context.mounted) return;
      nothing = l10n.failedToLoadFiles;
    }
    if (sayInstead?.call(nothing) ?? false) return;
  }
  await ThemedSheets.showCustom<void>(
    context: context,
    routeSettings: const ClosesForChat(),
    isScrollControlled: true,
    builder: (_) => ServerFilePickerSheet(onSelected: onSelected),
  );
}

/// Bottom sheet for attaching files that already exist on the server.
class ServerFilePickerSheet extends ConsumerStatefulWidget {
  const ServerFilePickerSheet({super.key, required this.onSelected});

  final ValueChanged<FileInfo> onSelected;

  @override
  ConsumerState<ServerFilePickerSheet> createState() =>
      _ServerFilePickerSheetState();
}

class _ServerFilePickerSheetState extends ConsumerState<ServerFilePickerSheet> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;
  String _query = '';

  /// The query Retry was pressed for, until that is answered.
  String? _retrying;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => _query = value.trim());
    });
  }

  Future<void> _refreshFiles() async {
    if (_query.isEmpty) {
      await ref.read(userFilesProvider.notifier).refresh();
      return;
    }

    final container = ProviderScope.containerOf(context, listen: false);
    final search = searchUserFilesProvider(_query);
    ref.invalidate(search);
    try {
      await readFirstAnswer(container, search);
    } on Object {
      // The sheet says so.
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final filesAsync = _query.isEmpty
        ? ref.watch(userFilesProvider)
        : ref.watch(searchUserFilesProvider(_query));

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: sheetOpenSize(context, 0.78, full: 0.92),
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (_, scrollController) {
        return Container(
          decoration: BoxDecoration(
            color: theme.surfaceBackground,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(AppBorderRadius.bottomSheet),
            ),
            border: Border.all(
              color: theme.dividerColor,
              width: BorderWidth.thin,
            ),
            boxShadow: ConduitShadows.modal(context),
          ),
          child: ModalSheetSafeArea(
            padding: const EdgeInsets.fromLTRB(
              Spacing.md,
              Spacing.xs,
              Spacing.md,
              0,
            ),
            child: SheetColumn.draggable(
              controller: scrollController,
              header: [
                const SheetHandle(),
                const SizedBox(height: Spacing.sm),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    // Named like the attach tile that opens it.
                    l10n.composerAttachServerFiles,
                    style: AppTypography.bodyLargeStyle.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: Spacing.sm),
                ConduitGlassSearchField(
                  controller: _searchController,
                  hintText: l10n.searchFiles,
                  onChanged: _onSearchChanged,
                  query: _query,
                  onClear: () {
                    _searchController.clear();
                    _onSearchChanged('');
                  },
                ),
                const SizedBox(height: Spacing.sm),
              ],
              body: (controller) => filesAsync.whenRead(
                retryPressed: _retrying == _query,
                data: (files) {
                  if (files.isEmpty) {
                    return Center(
                      child: Text(
                        l10n.noItemsToDisplay,
                        textAlign: TextAlign.center,
                        style: AppTypography.bodySmallStyle.copyWith(
                          color: theme.textSecondary,
                        ),
                      ),
                    );
                  }

                  return RefreshIndicator.adaptive(
                    onRefresh: () {
                      ConduitHaptics.lightImpact();
                      return _refreshFiles();
                    },
                    child: Builder(
                      builder: (context) => ListView.separated(
                        controller: controller,
                        shrinkWrap: true,
                        // While the whole sheet scrolls, the list takes no drags.
                        physics: _takesDrags(context)
                            ? const AlwaysScrollableScrollPhysics()
                            : null,
                        itemCount: files.length,
                        separatorBuilder: (_, _) =>
                            const SizedBox(height: Spacing.xs),
                        itemBuilder: (context, index) {
                          final file = files[index];
                          return _ServerFileTile(
                            file: file,
                            onTap: () {
                              Navigator.of(context).pop();
                              widget.onSelected(file);
                            },
                          );
                        },
                      ),
                    ),
                  );
                },
                loading: () => const _Loading(),
                error: (error, _) => Center(
                  child: SingleChildScrollView(
                    primary: false,
                    child: ErrorStateWidget(
                      message: l10n.failedToLoadFiles,
                      error: error,
                      onRetry: _retry,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  bool _takesDrags(BuildContext context) =>
      ScrollConfiguration.of(context).getScrollPhysics(context)
          is! NeverScrollableScrollPhysics;

  Future<void> _retry() async {
    final query = _query;
    setState(() => _retrying = query);
    await _refreshFiles();
    if (mounted && _retrying == query) setState(() => _retrying = null);
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const Center(
    child: AdaptiveProgressIndicator(strokeWidth: BorderWidth.thin),
  );
}

class _ServerFileTile extends StatelessWidget {
  const _ServerFileTile({required this.file, required this.onTap});

  final FileInfo file;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final extension = file.extension;
    final accentColor = FileTypeUtils.colorForExtension(
      extension,
      fallback: theme.accentTextOnTint,
    );
    final tint = FileTypeUtils.colorForExtension(
      extension,
      fallback: theme.buttonPrimary,
    );

    return ConduitCard(
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: tint.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(AppBorderRadius.small),
                border: Border.all(
                  color: tint.withValues(alpha: 0.18),
                  width: BorderWidth.thin,
                ),
              ),
              child: Icon(
                FileTypeUtils.iconForExtension(extension),
                color: accentColor,
                size: IconSize.md,
              ),
            ),
            const SizedBox(width: Spacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.bodyMediumStyle.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: Spacing.xxs),
                  Text(
                    _buildSubtitle(context),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: Spacing.sm),
            Icon(
              Platform.isIOS
                  ? CupertinoIcons.add_circled_solid
                  : Icons.add_circle_rounded,
              color: theme.accentText,
              size: IconSize.md,
            ),
          ],
        ),
      ),
    );
  }

  String _buildSubtitle(BuildContext context) {
    final sizeText = LocaleDisplayFormatters.bytes(context, file.size);
    final updatedText = _formatUpdatedAt(context, file.updatedAt);
    if (sizeText.isEmpty) {
      return updatedText;
    }
    return '$sizeText • $updatedText';
  }

  String _formatUpdatedAt(BuildContext context, DateTime timestamp) {
    if (DateUtils.isSameDay(DateTime.now(), timestamp)) {
      return TimeOfDay.fromDateTime(timestamp).format(context);
    }

    return MaterialLocalizations.of(context).formatShortDate(timestamp);
  }
}
