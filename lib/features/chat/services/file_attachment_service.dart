import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:riverpod/riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as path;

import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show cleanupTerminalAttachmentFile, takePickedFile;

import '../../../core/services/media_upload_controller.dart'
    show convertImageForUpload;
import '../../../shared/utils/file_type_utils.dart';

import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatApiServiceProvider;

// The attachment state moved to the core with the send pipeline that reads
// it; the app's pickers and widgets keep importing it from here.
export 'package:conduit_core/features/chat/providers/attached_files_provider.dart';

/// Formats that should never be converted (animation, already optimal).
const Set<String> _preserveFormats = {'.gif', '.webp'};

/// Returns true if the extension always requires conversion to JPEG.
bool _alwaysNeedsConversion(String extension) {
  return alwaysConvertImageFormats.contains(extension);
}

/// Returns true if the format should be preserved as-is.
bool _shouldPreserve(String extension) {
  return _preserveFormats.contains(extension);
}

String _mimeTypeForExtension(String extension) {
  return switch (extension) {
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.png' => 'image/png',
    '.gif' => 'image/gif',
    '.webp' => 'image/webp',
    _ => 'image/jpeg',
  };
}

String _extractMimeTypeFromDataUrl(String imageDataUrl) {
  final match = RegExp(r'^data:([^;]+);').firstMatch(imageDataUrl);
  return match?.group(1)?.toLowerCase() ?? 'image/png';
}

Future<List<PlatformFile>> _pickPlatformFiles({
  required bool allowMultiple,
  FileType type = FileType.any,
  List<String>? allowedExtensions,
}) async {
  if (allowMultiple) {
    return FilePicker.pickFiles(
      type: type,
      allowedExtensions: allowedExtensions,
    );
  }

  final file = await FilePicker.pickFile(
    type: type,
    allowedExtensions: allowedExtensions,
  );
  return file == null ? const [] : [file];
}

/// Top-level function for base64 encoding in an isolate.
String _encodeToDataUrlWorker(Map<String, dynamic> payload) {
  final bytes = payload['bytes'] as List<int>;
  final mimeType = payload['mimeType'] as String;
  return 'data:$mimeType;base64,${base64Encode(bytes)}';
}

/// Helper to encode bytes to data URL, using isolate when worker is provided.
Future<String> _encodeToDataUrl(
  List<int> bytes,
  String mimeType,
  WorkerManager? worker,
) async {
  if (worker != null && bytes.length > 50 * 1024) {
    // Use isolate for files > 50KB
    return worker.schedule(_encodeToDataUrlWorker, {
      'bytes': bytes,
      'mimeType': mimeType,
    }, debugLabel: 'base64-encode');
  }
  // Small files: encode on main thread
  return 'data:$mimeType;base64,${base64Encode(bytes)}';
}

/// Converts an image file to a base64 data URL with compatibility-first rules.
/// This is a standalone utility used by both FileAttachmentService and TaskWorker.
///
/// Conversion strategy:
/// - HEIC/HEIF/RAW/BMP → Always convert to JPEG
/// - JPEG/PNG → Preserve as-is
/// - GIF → Preserve (maintains animation)
/// - WebP → Preserve
///
/// If [worker] is provided, base64 encoding runs in a background isolate
/// to avoid blocking the UI thread for large images.
///
/// Returns null if conversion fails for formats requiring conversion.
Future<String?> convertImageFileToDataUrl(
  File imageFile, {
  WorkerManager? worker,
}) async {
  try {
    final ext = path.extension(imageFile.path).toLowerCase();
    final fileSize = await imageFile.length();

    // Formats that must always be converted (HEIC, RAW, BMP, etc.)
    if (_alwaysNeedsConversion(ext)) {
      DebugLogger.log(
        'Converting image from $ext to JPEG (required)',
        scope: 'attachments',
        data: {'path': imageFile.path, 'size': fileSize},
      );

      final convertedBytes = await _convertToJpeg(imageFile);
      if (convertedBytes != null) {
        return await _encodeToDataUrl(convertedBytes, 'image/jpeg', worker);
      }

      DebugLogger.warning(
        'Conversion failed for $ext format, cannot process image',
      );
      return null;
    }

    // Formats that should be preserved as-is (GIF, WebP)
    if (_shouldPreserve(ext)) {
      final bytes = await imageFile.readAsBytes();
      final mimeType = ext == '.gif' ? 'image/gif' : 'image/webp';
      return await _encodeToDataUrl(bytes, mimeType, worker);
    }

    // Pass through standard browser-readable formats as-is.
    final bytes = await imageFile.readAsBytes();
    final mimeType = _mimeTypeForExtension(ext);
    return await _encodeToDataUrl(bytes, mimeType, worker);
  } catch (e) {
    DebugLogger.error('convert-image-failed', scope: 'attachments', error: e);
    return null;
  }
}

