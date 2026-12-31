import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show personInChargeProvider;

import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/utils/current_localizations.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider, hermesApiServiceProvider;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';

import '../services/calendar_reminder_scheduler.dart';
import '../services/local_notification_service.dart';
import '../services/notification_tap_router.dart';

import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_core/features/notifications/services/openable_notification.dart';

import '../../../platform/native_chat_page.dart'
    show NativeChatPage, flutterPageCoveredProvider;
import '../../../platform/native_screens.dart'
    show nativeScreenFinishedProvider, nativeScreenPushedProvider;
import '../services/notification_router.dart';
import '../services/notification_sound_service.dart';

part 'notification_socket_listener.g.dart';

const _classifier = NotificationEventClassifier();

/// Builds the [NotificationRouter], wiring it to live app state. keepAlive so
/// its dedup memory persists across socket re-binds.
@Riverpod(keepAlive: true)
NotificationRouter notificationRouter(Ref ref) {
  // A native screen pushed over the app hides Flutter's page: a banner there
  // goes unseen, and the chat under it is not on screen.
  final screenPushed = ref.read(nativeScreenPushedProvider);
  late final NotificationRouter router;
  final banners = _Banners(ref);
  router = NotificationRouter(
    readSettings: () => ref.read(appSettingsProvider),
    readActiveView: () => ref.read(activeViewProvider),
    isAppForeground: () => _isAppForeground() && !screenPushed.value,
    bannerSeen: () => !ref.read(flutterPageCoveredProvider)(),
    bannerWaits: () => NativeSheetBridge.instance.covering.value,
    inUse: () => (
      ref.read(personInChargeProvider),
      ref.read(hermesActiveConnectionIdProvider),
    ),
    localNotifications: ref.read(localNotificationServiceProvider),
    sound: ref.read(notificationSoundServiceProvider),
    showInAppBanner: (n) => _showInAppBanner(ref, n, router, banners),
    onChannelUnread: (n) => _bumpChannelUnread(ref, n),
    // The ledger the push extension shares: a socket notification and a push
    // for the same event never both show.
    claim: (dedupKey, localNotificationId) =>
        _claimForPush(ref, dedupKey, localNotificationId),
    scopeNotificationsEnabled: (scope) => notificationsEnabledForScope(
      scope,
      activeValue: ref.read(appSettingsProvider).notificationsEnabled,
    ),
    pushCovers: (notification) => pushCoversNotification(
      ref.read(pushStateIfUsedProvider),
      notification,
      watches: ref.read(hermesPushWatchesProvider),
      sessionAuthority: (connectionId) => ref
          .read(hermesPushWatchesProvider)
          .sessionAuthority(
            connectionId,
            live: hermesDashboardSessionAuthority(
              ref.read(hermesApiServiceProvider),
              connectionId,
            ),
          ),
    ),
  );
  // What isAppForeground and bannerSeen go by. The router asks them before
  // it acts. A native screen counts once the chat it opened is on screen.
  final uncovered = Listenable.merge([
    ref.read(nativeScreenFinishedProvider),
    NativeChatPage.instance.covering,
    NativeSheetBridge.instance.covering,
  ])..addListener(router.appInFront);
  ref.onDispose(() => uncovered.removeListener(router.appInFront));
  final lifecycle = ref
      .read(appLifecycleProvider)
      .changes
      .listen((_) => router.appInFront());
  ref.onDispose(lifecycle.cancel);
  return router;
}

