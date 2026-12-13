import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show Provider;
import 'package:path/path.dart' as path;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../features/chat/services/file_attachment_service.dart';
import 'image_attachment_cache_service.dart';

export 'package:conduit_core/services/media_upload.dart';

part 'media_upload_controller.g.dart';

/// Encoding seam used to prove oversized files are rejected before base64
/// allocation. Production keeps the existing compatibility conversion path.
final directImageDataUrlEncoderProvider = Provider<DirectImageDataUrlEncoder>(
  (ref) => convertImageFileToDataUrl,
);

final imageUploadConverterProvider = Provider<ImageUploadConverter>(
  (ref) => convertImageForUpload,
);

class MediaUploadController extends MediaUploadCoordinator {
  MediaUploadController(super.ref)
    : super(
        convertImage: (path) => ref.read(imageUploadConverterProvider)(path),
        encodeImage: (file) =>
            ref.read(directImageDataUrlEncoderProvider)(file),
        imageSize: _libreChatImageSize,
        cacheImage: (id, bytes, api, epoch) => preCacheImageBytes(
          id,
          bytes,
          scope: ImageAttachmentCacheScope(api: api, authSessionEpoch: epoch),
        ),
      );
}

/// Converts [filePath] to JPEG for upload (carried verbatim from
/// `task_worker._convertImageForUpload`).
Future<String?> convertImageForUpload(String filePath) async {
  Directory? createdTempDirectory;
  String? completedPath;
  try {
    final file = File(filePath);
    final result = await FlutterImageCompress.compressWithFile(
      file.absolute.path,
      format: CompressFormat.jpeg,
      quality: 90,
    );

    if (result != null && result.isNotEmpty) {
      final tempDir = await Directory.systemTemp.createTemp('conduit_img_');
      createdTempDirectory = tempDir;
      final tempFile = File('${tempDir.path}/converted.jpg');
      await tempFile.writeAsBytes(result);

      DebugLogger.log(
        'Converted image for upload',
        scope: 'media/upload',
        data: {
          'originalFileName': path.basename(filePath),
          'convertedFileName': path.basename(tempFile.path),
          'originalSize': await file.length(),
          'convertedSize': result.length,
        },
      );

      completedPath = tempFile.path;
      return completedPath;
    }
  } catch (e) {
    DebugLogger.error(
      'image-conversion-failed',
      scope: 'media/upload',
      error: e,
    );
  } finally {
    final tempDirectory = createdTempDirectory;
    if (completedPath == null && tempDirectory != null) {
      try {
        if (await tempDirectory.exists()) {
          await tempDirectory.delete(recursive: true);
        }
      } catch (error) {
        DebugLogger.warning(
          'failed-image-conversion-temp-cleanup-deferred',
          scope: 'media/upload',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
  }
  return null;
}

/// The app's `composerTrayCaptureProvider`: retiring what it captured takes
/// those files from the composer's tray, then stops their uploads and
/// removes their staged copies.
void Function() captureComposerTray(Ref ref) {
  final controller = ref.read(mediaUploadControllerProvider);
  final captured = controller.captureAttachmentOwnership();
  return () => unawaited(
    controller.retireAttachmentOwnership(captured).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      DebugLogger.error(
        'attachment-boundary-cleanup-failed',
        scope: 'media/upload',
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}

/// The app's `composerTraySendProvider`: the files the composer's own send
/// takes ([MediaUploadController.captureSentAttachments]), retired and
/// released as it retires and releases them.
ComposerTraySend captureSentComposerTray(Ref ref) {
  final controller = ref.read(mediaUploadControllerProvider);
  final sent = controller.captureSentAttachments();
  return (
    files: sent.attachments,
    retire: () => controller.retireAttachmentOwnership(sent).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      DebugLogger.error(
        'sent-attachment-cleanup-failed',
        scope: 'media/upload',
        error: error,
        stackTrace: stackTrace,
      );
    }),
    release: () => controller.releaseSentAttachments(sent),
  );
}

/// `keepAlive` so the controller's in-flight tracking + `ref` survive across
/// rebuilds (an upload can outlive the widget that started it). Every former
/// `enqueueUploadMedia` call site reads this instead.
@Riverpod(keepAlive: true)
MediaUploadController mediaUploadController(Ref ref) =>
    MediaUploadController(ref);

/// An image's pixel size, read from its header; null when it cannot be
/// read, in which case LibreChat takes it as a file.
Future<({int width, int height})?> _libreChatImageSize(Uint8List bytes) async {
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return (width: descriptor.width, height: descriptor.height);
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } catch (_) {
    return null;
  }
}
