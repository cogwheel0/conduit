import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/providers/local_reply_notification_bridge.dart';
import 'package:conduit/features/notifications/providers/notification_socket_listener.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/features/notifications/services/notification_router.dart';
import 'package:conduit/features/notifications/services/notification_sound_service.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatDatabaseRepository, ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart'
    show chatDatabaseRepositoryProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion, libreChatTurnCompletionsProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show kWaitingAlertGrace;
import 'package:conduit_core/features/notifications/services/missed_answer_ends.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/chat_stubs.dart';

ChatMessage _reply({String? error}) => ChatMessage(
  id: 'assistant-1',
  role: 'assistant',
  content: '**Done.** The answer is 42.',
  timestamp: DateTime(2026, 10, 10),
  error: error == null ? null : ChatMessageError(content: error),
);

class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'acct-1';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const settings = AppSettings(
    notificationsEnabled: true,
    notificationInAppBanner: true,
    notificationChatEnabled: true,
    notificationWaitingEnabled: true,
  );

  late List<AppNotification> shown;
  late AppDatabase chats;
  late DirectRunRegistry registry;
  late StreamController<LibreChatTurnCompletion> libreChat;
  late ProviderContainer container;

  void start({ActiveView view = const ActiveView(), String? open}) {
    shown = [];
    chats = AppDatabase(NativeDatabase.memory());
    addTearDown(chats.close);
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
        activeConversationProvider.overrideWith(() => OpenChatStub(open)),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        chatDatabaseRepositoryProvider.overrideWithValue(
          ChatDatabaseRepository(
            openWebUiDatabase: chats,
            directLocalDatabase: chats,
          ),
        ),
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

  test('an Open WebUI answer whose last event was missed is routed under that '
      "event's key", () async {
    start();
    container
        .read(missedAnswerEndsProvider)
        .add(
          appNotificationForMissedEnd(
            _reply(),
            accountId: 'acct-1',
            chatId: 'chat-1',
            messageId: 'assistant-1',
            title: 'Trip ideas',
          ),
        );
    await Future<void>.delayed(Duration.zero);
    check(shown.single.dedupKey).equals('owui:acct-1|chat:chat-1:assistant-1');
  });

  void leave() =>
      (container.read(activeConversationProvider.notifier) as OpenChatStub)
          .leave();

  // A temporary chat is stored nowhere: once left there is nothing to open.
  test('a Direct reply in a temporary chat is told only while the chat is '
      'open', () async {
    for (final left in [false, true]) {
      start(open: 'local:harbour');
      if (left) leave();
      await announce(
        DirectRunCompletion(
          conversationId: 'local:harbour',
          message: _reply(),
          runId: 'run-1',
        ),
      );
      check(because: 'left: $left', shown).length.equals(left ? 0 : 1);
    }
  });

  test('a question in a temporary chat left before its alert is due does not '
      'alert', () {
    for (final scope in const [
      NotificationScope.direct(),
      NotificationScope.openWebUi('acct-1'),
    ]) {
      for (final left in [false, true]) {
        fakeAsync((async) {
          start(open: 'local:s1:harbour');
          announceWaitingPrompt(
            container,
            WaitingPromptOpened(
              'ask-1',
              scope: scope,
              chatId: 'local:s1:harbour',
              group: 'chat:local:s1:harbour',
            ),
          );
          async.elapse(kWaitingAlertGrace ~/ 2);
          if (left) leave();
          async.elapse(kWaitingAlertGrace);
          check(
            because: '${scope.value}, left: $left',
            shown,
          ).length.equals(left ? 0 : 1);
        });
      }
    }
  });

  test('signing out while a reply\'s chat is looked up shows nothing',
      () async {
    for (final signsOut in [false, true]) {
      start();
      await chats.chatsDao.upsertServerChat(rows: storedChatRows('local:kiln'));
      final reservation = registry.reserve((
        ownerConversationId: 'owner',
        assistantMessageId: 'assistant-1',
      ), 'profile');
      registry.announceCompletion(
        reservation,
        DirectRunCompletion(
          conversationId: 'local:kiln',
          message: _reply(),
          runId: 'run-1',
          title: 'Kiln log',
          storage: ChatStorageKind.openWebUi,
          openWebUiAccountId: 'acct-1',
        ),
      );
      await Future<void>.value();
      if (signsOut) {
        container.read(notificationRouterProvider).signedOut('owui:acct-1');
      }
      await pumpEventQueue();
      check(shown).length.equals(signsOut ? 0 : 1);
    }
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
}