/// Converts an image file to JPEG bytes for broad compatibility.
Future<List<int>?> _convertToJpeg(File imageFile) async {
  try {
    final result = await FlutterImageCompress.compressWithFile(
      imageFile.absolute.path,
      format: CompressFormat.jpeg,
      quality: 90,
    );

    if (result != null && result.isNotEmpty) {
      DebugLogger.log(
        'Image converted to JPEG successfully',
        scope: 'attachments',
        data: {'originalPath': imageFile.path, 'resultSize': result.length},
      );
      return result;
    }

    return null;
  } catch (e) {
    DebugLogger.error('jpeg-conversion-failed', scope: 'attachments', error: e);
    return null;
  }
}

String _deriveDisplayName({
  required String? preferredName,
  required String filePath,
  String fallbackPrefix = 'attachment',
}) {
  final String candidate =
      (preferredName != null && preferredName.trim().isNotEmpty)
      ? preferredName.trim()
      : path.basename(filePath);

  final String pathExt = path.extension(filePath);
  final String candidateExt = path.extension(candidate);
  final String extension = (candidateExt.isNotEmpty ? candidateExt : pathExt)
      .toLowerCase();

  if (candidate.toLowerCase().startsWith('image_picker')) {
    return _timestampedName(prefix: fallbackPrefix, extension: extension);
  }

  if (candidate.isEmpty) {
    return _timestampedName(prefix: fallbackPrefix, extension: extension);
  }

  return candidate;
}

String _timestampedName({required String prefix, required String extension}) {
  final DateTime now = DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final String ext = extension.isNotEmpty ? extension : '.jpg';
  final String timestamp =
      '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
  return '${prefix}_$timestamp$ext';
}

Future<LocalAttachment> _localAttachmentFromPath({
  required String filePath,
  required String? preferredName,
  required String fallbackPrefix,
}) async {
  final displayName = _deriveDisplayName(
    preferredName: preferredName,
    filePath: filePath,
    fallbackPrefix: fallbackPrefix,
  );
  return LocalAttachment(
    file: await takePickedFile(filePath),
    displayName: displayName,
  );
}

Future<List<LocalAttachment>> _localAttachmentsFrom(
  List<PlatformFile> files, {
  required String fallbackPrefix,
}) async => [
  for (final file in files)
    if (file.path case final path?)
      await _localAttachmentFromPath(
        filePath: path,
        preferredName: file.name,
        fallbackPrefix: fallbackPrefix,
      ),
];

Future<LocalAttachment> _localAttachmentFromXFile(
  XFile file, {
  required String fallbackPrefix,
}) {
  return _localAttachmentFromPath(
    filePath: file.path,
    preferredName: file.name,
    fallbackPrefix: fallbackPrefix,
  );
}

