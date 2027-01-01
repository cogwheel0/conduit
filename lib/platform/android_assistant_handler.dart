import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/chat/composer/from_outside.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';

import '../features/chat/services/file_attachment_service.dart';
import '../features/chat/voice_call/presentation/voice_call_launcher.dart';
import '../features/chat/voice_call/presentation/voice_call_not_started.dart';
import '../shared/services/navigation_service.dart';
import '../core/services/media_upload_controller.dart';
import '../features/navigation/providers/conversation_selection_provider.dart';
import '../features/navigation/providers/sidebar_providers.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit/platform/way_to_chat.dart';

final androidAssistantProvider = Provider(
  (ref) => AndroidAssistantHandler(ref),
);

/// A screen the assistant asked to have summarized. The same words asked twice
/// are two requests.
final class ScreenRequest {
  ScreenRequest(this.text);
  final String text;

  /// The account it is for, with the draft when it was asked in a new chat.
  ChatSendOwner? _askedIn;

  /// The chat it is for: the open one, or the one then being opened. Null for
  /// a new chat.
  String? _chatId;

  /// Names the chat it is for, once: from then on it goes there or nowhere.
  void askIn(WidgetRef ref) {
    if (_askedIn != null) return;
    _askedIn = captureChatSendOwner(ref);
    final opening = ref.read(conversationSelectionProvider);
    final open = ref.read(activeConversationProvider);
    _chatId = opening.isLoading
        ? opening.pendingConversationId
        : open == null
        ? null
        : conversationScopedId(open);
  }

  /// The chat [from] is [to] now: a temporary one was saved.
  void chatMoved({required String from, required String to}) {
    if (_chatId == from) _chatId = to;
  }

  /// Whether the chat it is for is the open one, whatever id it has by now.
  /// [firstSend] is the last message that started a chat, and in which draft.
  bool isForOpenChat(
    WidgetRef ref, {
    ({Object? draft, ChatSendPlaceholderHandle handle})? firstSend,
  }) {
    final askedIn = _askedIn;
    if (askedIn == null || !chatSendAccountIsCurrent(ref, askedIn)) {
      return false;
    }
    final open = ref.read(activeConversationProvider);
    if (_chatId case final id?) {
      return open != null &&
          (conversationMatchesScopedId(open, id) ||
              isActiveConversationInPlaceRemap(
                ref,
                id,
                conversationScopedId(open),
              ));
    }
    if (open == null) return chatMutationTokenStillActive(ref, askedIn.chat);
    return firstSend != null &&
        identical(firstSend.draft, askedIn.chat.draft) &&
        firstSend.handle.ownsActiveChat(ref);
  }
}

final screenRequestProvider =
    NotifierProvider<ScreenRequestNotifier, ScreenRequest?>(
      ScreenRequestNotifier.new,
    );

class ScreenRequestNotifier extends Notifier<ScreenRequest?> {
  @override
  ScreenRequest? build() => null;

  void ask(String text) => state = text.isEmpty ? null : ScreenRequest(text);

  /// [request] is over; one asked since still waits.
  void end(ScreenRequest request) {
    if (identical(state, request)) state = null;
  }
}

class AndroidAssistantHandler {
  static const platform = MethodChannel('app.cogwheel.conduit/assistant');
  final Ref _ref;
  final void Function(Ref ref, {required bool brings}) _resetChat;

  AndroidAssistantHandler(
    this._ref, {
    @visibleForTesting
    void Function(Ref ref, {required bool brings}) resetChat =
        _newChatFromOutside,
  }) : _resetChat = resetChat {
    platform.setMethodCallHandler(_handleMethodCall);
    unawaited(_takePendingAction());
  }

  /// A new chat; for something it [brings], the one that goes into.
  static void _newChatFromOutside(Ref ref, {required bool brings}) =>
      brings ? ref.read(fromOutsideProvider).openNewChat() : startNewChat(ref);

  /// Runs what the assistant asked for before this handler listened. A cold
  /// start delivers the request before Dart runs, so Android holds it (#514).
  Future<void> _takePendingAction() async {
    try {
      final pending = await platform.invokeMapMethod<String, Object?>(
        'takePendingAction',
      );
      final method = pending?['method'];
      if (method is! String) return;
      await _handleMethodCall(MethodCall(method, pending?['arguments']));
    } on MissingPluginException {
      // Only Android answers on this channel.
    } catch (e) {
      DebugLogger.log(
        'Failed to take pending assistant action: $e',
        scope: 'assistant',
      );
    }
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    if (call.method == 'analyzeScreen') {
      _ref.read(screenRequestProvider.notifier).ask(call.arguments as String);
    } else if (call.method == 'analyzeScreenshot') {
      final String screenshotPath = call.arguments as String;
      await _processScreenshot(screenshotPath);
    } else if (call.method == 'startVoiceCall') {
      final arguments = call.arguments;
      await _startVoiceCall(
        byAssistant: arguments is Map && arguments['byAssistant'] == true,
      );
    } else if (call.method == 'startNewChat') {
      final arguments = call.arguments;
      await _startNewChat(
        focusComposer: arguments is Map && arguments['focusComposer'] == true,
      );
    }
  }

