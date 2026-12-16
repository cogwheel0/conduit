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
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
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

  void start({ActiveView view = const ActiveView()}) {
    shown = [];
    registry = DirectRunRegistry();
    libreChat = StreamController<LibreChatTurnCompletion>.broadcast();
    addTearDown(libreChat.close);
    final router = NotificationRouter(
      readSettings: () => settings,
      readActiveView: () => view,
      isAppForeground: () => true,
      localNotifications: LocalNotificationService(),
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

  Future<void> finishLibreChat(LibreChatTurnCompletion completion) async {
    libreChat.add(completion);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  test('a finished LibreChat reply is routed as a LibreChat notification '
      'for its chat', () async {
    start();
    await finishLibreChat(
      LibreChatTurnCompletion(
        accountId: 'lc-1',
        conversationId: 'conv-1',
        message: _reply(),
        title: 'Trip ideas',
      ),
    );

    final n = shown.single;
    check(n.kind).equals(NotificationKind.chatCompletion);
    check(n.scope).equals('librechat:lc-1');
    check(n.sourceId).equals('conv-1');
    check(n.title).equals('Trip ideas');
    check(n.body).equals('Done. The answer is 42.');
    check(n.group).equals('chat:conv-1');
  });

  test('a failed LibreChat reply is routed as replyFailed', () async {
    start();
    await finishLibreChat(
      LibreChatTurnCompletion(
        accountId: 'lc-1',
        conversationId: 'conv-1',
        message: _reply(error: 'boom'),
      ),
    );

    check(shown.single.kind).equals(NotificationKind.replyFailed);
  });

  test('a LibreChat reply shows unless its chat is on screen in its own '
      'account', () async {
    final reply = LibreChatTurnCompletion(
      accountId: 'lc-1',
      conversationId: 'conv-1',
      message: _reply(),
    );
    start(
      view: const ActiveView(chatId: 'conv-1', libreChatAccountId: 'lc-1'),
    );
    await finishLibreChat(reply);
    check(shown).isEmpty();

    start(
      view: const ActiveView(chatId: 'conv-1', libreChatAccountId: 'lc-2'),
    );
    await finishLibreChat(reply);
    check(shown).length.equals(1);
  });
}