/// [picked] as it is attached: as a JPEG when [convertsImageForUpload] calls
/// for one and [keepsConvertedImage] keeps it, otherwise as picked. The
/// picker's own `imageQuality` is not used: on Android it turns a PNG into a
/// JPEG, which blurs a screenshot's text and is often larger.
Future<LocalAttachment> compressPickedImage(LocalAttachment picked) async {
  try {
    final size = await picked.file.length();
    if (!convertsImageForUpload(picked.displayName, size)) return picked;
    final converted = await convertImageForUpload(picked.file.path);
    if (converted == null) return picked;
    if (!keepsConvertedImage(
      picked.displayName,
      originalBytes: size,
      convertedBytes: await File(converted).length(),
    )) {
      await cleanupTerminalAttachmentFile(converted);
      return picked;
    }
    await cleanupTerminalAttachmentFile(picked.file.path);
    return LocalAttachment(
      file: File(converted),
      displayName: '${path.basenameWithoutExtension(picked.displayName)}.jpg',
    );
  } on FileSystemException {
    return picked;
  }
}

/// The largest image the composer attaches, as Open WebUI's client.
const maxPickedImageBytes = 20 * 1024 * 1024;

/// Takes what a picker picked into the composer, as the standard page's
/// Files, Photos and Camera do: photos converted first when
/// [convertImages] (its own picker converts as it picks; the native chat
/// page's does not), the whole pick refused, silently, when an image is
/// over 20 MB, or when [owns] says the chat, account or model the picker
/// was opened for is no longer the one shown (the pick would go to another
/// backend), otherwise each added to the tray ([addFiles]) and uploaded
/// ([upload]) with its size. False when refused; the copies made only for this
/// pick then go, by [discardStaged], unless that is null. [onNotReady]
/// hears, once, that the chat's backend or model takes no file now; the files
/// stay in the tray.
Future<bool> acceptPickedAttachments(
  List<LocalAttachment> picked, {
  required bool convertImages,
  required bool Function() owns,
  required void Function(List<LocalAttachment> attachments) addFiles,
  required Future<void> Function(LocalAttachment attachment, int size) upload,
  Future<LocalAttachment> Function(LocalAttachment picked) convert =
      compressPickedImage,
  Future<void> Function(String path)? discardStaged =
      cleanupTerminalAttachmentFile,
  void Function(ChatBackendNotReady reason)? onNotReady,
}) async {
  final attachments = [
    for (final pick in picked)
      convertImages && pick.isImage ? await convert(pick) : pick,
  ];
  Future<bool> refuse() async {
    if (discardStaged != null) {
      for (final path in {
        for (final pick in picked) pick.file.path,
        for (final attachment in attachments) attachment.file.path,
      }) {
        await discardStaged(path);
      }
    }
    return false;
  }

  final sizes = <LocalAttachment, int>{};
  for (final attachment in attachments) {
    final size = await attachment.file.length();
    if (attachment.isImage && size > maxPickedImageBytes) return refuse();
    sizes[attachment] = size;
  }
  if (!owns()) return refuse();
  addFiles(attachments);
  // Each upload is the tray item's from here: a Remove while the originals
  // are cleaned up below finds it.
  var told = false;
  for (final attachment in attachments) {
    unawaited(
      upload(attachment, sizes[attachment]!).catchError((Object error) {
        DebugLogger.log('picked-upload-failed', scope: 'chat/attachments');
        if (error is ChatBackendNotReadyException && !told) {
          told = true;
          onNotReady?.call(error.reason);
        }
      }),
    );
  }
  // A converted pick is sent as its JPEG: the staged original is no one's.
  if (discardStaged != null) {
    for (var i = 0; i < picked.length; i++) {
      if (attachments[i].file.path != picked[i].file.path) {
        await discardStaged(picked[i].file.path);
      }
    }
  }
  return true;
}

/// Deletes the app's own copies of [picks] that go into no message box.
Future<void> discardPicks(Iterable<LocalAttachment> picks) async {
  for (final pick in picks) {
    await cleanupTerminalAttachmentFile(pick.file.path);
  }
}

