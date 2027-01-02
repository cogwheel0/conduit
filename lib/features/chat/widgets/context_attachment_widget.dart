import 'package:conduit/features/chat/providers/message_box_providers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit/l10n/app_localizations.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/horizontal_gesture_ownership.dart';
import '../../../shared/widgets/horizontal_overflow_fade.dart';
import 'attachment_chip.dart';
import 'composer_under_card.dart';
import 'file_attachment_widget.dart';

import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/services/share_import.dart'
    show sharedAttachmentImportStatusProvider;

/// What a message box holds beside its words, under one heading: files, then
/// web pages, notes and knowledge. While a card waits, a row of chips stands for
/// them, and their own height still counts to the page.
class ComposerAttachments extends ConsumerWidget {
  const ComposerAttachments({super.key, this.gap = 0});

  /// What it leaves free below, where there is anything.
  final double gap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final files = ref.watch(boxFilesProvider);
    final pages = ref.watch(boxContextProvider);
    final toCome = sharedFilesToCome(ref) > 0;
    final any = toCome || files.isNotEmpty || pages.isNotEmpty;
    final flat = any && UnderWaitingCard.of(context);
    return SizedBox(
      width: double.infinity,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AttachedHeight(
            offstage: flat,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const FileAttachmentWidget(),
                const ContextAttachmentWidget(),
                if (any) SizedBox(height: gap),
              ],
            ),
          ),
          if (flat)
            Padding(
              padding: EdgeInsets.only(top: Spacing.sm, bottom: gap),
              child: HorizontalOverflowFade(
                child: HorizontalScrollGestureBoundary(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
                    child: Row(
                      spacing: Spacing.sm,
                      children: [
                        if (toCome)
                          AttachmentChip(
                            leading: ConduitLoading.inline(
                              size: IconSize.sm,
                              color: context.conduitTheme.iconSecondary,
                            ),
                            label: AppLocalizations.of(context)!.attachments,
                          ),
                        for (final file in files)
                          FileAttachmentChip(fileState: file),
                        for (final page in pages) _PageChip(page: page),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class ContextAttachmentWidget extends ConsumerWidget {
  const ContextAttachmentWidget({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attachments = ref.watch(boxContextProvider);
    if (attachments.isEmpty) return const SizedBox.shrink();

    final underFiles =
        ref.watch(boxFilesProvider.select((files) => files.isNotEmpty)) ||
        ref.watch(
          sharedAttachmentImportStatusProvider.select(
            (status) => status.hasPlaceholders,
          ),
        );
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Spacing.md, Spacing.sm, Spacing.md, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!underFiles) ...[
            Text(
              l10n.attachments,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: Spacing.sm),
          ],
          Wrap(
            spacing: Spacing.sm,
            runSpacing: Spacing.sm,
            children: [
              for (final attachment in attachments) _PageChip(page: attachment),
            ],
          ),
        ],
      ),
    );
  }
}

class _PageChip extends ConsumerWidget {
  const _PageChip({required this.page});

  final ChatContextAttachment page;

  @override
  Widget build(BuildContext context, WidgetRef ref) => AttachmentChip(
    leading: Icon(
      _iconForType(page.type),
      size: 18,
      color: context.conduitTheme.textSecondary,
    ),
    label: page.displayName,
    onDeleted: () =>
        ref.read(contextAttachmentsProvider.notifier).remove(page.id),
  );

  IconData _iconForType(ChatContextAttachmentType type) {
    switch (type) {
      case ChatContextAttachmentType.web:
        return Icons.public;
      case ChatContextAttachmentType.youtube:
        return Icons.play_circle_outline;
      case ChatContextAttachmentType.knowledge:
        return Icons.folder_outlined;
      case ChatContextAttachmentType.note:
        return Icons.sticky_note_2_outlined;
    }
  }
}
