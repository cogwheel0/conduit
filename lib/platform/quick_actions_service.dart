import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quick_actions/quick_actions.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show systemLanguageTagsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'app_intents_service.dart';
import '../shared/services/navigation_service.dart';
import '../features/chat/voice_call/presentation/voice_call_launcher.dart';
import '../features/chat/voice_call/presentation/voice_call_not_started.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';

import '../shared/theme/theme_providers.dart';

part 'quick_actions_service.g.dart';

const _quickActionNewChat = 'conduit_new_chat';
const _quickActionVoiceCall = 'conduit_voice_call';

/// Registers the platform quick-actions callback as early as possible.
///
/// iOS delivers cold-start quick actions through app lifecycle callbacks before
/// the regular app startup flow finishes. This bootstrap captures those actions
/// immediately and replays them later once Riverpod and navigation are ready.
final class QuickActionsBootstrap {
  QuickActionsBootstrap._();

  static final QuickActions _quickActions = const QuickActions();
  static final ListQueue<_QuickActionEvent> _pendingEvents =
      ListQueue<_QuickActionEvent>();
  static final StreamController<_QuickActionEvent> _eventsController =
      StreamController<_QuickActionEvent>.broadcast();

  static Future<void>? _initializeFuture;
  static int _nextEventId = 0;

  static QuickActions get quickActions => _quickActions;
  static Stream<_QuickActionEvent> get _events => _eventsController.stream;

  static Future<void> initialize() {
    if (kIsWeb) return Future<void>.value();
    if (!Platform.isIOS && !Platform.isAndroid) {
      return Future<void>.value();
    }
    return _initializeFuture ??= _quickActions.initialize(_recordAction);
  }

  static List<_QuickActionEvent> _takePendingEvents() {
    final events = _pendingEvents.toList(growable: false);
    _pendingEvents.clear();
    return events;
  }

  static void _recordAction(String type) {
    if (type.isEmpty) return;
    final event = _QuickActionEvent(id: _nextEventId++, type: type);
    _pendingEvents.addLast(event);
    _eventsController.add(event);
  }
}

@Riverpod(keepAlive: true)
class QuickActionsCoordinator extends _$QuickActionsCoordinator {
  final ListQueue<({_QuickActionEvent event, FrontRequest request})>
  _pendingEvents = ListQueue();
  final Set<int> _seenEventIds = <int>{};

  StreamSubscription<_QuickActionEvent>? _eventsSubscription;
  Timer? _shortcutRefreshTimer;
  Timer? _actionRetryTimer;
  bool _isProcessing = false;

