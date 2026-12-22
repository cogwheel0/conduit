import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show ComposerDraftRead;
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesCapabilitiesProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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
  await pending?.remember();
  try {
    if (!fromCamera) {
      return List<LocalAttachment>.from(await service.pickImages());
    }
    final photo = await service.takePhoto() as LocalAttachment?;
    return [?photo];
  } finally {
    await pending?.forget();
  }
}

/// The photos Android kept for a picker it closed the app behind.
final lostPhotosProvider = Provider<Future<List<LocalAttachment>?> Function()>(
  (ref) => retrieveLostPhotos,
);

/// Read once at launch: puts a photo picked while Android had closed the app
/// into the message box it was picked for. Never sends it, and says nothing
/// when it cannot.
final lostPhotoPickProvider = Provider<Future<void>>((ref) async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  final pick = PendingPhotoPick.left();
  if (pick == null) return;
  try {
    await _bringBack(ref, pick, _holdUntilUsed(ref));
  } catch (error) {
    _logFailure('lost-photo-failed', error);
  }
});

/// A [LaunchHold] that ends as the person first uses the app: at a touch, a
/// key or a screen reader's action, before it takes effect. Leaving the app
/// ends it too: every way in from outside (a share, a notification, a widget)
/// begins with that.
LaunchHold _holdUntilUsed(Ref ref) {
  final hold = LaunchHold();
  final binding = WidgetsBinding.instance;
  void end(Object _) => hold.end();
  bool onKey(KeyEvent _) {
    hold.end();
    return false;
  }

  // A start passes through other states before the app is in front.
  var inFront = binding.lifecycleState == AppLifecycleState.resumed;
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      if (inFront) hold.end();
      inFront = state == AppLifecycleState.resumed;
    },
  );
  binding.pointerRouter.addGlobalRoute(end);
  binding.addSemanticsActionListener(end);
  HardwareKeyboard.instance.addHandler(onKey);
  ref.onDispose(() {
    lifecycle.dispose();
    binding.pointerRouter.removeGlobalRoute(end);
    binding.removeSemanticsActionListener(end);
    HardwareKeyboard.instance.removeHandler(onKey);
  });
  return hold;
}

/// Asks for two minutes: the plugin copies what was picked on its own thread
/// and has nothing until that is done, slow for a photo from the cloud.
Future<List<LocalAttachment>?> _photosOnceCopied(Ref ref) async {
  for (var asked = 0; asked < 240 && ref.mounted; asked++) {
    try {
      final photos = await ref.read(lostPhotosProvider)();
      if (photos != null) return photos;
    } catch (error) {
      _logFailure('lost-photo-not-read', error);
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return null;
}

Future<void> _bringBack(Ref ref, PendingPhotoPick pick, LaunchHold hold) async {
  final photos = await _photosOnceCopied(ref);
  if (!ref.mounted) return;
  await pick.forget();
  if (photos == null || photos.isEmpty || !await pick.accountReady(ref)) return;
  await pick.show(ref, hold, ref.read(conversationSelectionProvider.notifier));

  // Converted first, so that nothing slow lies between the questions below
  // and the message box.
  final ready = [for (final photo in photos) await compressPickedImage(photo)];
  if (!ref.mounted) return;
  // The list may have been read again since the model was set.
  final model = await modelForId(ref.read, pick.modelId);
  if (model == null || !ref.mounted) return;
  if (isHermesModel(model)) await ref.read(hermesCapabilitiesProvider.future);
  if (!ref.mounted ||
      !pick.isShown(ref.read) ||
      ref.read(fileAttachmentServiceProvider) == null) {
    return;
  }
  ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
  // As the message box offers its camera.
  if (!composerAttachmentKinds(ref.read, model).image) return;

  final uploads = ref.read(mediaUploadControllerProvider);
  await acceptPickedAttachments(
    ready,
    convertImages: false,
    owns: () => ref.mounted && pick.isShown(ref.read),
    addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
    upload: (attachment, size) => uploads.upload(
      filePath: attachment.file.path,
      fileName: attachment.displayName,
      fileSize: size,
    ),
  );
}

void _logFailure(String event, Object error) => DebugLogger.warning(
  event,
  scope: 'chat/attachments',
  data: {'errorType': error.runtimeType.toString()},
);