/// Opens a photo picker or the camera; nothing else in the app does. [from]
/// is the message box to bring its photo back to should Android close the app
/// behind it, and null where that is not done.
Future<T> openPhotoPicker<T>(
  Future<T> Function(ImagePicker picker) open, {
  PendingPhotoPick? from,
}) async {
  final picker = ImagePicker();
  if (defaultTargetPlatform != TargetPlatform.android) return open(picker);
  // What an earlier picker left is no one's now, least of all this one's.
  await picker.retrieveLostData();
  await PendingPhotoPick.note(from);
  try {
    return await open(picker);
  } finally {
    // Left behind, it is replaced before the next picker opens.
    await PendingPhotoPick.note(null).catchError((Object _) {});
  }
}

/// What the photo picker kept for an app Android had closed behind it, as
/// picked; the plugin forgets it once asked. Null when it has nothing: it was
/// cancelled, or is still copying, which the plugin does not tell apart.
Future<List<LocalAttachment>?> retrieveLostPhotos() async {
  final lost = await ImagePicker().retrieveLostData();
  if (lost.isEmpty) return null;
  return [
    for (final photo in lost.files ?? const <XFile>[])
      await _localAttachmentFromXFile(photo, fallbackPrefix: 'photo'),
  ];
}

class FileAttachmentService {
  FileAttachmentService();

  // Pick files from device
  Future<List<LocalAttachment>> pickFiles({
    bool allowMultiple = true,
    List<String>? allowedExtensions,
  }) async {
    try {
      final files = await _pickPlatformFiles(
        allowMultiple: allowMultiple,
        type: allowedExtensions != null ? FileType.custom : FileType.any,
        allowedExtensions: allowedExtensions,
      );

      if (files.isEmpty) {
        return [];
      }

      return await _localAttachmentsFrom(files, fallbackPrefix: 'attachment');
    } catch (e) {
      throw Exception('Failed to pick files: $e');
    }
  }