/// Whether a push will report [notification]'s event: push is on for its
/// scope (turned on, not opted out, and a test push decrypted on this
/// device), and for a Hermes reply, the plugin pushes its session's turns
/// ([hermesPushCovers]: the watch and the plugin's version as the turn
/// started, and on a dashboard its wire, from [sessionAuthority]). An Open WebUI reply pushes only when the account notifies
/// for all chats: with [PushOrigin.conduit] the server pushes a reply only
/// to a request Conduit sent, which the app cannot tell from the event. A
/// chat waiting for the user pushes only where the subscription asks for
/// `waiting` (a Hermes plugin that sends it), and then exactly when a reply
/// in that session would.
@visibleForTesting
bool pushCoversNotification(
  PushState? push,
  AppNotification notification, {
  required HermesPushWatches watches,
  bool? Function(String connectionId)? sessionAuthority,
}) {
  if (push == null || !push.enabled) return false;
  final target = push.targets[notification.scope];
  if (target == null ||
      target.optedOut ||
      (target.status != PushStatus.on &&
          target.status != PushStatus.updateAvailable) ||
      (notification.kind == NotificationKind.chatWaiting &&
          !_waitingPushed(target, notification, watches))) {
    return false;
  }
  return switch (target.target) {
    HermesPushTarget(:final connectionId, :final mode) => hermesPushCovers(
      mode: mode,
      watched: watches.watchedForTurn(connectionId, notification.sourceId),
      versionSettled: watches.versionSettledForTurn(
        connectionId,
        notification.sourceId,
      ),
      pluginVersion: target.pluginVersion,
      sessionAuthority: sessionAuthority?.call(connectionId),
    ),
    OpenWebUiPushTarget() =>
      notification.kind == NotificationKind.channelMessage ||
          target.origin == PushOrigin.any,
  };
}

/// Whether the plugin queued a push for [notification]'s waiting prompt: the
/// subscription asks for `waiting`, and asked for it as the prompt's turn
/// started (the plugin decides as the prompt opens; one asked for since
/// queued nothing), with the plugin's version settled then: in every mode,
/// unlike a reply, a waiting push needs a plugin that sends it.
bool _waitingPushed(
  PushTargetState target,
  AppNotification notification,
  HermesPushWatches watches,
) =>
    target.events.contains('waiting') &&
    switch (target.target) {
      HermesPushTarget(:final connectionId) =>
        (watches.waitingPushedForTurn(connectionId, notification.sourceId) ??
                true) &&
            watches.versionSettledForTurn(connectionId, notification.sourceId),
      _ => false,
    };

Future<bool> _claimForPush(
  Ref ref,
  String dedupKey,
  String? localNotificationId,
) async {
  try {
    return await ref
        .read(pushPlatformPortProvider)
        .claimNotification(
          dedupKey,
          localNotificationId: localNotificationId,
        );
  } catch (error) {
    // Without the ledger nothing else can have shown it.
    DebugLogger.warning(
      'push-claim-failed',
      scope: 'notifications/center',
      data: {'errorType': error.runtimeType.toString()},
    );
    return true;
  }
}

bool _isAppForeground() {
  final state = WidgetsBinding.instance.lifecycleState;
  // Null very early in startup — treat as foreground so banners work.
  return state == null || state == AppLifecycleState.resumed;
}

void _showInAppBanner(
  Ref ref,
  AppNotification notification,
  NotificationRouter router,
  _Banners banners,
) {
  final context = NavigationService.navigatorKey.currentContext;
  if (context == null) return;
  final l10n = currentAppLocalizations();
  final before = router.signOutMark(notification.scope);
  final notice = AdaptiveSnackBar.show(
    context,
    message: notificationBannerText(notification, l10n),
    type: AdaptiveSnackBarType.info,
    maxLines: 3,
    whileMeant: () =>
        ref.mounted &&
        router.signOutMark(notification.scope) == before &&
        !ref.read(activeViewProvider).isViewing(notification),
    action: l10n.notificationViewAction,
    onActionPressed: () => unawaited(
      ref.read(notificationTapRouterProvider).openNotification(notification),
    ),
  );
  banners.shown(notification, notice);
}

