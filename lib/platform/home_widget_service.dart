import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:home_widget/home_widget.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/services/share_staging_cleanup.dart'
    show takePickedFile;
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';

import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/services/conduit_link.dart';

import '../features/chat/services/file_attachment_service.dart';
import '../features/chat/services/shared_link_opener.dart';
import '../features/chat/voice_call/presentation/voice_call_launcher.dart';
import '../features/chat/voice_mode/voice_mode_error_text.dart';

import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';

import '../l10n/app_localizations.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'app_intents_service.dart';
import '../core/services/media_upload_controller.dart';
import '../core/services/native_sheet_bridge.dart';
import '../features/navigation/providers/sidebar_providers.dart';
import '../shared/services/navigation_service.dart';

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

/// Brings the links iOS opens the app with (`ConduitLinkBridge.swift`). On
/// Android they come as the widget's do (`ConduitLinkIntent.kt`).
const MethodChannel _iosLinks = MethodChannel('conduit/links');

/// Handles home screen widget interactions and `conduit://` links for Android
/// and iOS.
///
/// The widget provides quick actions:
/// - New Chat: Start a fresh conversation
/// - Camera: Take a photo and attach to chat
/// - Photos: Pick from gallery and attach to chat
/// - Clipboard: Paste clipboard content as prompt
///
/// Any page or app can open a link ([ConduitLink]): it opens a chat, or a new
/// one with text in the message box, and sends nothing.
@Riverpod(keepAlive: true)
class HomeWidgetCoordinator extends _$HomeWidgetCoordinator {
  StreamSubscription<Uri?>? _widgetClickSubscription;
  Uri? _pendingWidgetAction;

  @override
  FutureOr<void> build() async {
    if (kIsWeb) return;
    if (!Platform.isIOS && !Platform.isAndroid) return;

    if (Platform.isIOS) await _listenForLinks();
    await _initialize();

    ref.onDispose(() {
      _widgetClickSubscription?.cancel();
      if (Platform.isIOS) _iosLinks.setMethodCallHandler(null);
    });
  }

  Future<void> _listenForLinks() async {
    _iosLinks.setMethodCallHandler((call) async {
      if (call.method == 'linkWaiting') await _takeLink();
    });
    await _takeLink();
  }

  Future<void> _takeLink() async {
    try {
      final link = await _iosLinks.invokeMethod<String>('takeLink');
      if (link == null) return;
      // The widget's own actions, a voice call among them, come from the
      // widget alone.
      final uri = parseConduitLink(link) == null ? null : Uri.tryParse(link);
      if (uri == null) {
        DebugLogger.log('Unknown link', scope: 'widget');
        return;
      }
      unawaited(openOnceReady(uri));
    } catch (error, stackTrace) {
      DebugLogger.error(
        'conduit-link',
        scope: 'widget',
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
    }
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
    _pendingWidgetAction = uri;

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
      _pendingWidgetAction = null;
      return;
    }

    // Check if action was already processed by stream handler while waiting
    if (_pendingWidgetAction == null) return;

    final pendingUri = _pendingWidgetAction;
    if (pendingUri != null &&
        homeWidgetVoiceActionCanDispatch(
          pendingUri,
          canBypassOpenWebUiAuth: voiceCallCanResolveWithoutOpenWebUiAuth(ref),
        )) {
      _pendingWidgetAction = null;
      await open(pendingUri);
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
        _pendingWidgetAction = null;
        return;
      }

      final pendingUri = _pendingWidgetAction;
      if (pendingUri != null &&
          homeWidgetVoiceActionCanDispatch(
            pendingUri,
            canBypassOpenWebUiAuth: voiceCallCanResolveWithoutOpenWebUiAuth(
              ref,
            ),
          )) {
        _pendingWidgetAction = null;
        await open(pendingUri);
        return;
      }

      // Accountless Direct/Hermes installs are ready without an Open WebUI
      // session; otherwise keep waiting because the user might be signing in.
      if (ref.read(chatEntryReadyProvider)) {
        DebugLogger.log(
          'Widget: Chat ready, processing pending action',
          scope: 'widget',
        );
        final uri = _pendingWidgetAction;
        _pendingWidgetAction = null;
        await open(uri);
        return;
      }
    }

