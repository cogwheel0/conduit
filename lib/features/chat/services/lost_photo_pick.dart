import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show ComposerDraftRead;
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/services/media_upload_controller.dart';
import '../../navigation/providers/conversation_selection_provider.dart';
import 'file_attachment_service.dart';

/// Opens the camera or the photo picker for the chat's message box. Android
/// may close the app behind it; [lostPhotoPickProvider] then brings the photo
/// back after a restart.
Future<List<LocalAttachment>> pickPhotosForChat(
  ComposerDraftRead read, {
  required bool fromCamera,
}) async {
  final dynamic service = read(fileAttachmentServiceProvider);
  final from = PendingPhotoPick.capture(read);
  if (!fromCamera) {
    return List<LocalAttachment>.from(await service.pickImages(from: from));
  }
  final photo = await service.takePhoto(from: from) as LocalAttachment?;
  return [?photo];
}

/// The photos Android kept for a picker it closed the app behind.
final lostPhotosProvider = Provider<Future<List<LocalAttachment>?> Function()>(
  (ref) => retrieveLostPhotos,
);

/// Read once at launch: puts a photo picked while Android had closed the app
/// into the message box it was picked for: opened by itself while the person
/// has done nothing, else when they next show it in this run. Never sends it,
/// and says nothing when it cannot.
final lostPhotoPickProvider = Provider<Future<void>>((ref) async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  final pick = PendingPhotoPick.left();
  if (pick == null) return;
  pick.endWithAccount(ref);
  try {
    await _bringBack(ref, pick, _holdUntilUsed(ref));
  } catch (error) {
    _logFailure('lost-photo-failed', error);
  }
});

/// Ends [launchHoldProvider]'s hold as the person first uses the app: at a
/// touch, a key or a screen reader's action, before it takes effect. Leaving
/// the app ends it too: every way in from outside (a share, a notification, a
/// widget) begins with that, unless it started the app; a new chat then ends
/// it.
LaunchHold _holdUntilUsed(Ref ref) {
  final hold = ref.read(launchHoldProvider);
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
    hold
      ..onEnd = null
      ..end();
    lifecycle.dispose();
    binding.pointerRouter.removeGlobalRoute(end);
    binding.removeSemanticsActionListener(end);
    HardwareKeyboard.instance.removeHandler(onKey);
  });
  return hold;
}

/// Asks for two minutes: the plugin copies what was picked on its own thread
/// and has nothing until that is done, slow for a photo from the cloud.
Future<List<LocalAttachment>> _photosOnceCopied(
  Ref ref,
  PendingPhotoPick pick,
) async {
  for (var asked = 0; asked < 240 && ref.mounted && pick.isNoted; asked++) {
    try {
      final photos = await ref.read(lostPhotosProvider)();
      if (photos != null) return photos;
    } catch (error) {
      _logFailure('lost-photo-not-read', error);
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return const [];
}

Future<void> _bringBack(Ref ref, PendingPhotoPick pick, LaunchHold hold) async {
  final photos = await _photosOnceCopied(ref, pick);
  // Converted, and refused, before its chat is opened.
  final ready = [for (final photo in photos) await compressPickedImage(photo)];
  var fits = ready.isNotEmpty;
  var added = false;
  for (final photo in ready) {
    fits = fits && await photo.file.length() <= maxPickedImageBytes;
  }
  if (fits && await pick.accountReady(ref)) {
    await pick.show(
      ref,
      hold,
      ref.read(conversationSelectionProvider.notifier),
    );
  }
  // Else it goes in when the person shows its message box themselves.
  while (fits && ref.mounted && pick.isNoted) {
    await pick.shown(ref);
    if (!ref.mounted || !pick.isNoted) break;
    // The list may have been read again since the chat was opened.
    Model? model;
    try {
      model = await modelForId(ref.read, pick.modelId);
    } catch (error) {
      // Nobody can say now, which is not a model gone: the box goes by the
      // model it shows, as for a photo picked now.
      _logFailure('lost-photo-model-unread', error);
      if (!ref.mounted) return;
      if (!pick.isShown(ref.read)) continue;
      model = ref.read(selectedModelProvider);
    }
    final taken = model != null && await modelTakesPictures(ref.read, model);
    if (!ref.mounted) return;
    // The service is that of the model shown, which may be another by now.
    if (!taken ||
        pick.isShown(ref.read) &&
            ref.read(fileAttachmentServiceProvider) == null) {
      break;
    }
    final uploads = ref.read(mediaUploadControllerProvider);
    final attached = await acceptPickedAttachments(
      ready,
      convertImages: false,
      owns: () => ref.mounted && pick.isNoted && pick.isShown(ref.read),
      addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
      upload: (attachment, size) => uploads.upload(
        filePath: attachment.file.path,
        fileName: attachment.displayName,
        fileSize: size,
      ),
      // It may be asked again.
      discardStaged: null,
    );
    // Refused where it belongs, it is not asked again.
    added = attached;
    if (attached || pick.isShown(ref.read)) break;
  }
  if (!added) await discardPicks(ready);
  if (ref.mounted) await pick.drop();
}

void _logFailure(String event, Object error) => DebugLogger.warning(
  event,
  scope: 'chat/attachments',
  data: {'errorType': error.runtimeType.toString()},
);