/// The banners there are, each taken away once what it is about is on screen, as
/// the system's notifications of a chat are: with a screen reader on, one
/// stays until then or until it is pressed.
class _Banners {
  _Banners(Ref ref) {
    // The container's: nothing watches the router's provider, and a listener of
    // its own would pause.
    final views = ref.container.listen(activeViewProvider, (_, view) {
      final seen = [
        for (final banner in _shown)
          if (view.isViewing(banner.notification)) banner,
      ];
      if (seen.isEmpty) return;
      _shown.removeWhere(seen.contains);
      // A page can say so while it is built, when no notice may change.
      scheduleMicrotask(() {
        for (final banner in seen) {
          banner.notice();
        }
      });
    });
    ref.onDispose(views.close);
  }

  final _shown = <({AppNotification notification, ShownNotice notice})>[];

  void shown(AppNotification notification, ShownNotice notice) => _shown
    ..removeWhere((banner) => !banner.notice.isThere)
    ..add((notification: notification, notice: notice));
}

void _bumpChannelUnread(Ref ref, AppNotification notification) => ref
    .read(channelsListProvider.notifier)
    .bumpUnread(notification.sourceId, postedAt: notification.postedAt);

/// Single global subscriber that turns socket events into notifications.
///
/// Mirrors `ActiveChatsSync._bindSocket`: one chat handler + one channel
/// handler, both `requireFocus:false`, re-bound on socket change and on
/// reconnect. The [NotificationRouter] (not this class) owns all gating, so the
/// listener can run unconditionally — when notifications are disabled the router
/// simply drops everything.
@Riverpod(keepAlive: true)
class NotificationSocketListener extends _$NotificationSocketListener {
  SocketEventSubscription? _chatSub;
  SocketEventSubscription? _channelSub;
  StreamSubscription<void>? _reconnectSub;
  SocketService? _boundSocket;

  @override
  void build() {
    ref.onDispose(() {
      _chatSub?.dispose();
      _channelSub?.dispose();
      _reconnectSub?.cancel();
      _boundSocket?.roomsJoinedHandler = null;
    });

    _bindSocket(ref.read(socketServiceProvider));
    ref.listen<SocketService?>(socketServiceProvider, (_, next) {
      _bindSocket(next);
    });
  }

  void _bindSocket(SocketService? socket) {
    if (identical(socket, _boundSocket)) return;
    _boundSocket?.roomsJoinedHandler = null;
    _boundSocket = socket;
    _chatSub?.dispose();
    _chatSub = null;
    _channelSub?.dispose();
    _channelSub = null;
    _reconnectSub?.cancel();
    _reconnectSub = null;
    if (socket == null) return;

    // Wildcard handlers (all selectors null) so we see every chat/channel event.
    _chatSub = socket.addChatEventHandler(
      requireFocus: false,
      handler: (event, _) => _onChatEvent(event),
    );
    _channelSub = socket.addChannelEventHandler(
      requireFocus: false,
      handler: (event, _) => _onChannelEvent(event),
    );

    socket.roomsJoinedHandler = () =>
        ref.read(channelsListProvider.notifier).onRoomsJoined();

    // Unread counts can drift while disconnected; reconcile from the server.
    _reconnectSub = socket.onReconnect.listen((_) {
      unawaited(ref.read(channelsListProvider.notifier).refresh(quiet: true));
      // Socket.IO does not replay channel history. Drop every keepAlive family
      // instance so an open thread and a channel reopened later both fetch an
      // authoritative page instead of retaining the pre-disconnect snapshot.
      ref.invalidate(channelMessagesProvider);
      ref.invalidate(threadMessagesProvider);
      // Replies that finished while the socket was down went unseen.
      unawaited(ref.read(calendarReminderSchedulerProvider).sync());
    });
  }

  String get _currentUserId => ref.read(currentUserProvider).value?.id ?? '';

  /// The scope of the account whose socket this is: the active one. Null
  /// before an account settles, when nothing can be attributed to one.
  String? get _scope {
    final accountId = ref.read(settledActiveAccountIdProvider);
    if (accountId == null || accountId.isEmpty) return null;
    return NotificationScope.openWebUi(accountId).value;
  }