    DebugLogger.log(
      'Widget: Timeout waiting for chat readiness, clearing pending action',
      scope: 'widget',
    );
    _pendingWidgetAction = null;
  }

  /// Does what [uri], the widget's or a link's, asks for.
  Future<void> open(Uri? uri) async {
    if (uri == null) return;

    // If router isn't ready yet, store for later
    if (NavigationService.currentRoute == null) {
      DebugLogger.log(
        'Widget: Router not ready, storing action for later',
        scope: 'widget',
      );
      unawaited(openOnceReady(uri));
      return;
    }

    switch (parseConduitLink('$uri')) {
      // What such a link names or brings needs the account's chats.
      case ConduitChatLink() || ConduitNewChatLink(text: _?)
          when !ref.read(chatEntryReadyProvider):
        unawaited(openOnceReady(uri));
        return;
      case ConduitChatLink(:final chatId):
        await _openChat(chatId);
        return;
      case ConduitNewChatLink(:final text):
        await _handleNewChat(text);
        return;
      case null:
    }

    final action = homeWidgetActionOf(uri);
    if (action == null || action.isEmpty) {
      // Default action: open new chat
      await _handleNewChat();
      return;
    }

    switch (action) {
      case WidgetActions.mic:
        await _handleMic();
        break;
      case WidgetActions.camera:
        await _handleCamera();
        break;
      case WidgetActions.photos:
        await _handlePhotos();
        break;
      case WidgetActions.clipboard:
        await _handleClipboard();
        break;
      default:
        // It names something this app does not open: a new chat would not be
        // it.
        DebugLogger.log('Unknown widget action', scope: 'widget');
    }
  }

  Future<void> _openChat(String chatId) async {
    await _waitForNavigation();
    if (!ref.mounted) return;
    ref.read(launchHoldProvider).end();
    // Settings is a native sheet over the chat on iOS, and opens from the
    // sidebar, which is no page either.
    await NativeSheetBridge.instance.dismiss();
    if (!ref.mounted) return;
    ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
    final context = NavigationService.context;
    if (context == null || !context.mounted) return;
    await openChatById(context, chatId);
  }

  Future<void> _handleNewChat([String? text]) async {
    DebugLogger.log('Widget: Starting new chat', scope: 'widget');
    await _waitForNavigation();
    await NativeSheetBridge.instance.dismiss();
    if (!ref.mounted) return;
    await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(
          prompt: text,
          focusComposer: true,
          resetChat: true,
        );
  }

  Future<void> _handleMic() async {
    DebugLogger.log('Widget: Starting voice call', scope: 'widget');
    await _waitForNavigation();
    try {
      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .startVoiceCallFromExternal();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'home-widget-mic',
        scope: 'widget',
        error: error,
        stackTrace: stackTrace,
      );
      // Fall back to opening chat with focus
      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .openChatFromExternal(focusComposer: true, resetChat: true);
      final context = NavigationService.context;
      if (context == null || !context.mounted) return;
      final l10n = AppLocalizations.of(context);
      final message = error is VoiceCallStartException && l10n != null
          ? voiceCallStartErrorText(l10n, error)
          : error is StateError
          ? error.message.toString()
          : l10n?.errorMessage ?? 'Unable to start a voice call.';
      AdaptiveSnackBar.show(context, message: message);
    }
  }

  Future<void> _handleCamera() async {
    DebugLogger.log('Widget: Opening camera', scope: 'widget');
    await _waitForNavigation();

    // Navigate to chat first
    await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(focusComposer: false, resetChat: true);

    // Wait for navigation to settle
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Attachments route through the selected model's transport.
    if (!await waitForChatEntryReady(ref, requireModel: true)) {
      DebugLogger.log('Widget: Chat not ready for camera', scope: 'widget');
      return;
    }

    try {
      final image = await openPhotoPicker(
        (picker) => picker.pickImage(source: ImageSource.camera),
      );

      if (image != null) {
        _attach(await compressPickedImage(await _pickedAttachment(image)));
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

  Future<void> _handlePhotos() async {
    DebugLogger.log('Widget: Opening photo picker', scope: 'widget');
    await _waitForNavigation();

    // Navigate to chat first
    await ref
        .read(appIntentCoordinatorProvider.notifier)
        .openChatFromExternal(focusComposer: false, resetChat: true);

    // Wait for navigation to settle
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Attachments route through the selected model's transport.
    if (!await waitForChatEntryReady(ref, requireModel: true)) {
      DebugLogger.log('Widget: Chat not ready for photos', scope: 'widget');
      return;
    }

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

  Future<void> _handleClipboard() async {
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
            .openChatFromExternal(focusComposer: true, resetChat: true);
        return;
      }

      await ref
          .read(appIntentCoordinatorProvider.notifier)
          .openChatFromExternal(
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
          .openChatFromExternal(focusComposer: true, resetChat: true);
    }
  }

  /// Wait for the navigation system to be ready.
  Future<void> _waitForNavigation() async {
    // Wait for bindings to be initialized
    WidgetsBinding.instance.addPostFrameCallback((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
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

/// Provider to trigger home widget initialization at app startup.
final homeWidgetInitializerProvider = Provider<void>((ref) {
  if (kIsWeb) return;
  if (!Platform.isIOS && !Platform.isAndroid) return;

  // Initialize the coordinator which sets up widget click handling
  ref.watch(homeWidgetCoordinatorProvider);
});