  @override
  FutureOr<void> build() {
    if (kIsWeb) return Future<void>.value();
    if (!Platform.isIOS && !Platform.isAndroid) {
      return Future<void>.value();
    }

    _eventsSubscription = QuickActionsBootstrap._events.listen(_enqueueEvent);

    ref.onDispose(() {
      _shortcutRefreshTimer?.cancel();
      _actionRetryTimer?.cancel();
      unawaited(_eventsSubscription?.cancel() ?? Future<void>.value());
    });

    for (final event in QuickActionsBootstrap._takePendingEvents()) {
      _enqueueEvent(event);
    }

    _scheduleShortcutRefresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduleShortcutRefresh(delay: const Duration(milliseconds: 48));
      unawaited(_maybeProcessPendingActions());
    });

    ref.listen<Locale?>(appLocaleProvider, (prev, next) {
      _scheduleShortcutRefresh();
    });
    ref.listen(systemLanguageTagsProvider, (_, _) {
      _scheduleShortcutRefresh();
    });
    ref.listen<bool>(voiceCallAllowedProvider, (_, _) {
      _scheduleShortcutRefresh();
    });
    ref.listen<bool>(chatEntryReadyProvider, (prev, next) {
      unawaited(_maybeProcessPendingActions());
    });
    ref.listen(selectedModelProvider, (prev, next) {
      if (next != null) {
        unawaited(_maybeProcessPendingActions());
      }
    });
  }

  void _scheduleShortcutRefresh({
    Duration delay = const Duration(milliseconds: 16),
  }) {
    _shortcutRefreshTimer?.cancel();
    _shortcutRefreshTimer = Timer(delay, () {
      if (!ref.mounted) return;
      unawaited(_setShortcuts());
    });
  }

  Future<void> _setShortcuts() async {
    final titles = _resolveTitles();
    try {
      await QuickActionsBootstrap.quickActions.setShortcutItems([
        ShortcutItem(
          type: _quickActionNewChat,
          localizedTitle: titles.newChat,
          icon: _picture('ic_shortcut_new_chat'),
        ),
        if (ref.read(voiceCallAllowedProvider))
          ShortcutItem(
            type: _quickActionVoiceCall,
            localizedTitle: titles.voiceCall,
            icon: _picture('ic_shortcut_voice_call'),
          ),
      ]);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'quick-actions-register',
        scope: 'platform',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Android's drawable [name], which `res/raw/keep.xml` keeps in the release
  /// build. The iPhone's app has no such pictures.
  static String? _picture(String name) => Platform.isAndroid ? name : null;

  _QuickActionTitles _resolveTitles() {
    final l10n = currentAppLocalizations();
    return _QuickActionTitles(
      newChat: l10n.newChat,
      voiceCall: l10n.voiceCallTitle,
    );
  }

  void _enqueueEvent(_QuickActionEvent event) {
    if (!_seenEventIds.add(event.id)) return;
    // Nothing comes of it, so nothing gives way to it.
    if (event.type != _quickActionNewChat &&
        event.type != _quickActionVoiceCall) {
      DebugLogger.info('Unknown quick action: ${event.type}');
      return;
    }
    // One before it that still waits gives way, and so does it to a later one.
    _pendingEvents.addLast((event: event, request: askForFront(ref.read)));
    unawaited(_maybeProcessPendingActions());
  }

  Future<void> _maybeProcessPendingActions() async {
    if (_isProcessing || _pendingEvents.isEmpty) return;
    _isProcessing = true;

    try {
      while (_pendingEvents.isNotEmpty) {
        if (NavigationService.currentRoute == null) {
          _scheduleRetry();
          return;
        }

        final authState = ref.read(authNavigationStateProvider);
        final dispatchIndex = quickActionDispatchIndex(
          queuedTypes: _pendingEvents
              .map((pending) => pending.event.type)
              .toList(growable: false),
          chatReady: ref.read(chatEntryReadyProvider),
          voiceCanBypassAuthLoading: voiceCallCanResolveWithoutOpenWebUiAuth(
            ref,
          ),
        );
        if (dispatchIndex == null) {
          if (authState == AuthNavigationState.loading) {
            _scheduleRetry();
          }
          return;
        }

        final pending = _pendingEvents.elementAt(dispatchIndex);
        _pendingEvents.remove(pending);
        if (!pending.request.isNewest) continue;
        await _dispatch(pending.event.type, pending.request);
      }
    } finally {
      _isProcessing = false;
    }
  }

  void _scheduleRetry() {
    _actionRetryTimer?.cancel();
    _actionRetryTimer = Timer(const Duration(milliseconds: 150), () {
      if (!ref.mounted) return;
      unawaited(_maybeProcessPendingActions());
    });
  }

  Future<void> _dispatch(String type, FrontRequest request) async {
    switch (type) {
      case _quickActionNewChat:
        await ref
            .read(appIntentCoordinatorProvider.notifier)
            .openChatFromExternal(
              asked: request,
              focusComposer: true,
              resetChat: true,
            );
        return;
      case _quickActionVoiceCall:
        try {
          await ref
              .read(appIntentCoordinatorProvider.notifier)
              .startVoiceCallFromExternal(asked: request);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'quick-actions-voice',
            scope: 'platform',
            error: error,
            stackTrace: stackTrace,
          );
          if (error is VoiceCallStartException && error.chatCovered) return;
          final chat = await ref
              .read(appIntentCoordinatorProvider.notifier)
              .openChatFromExternal(
                asked: request,
                focusComposer: true,
                resetChat: true,
              );
          if (chat == null) return;
          final context = NavigationService.context;
          if (context == null || !context.mounted) return;
          sayVoiceCallNotStarted(context, error);
        }
        return;
    }
  }
}

@visibleForTesting
int? quickActionDispatchIndex({
  required List<String> queuedTypes,
  required bool chatReady,
  required bool voiceCanBypassAuthLoading,
}) {
  if (queuedTypes.isEmpty) return null;
  if (chatReady) return 0;

  final voiceIndex = queuedTypes.indexOf(_quickActionVoiceCall);
  if (voiceIndex < 0) return null;
  if (!voiceCanBypassAuthLoading) return null;
  return voiceIndex;
}

class _QuickActionEvent {
  const _QuickActionEvent({required this.id, required this.type});

  final int id;
  final String type;
}

class _QuickActionTitles {
  const _QuickActionTitles({required this.newChat, required this.voiceCall});

  final String newChat;
  final String voiceCall;
}