  // Pick image from gallery
  Future<LocalAttachment?> pickImage() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        return await _pickImageWithImagePicker();
      } catch (e) {
        DebugLogger.log(
          'ImagePicker image failed: $e',
          scope: 'attachments/image',
        );
      }
    }

    return _pickImageWithFilePicker();
  }

  // Pick images from gallery. On iOS this opens PHPicker in multi-select mode.
  Future<List<LocalAttachment>> pickImages({PendingPhotoPick? from}) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        return await _pickImagesWithImagePicker(from);
      } catch (e) {
        DebugLogger.log(
          'ImagePicker multi image failed: $e',
          scope: 'attachments/image',
        );
      }
    }

    return _pickImagesWithFilePicker();
  }

  Future<LocalAttachment?> _pickImageWithFilePicker() async {
    try {
      final platformFile = await FilePicker.pickFile(type: FileType.image);

      if (platformFile != null && platformFile.path != null) {
        return _localAttachmentFromPath(
          filePath: platformFile.path!,
          preferredName: platformFile.name,
          fallbackPrefix: 'photo',
        );
      }
    } catch (e) {
      DebugLogger.log(
        'FilePicker image failed: $e',
        scope: 'attachments/image',
      );
    }

    if (Platform.isAndroid || Platform.isIOS) return null;
    return _pickImageWithImagePicker();
  }

  Future<List<LocalAttachment>> _pickImagesWithFilePicker() async {
    try {
      final files = await FilePicker.pickFiles(type: FileType.image);
      if (files.isEmpty) return [];

      return await _localAttachmentsFrom(files, fallbackPrefix: 'photo');
    } catch (e) {
      DebugLogger.log(
        'FilePicker images failed: $e',
        scope: 'attachments/image',
      );
    }

    if (Platform.isAndroid || Platform.isIOS) return [];
    final attachment = await _pickImageWithImagePicker();
    return attachment == null ? [] : [attachment];
  }

  Future<LocalAttachment?> _pickImageWithImagePicker() async {
    try {
      final image = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.gallery),
      );

      if (image == null) return null;
      return await compressPickedImage(
        await _localAttachmentFromXFile(image, fallbackPrefix: 'photo'),
      );
    } catch (e) {
      throw Exception('Failed to pick image: $e');
    }
  }

  Future<List<LocalAttachment>> _pickImagesWithImagePicker(
    PendingPhotoPick? from,
  ) async {
    try {
      final images = await openPhotoPicker(
        (picker) => picker.pickMultiImage(),
        from: from,
      );
      return await Future.wait(
        images.map(
          (image) async => compressPickedImage(
            await _localAttachmentFromXFile(image, fallbackPrefix: 'photo'),
          ),
        ),
      );
    } catch (e) {
      throw Exception('Failed to pick images: $e');
    }
  }

  // Take photo from camera
  Future<LocalAttachment?> takePhoto({PendingPhotoPick? from}) async {
    try {
      final photo = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.camera),
        from: from,
      );

      if (photo == null) return null;
      return await compressPickedImage(
        await _localAttachmentFromXFile(photo, fallbackPrefix: 'photo'),
      );
    } catch (e) {
      throw Exception('Failed to take photo: $e');
    }
  }

  /// Compresses and resizes an image data URL while preserving a
  /// compatibility-friendly format.
  Future<String> compressImage(
    String imageDataUrl,
    int? maxWidth,
    int? maxHeight,
  ) async {
    try {
      // Decode base64 data - with validation
      final parts = imageDataUrl.split(',');
      if (parts.length < 2) {
        DebugLogger.log(
          'Invalid data URL format - missing comma separator',
          scope: 'attachments/image',
          data: {
            'urlPrefix': imageDataUrl.length > 50
                ? imageDataUrl.substring(0, 50)
                : imageDataUrl,
          },
        );
        return imageDataUrl;
      }
      final data = parts[1];
      final bytes = base64Decode(data);

      // Decode image
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final image = frame.image;

      int width = image.width;
      int height = image.height;

      // Calculate new dimensions maintaining aspect ratio
      if (maxWidth != null && maxHeight != null) {
        if (width <= maxWidth && height <= maxHeight) {
          return imageDataUrl;
        }

        if (width / height > maxWidth / maxHeight) {
          height = ((maxWidth * height) / width).round();
          width = maxWidth;
        } else {
          width = ((maxHeight * width) / height).round();
          height = maxHeight;
        }
      } else if (maxWidth != null) {
        if (width <= maxWidth) {
          return imageDataUrl;
        }
        height = ((maxWidth * height) / width).round();
        width = maxWidth;
      } else if (maxHeight != null) {
        if (height <= maxHeight) {
          return imageDataUrl;
        }
        width = ((maxHeight * width) / height).round();
        height = maxHeight;
      }

      // Create resized image (dart:ui only supports PNG output).
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);

      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        Paint(),
      );

      final picture = recorder.endRecording();
      final resizedImage = await picture.toImage(width, height);
      final byteData = await resizedImage.toByteData(
        format: ui.ImageByteFormat.png,
      );
      final pngBytes = byteData!.buffer.asUint8List();
      final originalMimeType = _extractMimeTypeFromDataUrl(imageDataUrl);

      if (originalMimeType == 'image/jpeg' || originalMimeType == 'image/jpg') {
        final jpegBytes = await FlutterImageCompress.compressWithList(
          pngBytes,
          format: CompressFormat.jpeg,
          quality: 90,
        );
        final compressedBase64 = base64Encode(jpegBytes);
        return 'data:image/jpeg;base64,$compressedBase64';
      }

      final compressedBase64 = base64Encode(pngBytes);
      return 'data:image/png;base64,$compressedBase64';
    } catch (e) {
      DebugLogger.error(
        'compress-failed',
        scope: 'attachments/image',
        error: e,
      );
      return imageDataUrl;
    }
  }

  // Convert image file to base64 data URL with optional compression
  Future<String?> convertImageToDataUrl(
    File imageFile, {
    bool enableCompression = false,
    int? maxWidth,
    int? maxHeight,
  }) async {
    // Use the shared utility for basic conversion
    String? dataUrl = await convertImageFileToDataUrl(imageFile);
    if (dataUrl == null) return null;

    // Apply compression if enabled
    if (enableCompression && (maxWidth != null || maxHeight != null)) {
      dataUrl = await compressImage(dataUrl, maxWidth, maxHeight);
    }

    return dataUrl;
  }

  /// Returns an emoji icon for the given [fileName] based on its extension.
  String getFileIcon(String fileName) {
    final ext = path.extension(fileName).toLowerCase();
    return FileTypeUtils.emojiForExtension(
      ext,
      imageExtensions: allSupportedImageFormats,
    );
  }
}

