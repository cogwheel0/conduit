import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/providers/local_reply_notification_bridge.dart';
import 'package:conduit/features/notifications/providers/notification_socket_listener.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/features/notifications/services/notification_router.dart';
import 'package:conduit/features/notifications/services/notification_sound_service.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion, libreChatTurnCompletionsProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _reply({String? error}) => ChatMessage(
  id: 'assistant-1',
  role: 'assistant',
  content: '**Done.** The answer is 42.',
  timestamp: DateTime(2026, 10, 10),
  error: error == null ? null : ChatMessageError(content: error),
);

/// A notification center holding waiting alerts an earlier run left.
final class _LeftAlerts implements NotificationDeliveryPort {
  final List<PostedWaitingAlert> posted = [
    (id: 1, tag: 'direct|a', thread: 'direct|chat:c1'),
    (id: 2, tag: 'librechat:lc-1|b', thread: 'librechat:lc-1|chat:c2'),
    (id: 3, tag: 'hermes:h|c', thread: 'hermes:h|hermes:s'),
  ];

  @override
  Future<List<PostedWaitingAlert>> postedWaitingAlerts() async => [...posted];

  @override
  Future<void> cancel(int id, {required String tag}) async =>
      posted.removeWhere((alert) => alert.id == id && alert.tag == tag);

  @override
  int nextNotificationId() => 100;

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const settings = AppSettings(
    notificationsEnabled: true,
    notificationInAppBanner: true,
    notificationChatEnabled: true,
  );

  late List<AppNotification> shown;
  late DirectRunRegistry registry;
  late StreamController<LibreChatTurnCompletion> libreChat;
  late ProviderContainer container;

  void start({
    ActiveView view = const ActiveView(),
    NotificationDeliveryPort? center,
  }) {
    shown = [];
    registry = DirectRunRegistry();
    libreChat = StreamController<LibreChatTurnCompletion>.broadcast();
    addTearDown(libreChat.close);
    final router = NotificationRouter(
      readSettings: () => settings,
      readActiveView: () => view,
      isAppForeground: () => true,
      localNotifications: center ?? LocalNotificationService(),
      sound: const NotificationSoundService(),
      showInAppBanner: shown.add,
      onChannelUnread: (_) {},
    );
    container = ProviderContainer(
      overrides: [
        directRunRegistryProvider.overrideWithValue(registry),
        libreChatTurnCompletionsProvider.overrideWithValue(libreChat.stream),
        notificationRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(container.dispose);
    container.read(localReplyNotificationBridgeProvider);
  }

  Future<void> announce(DirectRunCompletion completion) async {
    final reservation = registry.reserve((
      ownerConversationId: 'owner',
      assistantMessageId: completion.assistantMessageId,
    ), 'profile');
    registry.announceCompletion(reservation, completion);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  test('a finished Direct reply is routed as a direct notification', () async {
    start();
    await announce(
      DirectRunCompletion(
        conversationId: 'direct-local:1',
        message: _reply(),
        runId: 'run-1',
        title: 'Trip ideas',
        storage: ChatStorageKind.directLocal,
      ),
    );

    check(shown).length.equals(1);
    final n = shown.single;
    check(n.kind).equals(NotificationKind.chatCompletion);
    check(n.scope).equals('direct');
    check(n.sourceId).equals('direct-local:1');
    check(n.title).equals('Trip ideas');
    check(n.body).equals('Done. The answer is 42.');
    check(
      n.dedupKey,
    ).equals('direct|direct:direct-local:1:assistant-1:run-1');
  });

  test('a failed Direct reply is routed as replyFailed', () async {
    start();
    await announce(
      DirectRunCompletion(
        conversationId: 'direct-local:1',
        message: _reply(error: 'boom'),
        runId: 'run-1',
        storage: ChatStorageKind.directLocal,
      ),
    );

    check(shown.single.kind).equals(NotificationKind.replyFailed);
  });

  test('nothing shows while that chat is on screen', () async {
    start(view: const ActiveView(chatId: 'direct-local:1'));
    await announce(
      DirectRunCompletion(
        conversationId: 'direct-local:1',
        message: _reply(),
        runId: 'run-1',
        storage: ChatStorageKind.directLocal,
      ),
    );

    check(shown).isEmpty();
  });

  test('a LibreChat reply that finishes reaches the router', () async {
    start();
    libreChat.add(
      LibreChatTurnCompletion(
        accountId: 'lc-1',
        conversationId: 'conv-1',
        message: _reply(),
      ),
    );
    await pumpEventQueue();
    check(shown.single.scope).equals('librechat:lc-1');
  });

  test('a waiting alert an earlier run left goes at launch for a Direct chat, '
      'and once its server says the chat waits no more', () async {
    final center = _LeftAlerts();
    start(center: center);
    await pumpEventQueue();
    check(center.posted.map((alert) => alert.id)).deepEquals([2, 3]);
    container
        .read(waitingChatsReadProvider)
        .add(
          const WaitingChatsRead(NotificationScope.libreChat('lc-1'), {'c2'}),
        );
    await pumpEventQueue();
    check(center.posted.map((alert) => alert.id)).deepEquals([3]);
  });
}
