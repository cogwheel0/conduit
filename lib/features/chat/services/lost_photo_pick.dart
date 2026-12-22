import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show ComposerDraftRead;
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show visionCapableModelsProvider;
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/services/media_upload_controller.dart';
import '../../navigation/providers/conversation_selection_provider.dart';
import 'file_attachment_service.dart';

/// Opens the camera or the photo picker for the chat's message box. While it
/// is open, Android remembers which box: it may close the app behind the
/// picker, and [lostPhotoPickProvider] brings the photo back after a restart.
Future<List<LocalAttachment>> pickPhotosForChat(
  ComposerDraftRead read, {
  required bool fromCamera,
}) async {
  final dynamic service = read(fileAttachmentServiceProvider);
  final pending = defaultTargetPlatform == TargetPlatform.android
      ? PendingPhotoPick.capture(read)
      : null;
  try {
    await pending?.remember();
  } catch (error) {
    _logFailure('pending-photo-not-remembered', error);
  }
  try {
    if (!fromCamera) {
      return List<LocalAttachment>.from(await service.pickImages());
    }
    final photo = await service.takePhoto() as LocalAttachment?;
    return [?photo];
  } finally {
    if (pending != null) {
      try {
        await PendingPhotoPick.forget();
      } catch (error) {
        _logFailure('pending-photo-not-forgotten', error);
      }
    }
  }
}

/// The photos Android kept for a picker it closed the app behind.
final lostPhotosProvider = Provider<Future<List<LocalAttachment>> Function()>(
  (ref) => retrieveLostPhotos,
);

/// Read once at launch: puts a photo picked while Android had closed the app
/// into the message box it was picked for. Never sends it, and says nothing
/// when it cannot.
final lostPhotoPickProvider = Provider<Future<void>>((ref) async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  final pick = PendingPhotoPick.take();
  if (pick == null) return;
  try {
    await _bringBack(ref, pick);
  } catch (error) {
    _logFailure('lost-photo-failed', error);
  }
});

Future<void> _bringBack(Ref ref, PendingPhotoPick pick) async {
  // The plugin may still be copying what was picked when the app is back.
  var photos = const <LocalAttachment>[];
  for (var attempt = 0; attempt < 10 && photos.isEmpty; attempt++) {
    if (attempt > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!ref.mounted) return;
    }
    try {
      photos = await ref.read(lostPhotosProvider)();
    } catch (error) {
      _logFailure('lost-photo-not-read', error);
    }
  }
  if (photos.isEmpty || !ref.mounted) return;

  final shown = await returnToPhotoPick(
    ref,
    pick,
    openChat: (chat) async {
      final result = await ref
          .read(conversationSelectionProvider.notifier)
          .select(chat);
      return result.disposition == ConversationSelectionDisposition.committed;
    },
  );
  if (!shown || !ref.mounted || !_takesPhotos(ref)) return;

  final uploads = ref.read(mediaUploadControllerProvider);
  await acceptPickedAttachments(
    photos,
    convertImages: true,
    owns: () => ref.mounted && pick.isShown(ref.read),
    addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
    upload: (attachment, size) => uploads.upload(
      filePath: attachment.file.path,
      fileName: attachment.displayName,
      fileSize: size,
    ),
  );
}

/// What the chat page asks before it opens a photo picker.
bool _takesPhotos(Ref ref) {
  final model = ref.read(selectedModelProvider);
  return ref.read(fileAttachmentServiceProvider) != null &&
      ref.read(visionCapableModelsProvider).isNotEmpty &&
      (model == null ||
          !isHermesModel(model) ||
          hermesFilesAllowedInChat(ref.read(activeConversationProvider)?.id));
}

void _logFailure(String event, Object error) => DebugLogger.warning(
  event,
  scope: 'chat/attachments',
  data: {'errorType': error.runtimeType.toString()},
);
