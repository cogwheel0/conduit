import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:home_widget/home_widget.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/services/share_staging_cleanup.dart'
    show cleanupTerminalAttachmentFile, takePickedFile;
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';

import '../features/chat/services/file_attachment_service.dart';
import '../features/chat/voice_call/presentation/voice_call_launcher.dart';
import '../features/chat/voice_call/presentation/voice_call_not_started.dart';

import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';


import 'package:conduit_core/utils/debug_logger.dart';

import 'app_intents_service.dart';
import 'conduit_links.dart';
import '../core/services/media_upload_controller.dart';
import '../shared/services/navigation_service.dart';
import 'way_to_chat.dart';

part 'home_widget_service.g.dart';

/// Widget action identifiers matching native widget implementations.
class WidgetActions {
  static const String newChat = 'new_chat';
  static const String mic = 'mic';
  static const String camera = 'camera';
  static const String photos = 'photos';
  static const String clipboard = 'clipboard';
}

/// App group identifier for iOS widget data sharing.
const String _releaseAppGroupId = 'group.app.cogwheel.conduit';
const String _debugAppGroupId = 'group.app.cogwheel.conduit.x2662v5dt2.debug';

String get _appGroupId => kReleaseMode ? _releaseAppGroupId : _debugAppGroupId;

/// Android widget provider class name.
const String _qualifiedAndroidWidgetName =
    'app.cogwheel.conduit.ConduitWidgetProvider';

/// iOS widget kind identifier.
const String _iOSWidgetKind = 'ConduitWidget';

/// Handles home screen widget interactions for Android and iOS.
///
/// The widget provides quick actions:
/// - New Chat: Start a fresh conversation
/// - Camera: Take a photo and attach to chat
/// - Photos: Pick from gallery and attach to chat
/// - Clipboard: Paste clipboard content as prompt
@Riverpod(keepAlive: true)
class HomeWidgetCoordinator extends _$HomeWidgetCoordinator {
  StreamSubscription<Uri?>? _widgetClickSubscription;
  ({Uri uri, FrontRequest asked})? _pending;

  @override
  FutureOr<void> build() async {
    if (kIsWeb) return;
    if (!Platform.isIOS && !Platform.isAndroid) return;

    await _initialize();

    ref.onDispose(() {
      _widgetClickSubscription?.cancel();
    });
  }

  Future<void> _initialize() async {
    try {
      // Set app group for iOS data sharing
      if (Platform.isIOS) {
        await HomeWidget.setAppGroupId(_appGroupId);
      }

      // Handle widget clicks
      _widgetClickSubscription = HomeWidget.widgetClicked.listen(
        open,
        onError: (error) {
          DebugLogger.error(
            'home-widget-stream',
            scope: 'widget',
            error: error,
          );
        },
      );

      // Check for initial launch from widget
      final initialUri = await HomeWidget.initiallyLaunchedFromHomeWidget();
      if (initialUri != null) {
        DebugLogger.log('Widget: launched the app', scope: 'widget');
        unawaited(openOnceReady(initialUri));
      }

      DebugLogger.log('Home widget service initialized', scope: 'widget');
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-init',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// [open]s [uri] once the router and chat are ready, as the app starts or
  /// its account signs in. The last one asked for opens.
  Future<void> openOnceReady(Uri uri) async {
    if (_isForTheLinks(uri)) return ref.read(conduitLinksProvider).open('$uri');
    _pending = (uri: uri, asked: askForFront(ref.read));

    // Wait for router to be attached first
    for (var i = 0; i < 50; i++) {
      // Try for up to 5 seconds
      await Future<void>.delayed(const Duration(milliseconds: 100));

      if (NavigationService.currentRoute != null) {
        DebugLogger.log(
          'Widget: Router ready, waiting for chat readiness',
          scope: 'widget',
        );
        break;
      }
    }

    if (NavigationService.currentRoute == null) {
      DebugLogger.log(
        'Widget: Timeout waiting for router, clearing pending action',
        scope: 'widget',
      );
      _pending = null;
      return;
    }

    // Check if action was already processed by stream handler while waiting
    if (_pending == null) return;

    final pendingUri = _pending?.uri;
    if (pendingUri != null &&
        homeWidgetVoiceActionCanDispatch(
          pendingUri,
          canBypassOpenWebUiAuth: voiceCallCanResolveWithoutOpenWebUiAuth(ref),
        )) {
      await _openPending();
      return;
    }

    // Non-voice actions wait until chat is reachable.
    for (var i = 0; i < 300; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));

      if (!ref.mounted) {
        DebugLogger.log(
          'Widget: Provider disposed while waiting for chat readiness',
          scope: 'widget',
        );
        _pending = null;
        return;
      }

      final pendingUri = _pending?.uri;
      if (pendingUri != null &&
          homeWidgetVoiceActionCanDispatch(
            pendingUri,
            canBypassOpenWebUiAuth: voiceCallCanResolveWithoutOpenWebUiAuth(
              ref,
            ),
          )) {
        await _openPending();
        return;
      }

      // Accountless Direct/Hermes installs are ready without an Open WebUI
      // session; otherwise keep waiting because the user might be signing in.
      if (ref.read(chatEntryReadyProvider)) {
        DebugLogger.log(
          'Widget: Chat ready, processing pending action',
          scope: 'widget',
        );
        await _openPending();
        return;
      }
    }

    DebugLogger.log(
      'Widget: Timeout waiting for chat readiness, clearing pending action',
      scope: 'widget',
    );
    _pending = null;
  }