  void _onChatEvent(Map<String, dynamic> event) {
    final scope = _scope;
    if (scope == null) return;
    final notification = _classifier.classifyChatEvent(
      event,
      currentUserId: _currentUserId,
      scope: scope,
    );
    if (notification != null) {
      if (isTemporaryChat(notification.sourceId)) {
        unawaited(_routeUnmadeChat(notification));
      } else {
        _route(notification);
      }
      // A finished reply may have added or changed a calendar event through
      // the calendar tool ("remind me at 8").
      if (notification.kind == NotificationKind.chatCompletion) {
        unawaited(ref.read(calendarReminderSchedulerProvider).sync());
      }
    }
  }

  /// Routes a reply in a chat with a `local:` id once its chat is looked up.
  Future<void> _routeUnmadeChat(AppNotification notification) async {
    final signOuts = ref
        .read(notificationRouterProvider)
        .signOutMark(notification.scope);
    final openable = await openableNotification(ref, notification);
    if (openable == null || !ref.mounted || _scope != notification.scope) {
      return;
    }
    _route(openable, signOuts: signOuts);
  }

  void _onChannelEvent(Map<String, dynamic> event) {
    // A mute set here or in another session reaches every channel in the
    // list, open or not, as in Open WebUI's layout handler.
    if (parseChannelMuteEvent(event) case final mute?) {
      ref
          .read(channelsListProvider.notifier)
          .setMuted(mute.channelId, mute.isChannelMuted);
      return;
    }
    final userId = _currentUserId;
    // Until the current user resolves we can't run the self-author filter, so
    // skip rather than risk notifying the user for their own messages.
    if (userId.isEmpty) return;
    final scope = _scope;
    if (scope == null) return;
    final notification = _classifier.classifyChannelEvent(
      event,
      currentUserId: userId,
      scope: scope,
    );
    if (notification != null) {
      unawaited(
        _routeChannelMessage(notification, userId, _messageContent(event)),
      );
    }
  }

  /// The message's own text. The notification's body is a cleaned preview
  /// capped at 200 characters, which can cut off or rewrite a mention.
  static String _messageContent(Map<String, dynamic> event) {
    final envelope = event['data'];
    final data = envelope is Map ? envelope['data'] : null;
    final content = data is Map ? data['content'] : null;
    return content is String ? content : '';
  }

  /// Routes a channel message by the channel's notification setting. Like Open
  /// WebUI, the setting is read from the channel list, or from the channel
  /// itself when the list does not hold it yet, and a message whose channel
  /// cannot be read is not notified.
  Future<void> _routeChannelMessage(
    AppNotification notification,
    String userId,
    String content,
  ) async {
    final muted = await _isChannelMuted(notification.sourceId);
    if (muted == null || !ref.mounted || _currentUserId != userId) return;
    _route(
      notification,
      alert: shouldNotifyChannelMessage(
        isMuted: muted,
        content: content,
        userId: userId,
      ),
    );
  }

  Future<bool?> _isChannelMuted(String channelId) async {
    for (final channel in ref.read(channelsListProvider).value ?? const []) {
      if (channel.id == channelId) return channel.isChannelMuted;
    }
    final api = ref.read(apiServiceProvider);
    if (api == null) return null;
    try {
      return Channel.fromJson(await api.getChannel(channelId)).isChannelMuted;
    } catch (e, st) {
      DebugLogger.error(
        'channel notification setting unavailable',
        error: e,
        stackTrace: st,
        scope: 'notifications/channel',
      );
      return null;
    }
  }

  void _route(
    AppNotification notification, {
    bool alert = true,
    (int, int)? signOuts,
  }) {
    unawaited(
      ref
          .read(notificationRouterProvider)
          .route(notification, alert: alert, signOuts: signOuts)
          .catchError((Object e, StackTrace st) {
            DebugLogger.error(
              'notification routing failed',
              error: e,
              stackTrace: st,
              scope: 'notifications/center',
            );
            return NotificationSurface.suppressed;
          }),
    );
  }
}
