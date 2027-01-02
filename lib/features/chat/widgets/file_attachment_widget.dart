import 'package:conduit/features/chat/providers/message_box_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../shared/utils/file_refusal_text.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/locale_display_formatters.dart';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dart:async';
import 'dart:math' as math;
import 'dart:io' show File, Platform;

import 'package:conduit/l10n/app_localizations.dart';

import '../services/file_attachment_service.dart';
import 'attachment_chip.dart';
import '../../../platform/share_receiver_service.dart';
import '../../../core/services/media_upload_controller.dart';
import '../../../shared/services/raster_media_policy.dart';

import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/horizontal_gesture_ownership.dart';
import '../../../shared/widgets/horizontal_overflow_fade.dart';

const Set<String> _previewableImageExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
};

const double _fileAttachmentCardWidth = 140;
const double _fileAttachmentPreviewAspectRatio = 4 / 3;
const double _fileAttachmentPreviewWidth =
    _fileAttachmentCardWidth - (Spacing.sm * 2);
const double _fileAttachmentPreviewHeight =
    _fileAttachmentPreviewWidth / _fileAttachmentPreviewAspectRatio;

const double _fileAttachmentFailureMaxHeight = 120;

/// How many shared files are still being read, for the message box.
int sharedFilesToCome(WidgetRef ref) {
  final status = ref.watch(sharedAttachmentImportStatusProvider);
  return status.hasPlaceholders
      ? math.max(
          0,
          status.expectedFileCount - ref.watch(boxFilesProvider).length,
        )
      : 0;
}