  /// [open]s what waited, unless something asked for since took its place.
  Future<void> _openPending() async {
    final pending = _pending;
    _pending = null;
    if (pending == null || gaveWay(ref.read, pending.asked)) return;
    await open(pending.uri, asked: pending.asked);
  }

  /// Whether [uri] is none of the widget's own: a link that names it as its
  /// sender, or nothing this app opens, for which a new chat would be wrong.
  /// Links wait for the app themselves, and take a place once one is taken.
  static bool _isForTheLinks(Uri uri) {
    final action = homeWidgetActionOf(uri);
    return action != null &&
        action.isNotEmpty &&
        !const {
          WidgetActions.newChat,
          WidgetActions.mic,
          WidgetActions.camera,
          WidgetActions.photos,
          WidgetActions.clipboard,
        }.contains(action);
  }

  /// Does what [uri], the widget's, asks for. [asked] is the request it comes
  /// with, when it waited.
  Future<void> open(Uri? uri, {FrontRequest? asked}) async {
    if (uri == null) return;
    if (_isForTheLinks(uri)) return ref.read(conduitLinksProvider).open('$uri');

    // If router isn't ready yet, store for later
    if (NavigationService.currentRoute == null) {
      DebugLogger.log(
        'Widget: Router not ready, storing action for later',
        scope: 'widget',
      );
      unawaited(openOnceReady(uri));
      return;
    }

    final action = homeWidgetActionOf(uri);
    // Kept through what is waited for below: the clipboard, say.
    final request = asked ?? askForFront(ref.read);
    if (action == null || action.isEmpty) {
      // Default action: open new chat
      await _handleNewChat(request);
      return;
    }

    switch (action) {
      case WidgetActions.newChat:
        await _handleNewChat(request);
        break;
      case WidgetActions.mic:
        await _handleMic(request);
        break;
      case WidgetActions.camera:
        await _handleCamera(request);
        break;
      case WidgetActions.photos:
        await _handlePhotos(request);
        break;
      case WidgetActions.clipboard:
        await _handleClipboard(request);
        break;
    }
  }

  Future<void> _handleNewChat(FrontRequest asked) async {
    DebugLogger.log('Widget: Starting new chat', scope: 'widget');
    await _waitForNavigation();
    await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(
          asked: asked,
          focusComposer: true,
          resetChat: true,
        );
  }

  Future<void> _handleMic(FrontRequest asked) async {
    DebugLogger.log('Widget: Starting voice call', scope: 'widget');
    await _waitForNavigation();
    try {
      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .startVoiceCallFromExternal(asked: asked);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-mic',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
      if (error is VoiceCallStartException && error.chatCovered) return;
      // Fall back to opening chat with focus
      final chat = await ref
          .read(appIntentCoordinatorProvider.notifier)
          .openChatFromExternal(
            asked: asked,
            focusComposer: true,
            resetChat: true,
          );
      if (chat == null) return;
      final context = NavigationService.context;
      if (context == null || !context.mounted) return;
      sayVoiceCallNotStarted(context, error);
    }
  }

  Future<void> _handleCamera(FrontRequest asked) async {
    DebugLogger.log('Widget: Opening camera', scope: 'widget');
    await _waitForNavigation();

    // Navigate to chat first
    final request = await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(
          asked: asked,
          focusComposer: false,
          resetChat: true,
          brings: true,
        );
    if (request == null) return;

    // Wait for navigation to settle
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Attachments route through the selected model's transport.
    if (!await waitForChatEntryReady(ref, requireModel: true)) {
      DebugLogger.log('Widget: Chat not ready for camera', scope: 'widget');
      return;
    }
    if (!request.stands) return;

    try {
      final image = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.camera),
      );