  /// Brings the chat page itself to the front. The router reports the page
  /// under a pushed one as current, so Settings pushed over chat still reads
  /// as chat; going to chat closes it either way. The sidebar is not a route,
  /// so it is asked to close as well.
  /// Returns false when something asked for later than [request], or chosen by
  /// the user, takes its place.
  Future<bool> _showChat(FrontRequest request) async {
    if (!await comesUp(_ref.read, request)) return false;
    await NavigationService.navigateToChat();
    _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
    return true;
  }

  /// Name prefix of the screenshots the Android assistant session caches.
  static const _screenshotPrefix = 'assistant_screenshot_';

  /// [screenshotPath] with links resolved, when it is a screenshot the
  /// assistant session wrote: a file directly inside the app's cache whose
  /// name starts with [_screenshotPrefix]. Null for any other path. Android
  /// checks this before sending the path; this checks it again.
  Future<String?> _screenshotInCache(String screenshotPath) async {
    try {
      final cache = await (await getTemporaryDirectory())
          .resolveSymbolicLinks();
      final resolved = await File(screenshotPath).resolveSymbolicLinks();
      final inCache =
          path.equals(path.dirname(resolved), cache) &&
          path.basename(resolved).startsWith(_screenshotPrefix) &&
          await FileSystemEntity.isFile(resolved);
      return inCache ? resolved : null;
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _processScreenshot(String requestedPath) async {
    final request = askForFront(_ref.read);
    try {
      final screenshotPath = await _screenshotInCache(requestedPath);
      if (screenshotPath == null) {
        DebugLogger.log(
          'Dropped a screenshot that is not in the app cache',
          scope: 'assistant',
        );
        return;
      }
      DebugLogger.log(
        'Processing screenshot: $screenshotPath',
        scope: 'assistant',
      );

      // Wait for app to be ready (chat reachable and model available)
      if (!await waitForChatEntryReady(_ref, requireModel: true)) {
        DebugLogger.log(
          'App not ready for screenshot processing',
          scope: 'assistant',
        );
        return;
      }

      if (!await _showChat(request)) return;
      if (NavigationService.currentRoute != Routes.chat) return;

      _resetChat(_ref, brings: true);

      // Add screenshot as attachment
      final file = File(screenshotPath);
      if (!await file.exists()) {
        DebugLogger.log(
          'Screenshot file not found: $screenshotPath',
          scope: 'assistant',
        );
        return;
      }

      final svc = _ref.read(fileAttachmentServiceProvider);
      if (svc != null) {
        final attachment = LocalAttachment(
          file: file,
          displayName: path.basename(screenshotPath),
        );

        _ref.read(attachedFilesProvider.notifier).addFiles([attachment]);

        // Drive upload via the shared media-upload controller.
        try {
          await _ref
              .read(mediaUploadControllerProvider)
              .upload(
                filePath: attachment.file.path,
                fileName: attachment.displayName,
                fileSize: await attachment.file.length(),
              );
          DebugLogger.log(
            'Screenshot uploaded successfully',
            scope: 'assistant',
          );
        } catch (e) {
          DebugLogger.log(
            'Failed to upload screenshot: $e',
            scope: 'assistant',
          );
        }
      }
    } catch (e) {
      DebugLogger.log('Failed to process screenshot: $e', scope: 'assistant');
    }
  }

  /// [byAssistant] is false for the Quick Settings tile, which asks the same way.
  Future<void> _startVoiceCall({required bool byAssistant}) async {
    final request = askForFront(_ref.read);
    try {
      DebugLogger.log('Starting voice call from assistant', scope: 'assistant');
      // A cold start can still be signing in or loading models, and a call
      // started then fails back to text chat (#514).
      await waitForChatEntryReady(_ref, requireModel: true);
      if (gaveWay(_ref.read, request)) return;
      await _ref
          .read(voiceCallLauncherProvider)
          .launch(
            startNewConversation: true,
            asked: request,
            byAssistant: byAssistant,
          );

      DebugLogger.log('Voice call page launched', scope: 'assistant');
    } catch (error, stackTrace) {
      DebugLogger.error(
        'voice-call-failed',
        scope: 'assistant',
        error: error,
        stackTrace: stackTrace,
      );
      if (error is VoiceCallStartException && error.chatCovered) return;
      if (gaveWay(_ref.read, request)) return;
      await NavigationService.navigateToChat();
      final context = NavigationService.context;
      if (context == null || !context.mounted) return;
      sayVoiceCallNotStarted(context, error);
    }
  }

  Future<void> _startNewChat({bool focusComposer = false}) async {
    final request = askForFront(_ref.read);
    try {
      DebugLogger.log('Starting new chat from assistant', scope: 'assistant');

      if (!await waitForChatEntryReady(_ref, requireModel: true)) {
        DebugLogger.log('App not ready for new chat', scope: 'assistant');
        return;
      }

      if (!await _showChat(request)) return;
      _resetChat(_ref, brings: false);
      if (focusComposer) {
        // Opening the sidebar turns composer autofocus off, and the composer
        // ignores a focus request until it is back on.
        _ref.read(composerAutofocusEnabledProvider.notifier).set(true);
        final tick = _ref.read(inputFocusTriggerProvider);
        _ref.read(inputFocusTriggerProvider.notifier).set(tick + 1);
      }
      DebugLogger.log('New chat started from assistant', scope: 'assistant');
    } catch (e) {
      DebugLogger.log('Failed to start new chat: $e', scope: 'assistant');
    }
  }
}