class FileAttachmentWidget extends ConsumerWidget {
  const FileAttachmentWidget({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attachedFiles = ref.watch(boxFilesProvider);
    final placeholderCount = sharedFilesToCome(ref);

    if (attachedFiles.isEmpty && placeholderCount == 0) {
      return const SizedBox.shrink();
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(Spacing.md, Spacing.sm, Spacing.md, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            AppLocalizations.of(context)!.attachments,
            style: AppTypography.labelMediumStyle.copyWith(
              color: context.conduitTheme.textSecondary.withValues(alpha: 0.7),
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: Spacing.sm),
          HorizontalOverflowFade(
            child: HorizontalScrollGestureBoundary(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var index = 0; index < placeholderCount; index++)
                      const Padding(
                        padding: EdgeInsets.only(right: Spacing.sm),
                        child: _FileAttachmentSkeletonCard(),
                      ),
                    for (final fileState in attachedFiles)
                      Padding(
                        padding: const EdgeInsets.only(right: Spacing.sm),
                        child: _FileAttachmentCard(fileState: fileState),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _statusIcon(BuildContext context, FileUploadState fileState) {
  switch (fileState.status) {
    case FileUploadStatus.pending:
      return Icon(
        Platform.isIOS ? CupertinoIcons.clock : Icons.schedule,
        size: IconSize.sm,
        color: context.conduitTheme.iconSecondary,
      );
    case FileUploadStatus.uploading:
      return ConduitLoading.inline(
        size: IconSize.sm,
        color: context.conduitTheme.iconSecondary,
      );
    case FileUploadStatus.completed:
      return Icon(
        Platform.isIOS
            ? CupertinoIcons.checkmark_circle_fill
            : Icons.check_circle,
        size: IconSize.sm,
        color: context.conduitTheme.success,
      );
    case FileUploadStatus.failed:
      return Icon(
        Platform.isIOS
            ? CupertinoIcons.exclamationmark_circle_fill
            : Icons.error,
        size: IconSize.sm,
        color: context.conduitTheme.error,
      );
  }
}

void _removeAttachment(WidgetRef ref, FileUploadState fileState) {
  // Controller removes the UI state synchronously, then retires any local
  // queue/staging owner behind its durable and same-path generation fences.
  unawaited(
    ref
        .read(mediaUploadControllerProvider)
        .removeAttachment(fileState.file.path)
        .catchError((Object error, StackTrace stackTrace) {
          DebugLogger.error(
            'cancel-upload-failed',
            scope: 'chat/attachment',
            stackTrace: stackTrace,
            data: {
              'fileName': fileState.fileName,
              'errorType': error.runtimeType.toString(),
            },
          );
        }),
  );
}

/// A file in one line, where there is no room for its tile. Why it failed is only
/// spoken; its tile shows it.
class FileAttachmentChip extends ConsumerWidget {
  const FileAttachmentChip({super.key, required this.fileState});

  final FileUploadState fileState;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final failure = fileState.status == FileUploadStatus.failed
        ? failedFileWords(AppLocalizations.of(context)!, fileState).words
        : null;
    return AttachmentChip(
      leading: _statusIcon(context, fileState),
      label: fileState.fileName,
      semanticLabel: failure == null ? null : '${fileState.fileName}, $failure',
      onDeleted: () => _removeAttachment(ref, fileState),
    );
  }
}

class _FileAttachmentCard extends ConsumerWidget {
  final FileUploadState fileState;

  const _FileAttachmentCard({required this.fileState});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bool canPreview = _canPreviewImage();
    final Widget removeButton = _buildRemoveButton(context, ref);

    return Container(
      width: _fileAttachmentCardWidth,
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: context.conduitTheme.cardBackground,
        borderRadius: BorderRadius.circular(AppBorderRadius.small),
        border: Border.all(
          color: _getBorderColor(fileState.status, context),
          width: BorderWidth.standard,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (canPreview) ...[
            _buildImagePreview(context, removeButton),
            const SizedBox(height: Spacing.sm),
          ] else ...[
            Row(
              children: [
                _statusIcon(context, fileState),
                const Spacer(),
                removeButton,
              ],
            ),
            const SizedBox(height: Spacing.xs),
          ],
          Text(
            fileState.fileName,
            style: AppTypography.labelMediumStyle.copyWith(
              color: context.conduitTheme.textPrimary,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            LocaleDisplayFormatters.bytes(context, fileState.fileSize),
            style: AppTypography.labelSmallStyle.copyWith(
              color: context.conduitTheme.textSecondary.withValues(alpha: 0.6),
            ),
          ),
          if (fileState.status == FileUploadStatus.uploading) ...[
            const SizedBox(height: Spacing.xs),
            _buildProgressBar(context),
          ],
          if (fileState.status == FileUploadStatus.failed) ...[
            const SizedBox(height: Spacing.xs),
            // The message box grows upward: past this height the text scrolls,
            // so that Remove above it stays on screen.
            ConstrainedBox(
              constraints: const BoxConstraints(
                maxHeight: _fileAttachmentFailureMaxHeight,
              ),
              child: SingleChildScrollView(child: _buildFailure(context)),
            ),
            if (offersUploadRetry(ref.watch, fileState))
              _buildRetryButton(context, ref),
          ],
        ],
      ),
    );
  }

  Widget _buildFailure(BuildContext context) {
    final (:words, :reason) = failedFileWords(
      AppLocalizations.of(context)!,
      fileState,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          words,
          style: AppTypography.labelSmallStyle.copyWith(
            color: context.conduitTheme.error,
          ),
        ),
        if (reason != null)
          Text(
            reason,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.labelSmallStyle.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
      ],
    );
  }

  Widget _buildRetryButton(BuildContext context, WidgetRef ref) {
    final retry = AppLocalizations.of(context)!.retry;
    return SizedBox(
      width: double.infinity,
      child: AdaptiveButton.child(
        key: ValueKey('attachment-retry-${fileState.file.path}'),
        onPressed: () => _retryUpload(ref),
        style: AdaptiveButtonStyle.plain,
        minSize: const Size(TouchTarget.minimum, TouchTarget.minimum),
        padding: EdgeInsets.zero,
        // Several files can have failed.
        semanticLabel: '$retry, ${fileState.fileName}',
        child: Text(
          retry,
          textAlign: TextAlign.center,
          style: AppTypography.labelMediumStyle.copyWith(
            color: context.conduitTheme.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// Uploads the file again. A failure leaves it failed and in sight, so the
  /// error is not told a second time here.
  void _retryUpload(WidgetRef ref) => unawaited(
    ref
        .read(mediaUploadControllerProvider)
        .retryTrayAttachment(fileState)
        .catchError((Object _) {}),
  );

  Widget _buildRemoveButton(BuildContext context, WidgetRef ref) {
    final String tooltip = MaterialLocalizations.of(context)
        .deleteButtonTooltip;
    return AdaptiveTooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _removeAttachment(ref, fileState),
          child: Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: context.conduitTheme.cardBackground.withValues(
                alpha: 0.85,
              ),
              shape: BoxShape.circle,
              border: Border.all(
                color: context.conduitTheme.cardBorder.withValues(alpha: 0.6),
                width: BorderWidth.thin,
              ),
            ),
            child: Icon(
              Platform.isIOS ? CupertinoIcons.xmark : Icons.close,
              size: 14,
              color: context.conduitTheme.textPrimary.withValues(alpha: 0.8),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProgressBar(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppBorderRadius.xs),
      child: LinearProgressIndicator(
        value: fileState.progress,
        backgroundColor: context.conduitTheme.accentTrack,
        valueColor: AlwaysStoppedAnimation<Color>(
          context.conduitTheme.accentText,
        ),
        minHeight: 4,
      ),
    );
  }

  Color _getBorderColor(FileUploadStatus status, BuildContext context) {
    switch (status) {
      case FileUploadStatus.pending:
        return context.conduitTheme.textPrimary.withValues(alpha: 0.2);
      case FileUploadStatus.uploading:
        return context.conduitTheme.buttonPrimary.withValues(alpha: 0.5);
      case FileUploadStatus.completed:
        return context.conduitTheme.success.withValues(alpha: 0.3);
      case FileUploadStatus.failed:
        return context.conduitTheme.error.withValues(alpha: 0.3);
    }
  }

  bool _canPreviewImage() {
    if (fileState.isRemote) {
      return false;
    }
    if (fileState.isImage != null) {
      return fileState.isImage!;
    }
    final String lowerName = fileState.fileName.toLowerCase();
    return _previewableImageExtensions.any(lowerName.endsWith);
  }

  Widget _buildImagePreview(BuildContext context, Widget removeButton) {
    final File file = fileState.file;
    final decodeTarget = RasterMediaPolicy.forBox(
      context,
      profile: RasterDecodeProfile.thumbnail,
      logicalWidth: _fileAttachmentPreviewWidth,
      logicalHeight: _fileAttachmentPreviewHeight,
    );
    final Widget basePreview = Image(
      image: RasterMediaPolicy.resizeProvider(FileImage(file), decodeTarget),
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
      errorBuilder: (context, error, stackTrace) =>
          _buildPreviewPlaceholderContent(context),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppBorderRadius.xs),
        border: Border.all(
          color: context.conduitTheme.cardBorder,
          width: BorderWidth.thin,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppBorderRadius.xs),
        child: AspectRatio(
          aspectRatio: _fileAttachmentPreviewAspectRatio,
          child: Stack(
            children: [
              Positioned.fill(child: basePreview),
              if (fileState.status == FileUploadStatus.uploading)
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.conduitTheme.cardBackground.withValues(
                        alpha: 0.35,
                      ),
                    ),
                  ),
                ),
              Positioned(
                top: Spacing.xs,
                right: Spacing.xs,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.conduitTheme.cardBackground.withValues(
                      alpha: 0.85,
                    ),
                    borderRadius: BorderRadius.circular(AppBorderRadius.xs),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: _statusIcon(context, fileState),
                  ),
                ),
              ),
              Positioned(
                top: Spacing.xs,
                left: Spacing.xs,
                child: removeButton,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewPlaceholderContent(BuildContext context) {
    return Container(
      color: context.conduitTheme.textPrimary.withValues(alpha: 0.08),
      alignment: Alignment.center,
      child: Text(fileState.fileIcon, style: const TextStyle(fontSize: 26)),
    );
  }
}

class _FileAttachmentSkeletonCard extends StatelessWidget {
  const _FileAttachmentSkeletonCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: _fileAttachmentCardWidth,
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: context.conduitTheme.cardBackground,
        borderRadius: BorderRadius.circular(AppBorderRadius.small),
        border: Border.all(
          color: context.conduitTheme.cardBorder.withValues(alpha: 0.5),
          width: BorderWidth.standard,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: _fileAttachmentPreviewAspectRatio,
            child: ConduitLoading.skeleton(
              borderRadius: BorderRadius.circular(AppBorderRadius.xs),
            ),
          ),
          const SizedBox(height: Spacing.sm),
          ConduitLoading.skeleton(
            width: 96,
            height: 12,
            borderRadius: BorderRadius.circular(AppBorderRadius.xs),
          ),
          const SizedBox(height: Spacing.xs),
          ConduitLoading.skeleton(
            width: 58,
            height: 10,
            borderRadius: BorderRadius.circular(AppBorderRadius.xs),
          ),
          const SizedBox(height: Spacing.xs),
          ConduitLoading.skeleton(
            width: double.infinity,
            height: 4,
            borderRadius: BorderRadius.circular(AppBorderRadius.xs),
          ),
        ],
      ),
    );
  }
}

// Attachment preview for messages
class MessageAttachmentPreview extends StatelessWidget {
  final List<String> fileIds;

  const MessageAttachmentPreview({super.key, required this.fileIds});

  @override
  Widget build(BuildContext context) {
    if (fileIds.isEmpty) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.only(top: Spacing.sm),
      child: Wrap(
        spacing: Spacing.xs,
        runSpacing: Spacing.xs,
        children: fileIds
            .map(
              (fileId) => Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.sm,
                  vertical: Spacing.xs,
                ),
                decoration: BoxDecoration(
                  color: context.conduitTheme.textPrimary.withValues(
                    alpha: 0.08,
                  ),
                  borderRadius: BorderRadius.circular(AppBorderRadius.small),
                  border: Border.all(
                    color: context.conduitTheme.textPrimary.withValues(
                      alpha: 0.15,
                    ),
                    width: BorderWidth.thin,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('📎', style: TextStyle(fontSize: 14)),
                    const SizedBox(width: Spacing.xs),
                    Text(
                      AppLocalizations.of(context)!.attachmentLabel,
                      style: AppTypography.labelSmallStyle.copyWith(
                        color: context.conduitTheme.textPrimary.withValues(
                          alpha: 0.8,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
  }
}