      if (image != null) {
        final picked = await compressPickedImage(await _pickedAttachment(image));
        // The chat it is for may have given way to another.
        if (!request.stands) return await _drop([picked]);
        _attach(picked);
        _focusComposer();
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-camera',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _handlePhotos(FrontRequest asked) async {
    DebugLogger.log('Widget: Opening photo picker', scope: 'widget');
    await _waitForNavigation();

    // Navigate to chat first
    final request = await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(
          asked: asked,
          focusComposer: false,
          resetChat: true,
          brings: true,
        );
    if (request == null) return;

    // Wait for navigation to settle
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Attachments route through the selected model's transport.
    if (!await waitForChatEntryReady(ref, requireModel: true)) {
      DebugLogger.log('Widget: Chat not ready for photos', scope: 'widget');
      return;
    }
    if (!request.stands) return;

    try {
      final images = await openPhotoPicker(
        (picker) => picker.pickMultiImage(),
      );

      if (images.isNotEmpty) {
        final attachments = await Future.wait(
          images.map(
            (image) async => compressPickedImage(await _pickedAttachment(image)),
          ),
        );
        if (!request.stands) return await _drop(attachments);
        attachments.forEach(_attach);
        _focusComposer();
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-photos',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _handleClipboard(FrontRequest asked) async {
    DebugLogger.log('Widget: Pasting from clipboard', scope: 'widget');
    await _waitForNavigation();

    try {
      final clipboardData = await Clipboard.getData(Clipboard.kTextPlain);
      final text = clipboardData?.text?.trim();

      if (text == null || text.isEmpty) {
        DebugLogger.log('Widget: Clipboard is empty', scope: 'widget');
        // Still open chat even if clipboard is empty
        await ref
            .read(appIntentCoordinatorProvider.notifier)
            .openChatFromExternal(
              asked: asked,
              focusComposer: true,
              resetChat: true,
            );
        return;
      }

      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .openChatFromExternal(
            asked: asked,
            prompt: text,
            focusComposer: true,
            resetChat: true,
          );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-clipboard',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
      // Fall back to just opening chat
      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .openChatFromExternal(
            asked: asked,
            focusComposer: true,
            resetChat: true,
          );
    }
  }

  /// Wait for the navigation system to be ready.
  Future<void> _waitForNavigation() async {
    // Wait for bindings to be initialized
    WidgetsBinding.instance.addPostFrameCallback((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  /// The app's copies of what was picked: nothing else takes them away.
  Future<void> _drop(List<LocalAttachment> picked) async {
    for (final attachment in picked) {
      await cleanupTerminalAttachmentFile(attachment.file.path);
    }
  }

  Future<LocalAttachment> _pickedAttachment(XFile image) async =>
      LocalAttachment(
        file: await takePickedFile(image.path),
        displayName: path.basename(image.path),
      );

  void _attach(LocalAttachment attachment) {
    if (!ref.mounted) return;

    // Warm the attachment service
    ref.read(fileAttachmentServiceProvider);
    final notifier = ref.read(attachedFilesProvider.notifier);
    final mediaUpload = ref.read(mediaUploadControllerProvider);
    final file = attachment.file;

    notifier.addFiles([attachment]);

    // Fire the upload concurrently: upload() blocks until terminal status, so
    // awaiting it here would serialize a multi-photo pick (each upload waiting
    // for the previous one to finish).
    unawaited(() async {
      try {
        await mediaUpload.upload(
          filePath: file.path,
          fileName: attachment.displayName,
          fileSize: await file.length(),
        );
      } catch (error, stackTrace) {
        DebugLogger.error(
          'home-widget-upload',
          scope: 'widget',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }());
  }

  /// Bumps [inputFocusTriggerProvider] once so the composer takes focus after
  /// attachments are added — independent of when the uploads finish.
  void _focusComposer() {
    if (!ref.mounted) return;
    final tick = ref.read(inputFocusTriggerProvider);
    ref.read(inputFocusTriggerProvider.notifier).set(tick + 1);
  }

  /// Update widget data displayed on home screen.
  ///
  /// Call this when app state changes that should be reflected in widget.
  Future<void> updateWidgetData() async {
    if (kIsWeb) return;
    if (!Platform.isIOS && !Platform.isAndroid) return;

    try {
      // For now, we just trigger a widget update
      // In the future, we could pass data like recent conversations

      if (Platform.isAndroid) {
        await HomeWidget.updateWidget(
          qualifiedAndroidName: _qualifiedAndroidWidgetName,
        );
      } else if (Platform.isIOS) {
        await HomeWidget.updateWidget(iOSName: _iOSWidgetKind);
      }

      DebugLogger.log('Widget data updated', scope: 'widget');
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-update',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

@visibleForTesting
String? homeWidgetActionOf(Uri uri) =>
    uri.host.isNotEmpty ? uri.host : uri.pathSegments.firstOrNull;

@visibleForTesting
bool homeWidgetVoiceActionCanDispatch(
  Uri uri, {
  required bool canBypassOpenWebUiAuth,
}) {
  return homeWidgetActionOf(uri) == WidgetActions.mic && canBypassOpenWebUiAuth;
}
