import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:flutter/widgets.dart';

import 'enhanced_image_attachment.dart';
import 'enhanced_video_attachment.dart';

/// An image an answer's markdown names; a video's address plays as one.
Widget assistantMarkdownImage(
  Uri uri,
  String? title,
  String? alt, {
  required bool disableAnimation,
}) {
  if (inferFileTypeFromUrl(uri.toString()) == 'video') {
    return RepaintBoundary(
      child: EnhancedVideoAttachment(
        key: ValueKey('md_video_$uri'),
        attachmentId: uri.toString(),
        constraints: const BoxConstraints(maxWidth: 500),
        filenameHint: title ?? alt,
      ),
    );
  }
  return RepaintBoundary(
    child: EnhancedImageAttachment(
      attachmentId: uri.toString(),
      isMarkdownFormat: true,
      constraints: const BoxConstraints(maxWidth: 500, maxHeight: 400),
      disableAnimation: disableAnimation,
      semanticLabel: alt,
    ),
  );
}