// Mock file attachment service for reviewer mode
class MockFileAttachmentService {
  Future<List<LocalAttachment>> pickFiles({
    bool allowMultiple = true,
    List<String>? allowedExtensions,
  }) async {
    try {
      final files = await _pickPlatformFiles(
        allowMultiple: allowMultiple,
        type: allowedExtensions != null ? FileType.custom : FileType.any,
        allowedExtensions: allowedExtensions,
      );

      if (files.isEmpty) {
        return [];
      }

      return await _localAttachmentsFrom(files, fallbackPrefix: 'attachment');
    } catch (e) {
      throw Exception('Failed to pick files: $e');
    }
  }

  Future<LocalAttachment?> pickImage() async {
    try {
      final image = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.gallery),
      );
      if (image == null) return null;
      return await compressPickedImage(
        await _localAttachmentFromXFile(image, fallbackPrefix: 'photo'),
      );
    } catch (e) {
      throw Exception('Failed to pick image: $e');
    }
  }

  Future<List<LocalAttachment>> pickImages({PendingPhotoPick? from}) async {
    try {
      final images = await openPhotoPicker(
        (picker) => picker.pickMultiImage(),
        from: from,
      );
      return await Future.wait(
        images.map(
          (image) async => compressPickedImage(
            await _localAttachmentFromXFile(image, fallbackPrefix: 'photo'),
          ),
        ),
      );
    } catch (e) {
      throw Exception('Failed to pick images: $e');
    }
  }

  Future<LocalAttachment?> takePhoto({PendingPhotoPick? from}) async {
    try {
      final photo = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.camera),
        from: from,
      );
      if (photo == null) return null;
      return await compressPickedImage(
        await _localAttachmentFromXFile(photo, fallbackPrefix: 'photo'),
      );
    } catch (e) {
      throw Exception('Failed to take photo: $e');
    }
  }
}

/// Emoji icon for an attachment tile.
extension FileUploadStateIcon on FileUploadState {
  /// Emoji icon representing the file type.
  String get fileIcon {
    final ext = path.extension(fileName).toLowerCase();
    return FileTypeUtils.emojiForExtension(
      ext,
      imageExtensions: allSupportedImageFormats,
    );
  }
}

// Providers
final fileAttachmentServiceProvider = Provider<dynamic>((ref) {
  final isReviewerMode = ref.watch(reviewerModeProvider);

  if (isReviewerMode) {
    return MockFileAttachmentService();
  }

  final selectedModel = ref.watch(selectedModelProvider);
  final directEnabled =
      selectedModel != null &&
      ref.watch(directModelRegistryProvider).resolve(selectedModel) != null;
  final hermesEnabled = selectedModel != null && isHermesModel(selectedModel);
  // A LibreChat model's files go to its signed-in server. Read only while
  // one is selected, so other models never sign LibreChat's session in.
  final libreChatEnabled =
      selectedModel != null &&
      isLibreChatModel(selectedModel) &&
      ref.watch(libreChatApiServiceProvider) != null;

  // OpenWebUI uploads require an API, while direct/Hermes attachments are
  // prepared locally before their provider-specific dispatch.
  final apiService = ref.watch(apiServiceProvider);
  if (apiService == null &&
      !directEnabled &&
      !hermesEnabled &&
      !libreChatEnabled) {
    return null;
  }

  return FileAttachmentService();
});
