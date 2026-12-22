import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    show ActiveChannel, activeChannelProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart'
    show notificationsEnabledForScope;
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _chat = Conversation(
  id: 'conv-1',
  title: 'Trip ideas',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  metadata: {kChatStorageKindMetadataKey: ChatStorageKind.libreChat.name},
);

LibreChatAccount _account(String id) => LibreChatAccount(
  id: id,
  server: const LibreChatServer(baseUrl: 'https://chat.example'),
  userId: 'u-$id',
);

AppNotification _reply() => appNotificationForLibreChatTurn(
  LibreChatTurnCompletion(
    accountId: 'lc-1',
    conversationId: 'conv-1',
    message: ChatMessage(
      id: 'a-1',
      role: 'assistant',
      content: 'Three routes along the coast.',
      timestamp: DateTime.utc(2026),
    ),
    title: 'Trip ideas',
  ),
);

void main() {
  group('a LibreChat reply in the foreground', () {
    late List<AppNotification> banners;

    /// Routes a reply with [_chat] selected in LibreChat account [inUse];
    /// [shown] is whether its page shows it ([ShownChats]).
    Future<NotificationSurface> finish({
      required bool shown,
      String inUse = 'lc-1',
    }) async {
      banners = [];
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(_Selected.new),
          activeLibreChatAccountProvider.overrideWithValue(_account(inUse)),
          shownChatsProvider.overrideWith(() => _Shown(shown)),
          settledActiveAccountIdProvider.overrideWith(_NoAccount.new),
          hermesActiveConnectionIdProvider.overrideWithValue('conn-1'),
        ],
      );
      addTearDown(container.dispose);
      final router = NotificationRouter(
        readSettings: () => const AppSettings(
          notificationsEnabled: true,
          notificationInAppBanner: true,
          notificationChatEnabled: true,
        ),
        readActiveView: () => container.read(activeViewProvider),
        isAppForeground: () => true,
        localNotifications: _Delivery(),
        sound: _Sound(),
        showInAppBanner: banners.add,
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      return router.route(_reply());
    }

    test('alerts while its chat is only selected, with another page (the '
        'Hermes sessions) on screen', () async {
      check(await finish(shown: false)).equals(NotificationSurface.banner);
      check(banners.single.sourceId).equals('conv-1');
    });

    test('stays quiet while its chat shows, in its own account only', () async {
      check(await finish(shown: true)).equals(NotificationSurface.suppressed);
      check(await finish(shown: true, inUse: 'lc-2'))
          .equals(NotificationSurface.banner);
    });
  });

  // #1814: on screen is what a page shows, not what is selected. A chat,
  // channel or Hermes session left selected under another page (Settings,
  // a pushed route) alerts; one its page shows does not. A sheet or dialog
  // over the page leaves it shown, as its page reports it.
  group('in the foreground, what its page shows', () {
    final owuiChat = Conversation(
      id: 'chat-1',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: {kChatStorageKindMetadataKey: ChatStorageKind.openWebUi.name},
    );
    final hermesChat = Conversation(
      id: '${kHermesSessionConversationIdPrefix}s-1',
      title: 'Garden plan',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: const {'backend': 'hermes', 'hermesSessionId': 's-1'},
    );
    final directChat = Conversation(
      id: 'direct-local:1',
      title: 'Packing list',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: {kChatStorageKindMetadataKey: ChatStorageKind.directLocal.name},
    );
    final temporaryChat = Conversation(
      id: 'local:temp-1',
      title: 'Quick sum',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    // Before anything stores them: a Direct chat's first turn as a temporary
    // chat, and an Open WebUI chat before the server names it.
    final unsavedDirectChat = Conversation(
      id: 'local:direct-1',
      title: 'Packing list',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: const {'backend': kDirectChatBackend},
    );
    final newOwuiChat = Conversation(
      id: 'local:new-1',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: {kChatStorageKindMetadataKey: ChatStorageKind.openWebUi.name},
    );
    const channel = Channel(id: 'chan-1', name: 'harbour');

    AppNotification note(NotificationKind kind, String scope, String id) =>
        AppNotification(
          kind: kind,
          scope: scope,
          title: 'Tide tables',
          body: '',
          sourceId: id,
          dedupKey: '$scope|$id:${kind.name}',
        );

    /// Routes [notification] with [chat] and [inChannel] selected; [shown]
    /// is whether the page on screen shows what it is about.
    Future<NotificationSurface> route(
      AppNotification notification, {
      Conversation? chat,
      Channel? inChannel,
      required bool shown,
    }) async {
      const view = 'phone/chat-page';
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(() => _SelectedChat(chat)),
          activeChannelProvider.overrideWith(() => _SelectedChannel(inChannel)),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          hermesActiveConnectionIdProvider.overrideWithValue('conn-1'),
          activeLibreChatAccountProvider.overrideWithValue(null),
          shownChatsProvider.overrideWith(
            () => _ShownChats({
              if (shown && chat != null && !isTemporaryChat(chat.id))
                view: conversationScopedId(chat),
            }),
          ),
          shownTemporaryChatsProvider.overrideWith(
            () => _OnScreen({
              if (shown && chat != null && chat != hermesChat)
                if (isTemporaryChat(chat.id)) view: chat.id,
            }),
          ),
          shownHermesSessionsProvider.overrideWith(
            () => _OnScreen({if (shown && chat == hermesChat) view: 's-1'}),
          ),
          shownChannelsProvider.overrideWith(
            () => _OnScreen({
              if (shown && inChannel != null) 'channel-page/1': inChannel.id,
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      final router = NotificationRouter(
        readSettings: () => const AppSettings(
          notificationsEnabled: true,
          notificationInAppBanner: true,
          notificationChatEnabled: true,
          notificationChannelEnabled: true,
        ),
        readActiveView: () => container.read(activeViewProvider),
        isAppForeground: () => true,
        localNotifications: _Delivery(),
        sound: _Sound(),
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      return router.route(notification);
    }

    final rows = <(String, AppNotification, Conversation?, Channel?)>[
      (
        'an Open WebUI reply',
        note(NotificationKind.chatCompletion, 'owui:acct-1', 'chat-1'),
        owuiChat,
        null,
      ),
      (
        'an Open WebUI chat waiting for an answer',
        note(NotificationKind.chatWaiting, 'owui:acct-1', 'chat-1'),
        owuiChat,
        null,
      ),
      (
        'a channel message',
        note(NotificationKind.channelMessage, 'owui:acct-1', 'chan-1'),
        null,
        channel,
      ),
      (
        'a Hermes reply',
        note(NotificationKind.chatCompletion, 'hermes:conn-1', 's-1'),
        hermesChat,
        null,
      ),
      (
        'a Hermes session waiting for an answer',
        note(NotificationKind.chatWaiting, 'hermes:conn-1', 's-1'),
        hermesChat,
        null,
      ),
      (
        'a temporary chat\'s reply',
        note(NotificationKind.chatCompletion, 'owui:acct-1', 'local:temp-1'),
        temporaryChat,
        null,
      ),
      (
        'a Direct reply',
        note(NotificationKind.chatCompletion, 'direct', 'direct-local:1'),
        directChat,
        null,
      ),
      (
        'an unsaved Direct chat\'s reply',
        note(NotificationKind.chatCompletion, 'direct', 'local:direct-1'),
        unsavedDirectChat,
        null,
      ),
      (
        'a new Open WebUI chat\'s reply before its first save',
        note(NotificationKind.chatCompletion, 'owui:acct-1', 'local:new-1'),
        newOwuiChat,
        null,
      ),
    ];
    for (final (name, notification, chat, inChannel) in rows) {
      test('$name alerts while another page covers it, and not while its '
          'page shows it', () async {
        check(
          await route(
            notification,
            chat: chat,
            inChannel: inChannel,
            shown: false,
          ),
        ).equals(NotificationSurface.banner);
        check(
          await route(
            notification,
            chat: chat,
            inChannel: inChannel,
            shown: true,
          ),
        ).equals(NotificationSurface.suppressed);
      });
    }
  });

  group('LibreChat alerts and the device-level switch', () {
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    test('with no device-level choice, an Open WebUI account\'s switch '
        'does not stand in for LibreChat', () {
      check(notificationsEnabledForScope('librechat:lc-1', activeValue: true))
          .isFalse();
      // Hermes keeps following it, as before (#1814's ground, not this).
      check(notificationsEnabledForScope('hermes:conn-1', activeValue: true))
          .isTrue();
    });

    test('the device-level choice decides', () async {
      await PreferencesStore.put(PreferenceKeys.notificationsEnabled, true);
      check(notificationsEnabledForScope('librechat:lc-1', activeValue: false))
          .isTrue();
      await PreferencesStore.put(PreferenceKeys.notificationsEnabled, false);
      check(notificationsEnabledForScope('librechat:lc-1', activeValue: true))
          .isFalse();
    });
  });
}

final class _Selected extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat;
}

final class _Shown extends ShownChats {
  _Shown(this.shown);

  final bool shown;

  @override
  Map<String, String> build() => {
    if (shown) 'phone/chat-page': conversationScopedId(_chat),
  };
}

final class _SelectedChat extends ActiveConversationNotifier {
  _SelectedChat(this.chat);

  final Conversation? chat;

  @override
  Conversation? build() => chat;
}

final class _SelectedChannel extends ActiveChannel {
  _SelectedChannel(this.channel);

  final Channel? channel;

  @override
  Channel? build() => channel;
}

final class _ShownChats extends ShownChats {
  _ShownChats(this.shown);

  final Map<String, String> shown;

  @override
  Map<String, String> build() => shown;
}

final class _OnScreen extends ShownOnScreen {
  _OnScreen(this.shown);

  final Map<String, String> shown;

  @override
  Map<String, String> build() => shown;
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-1';
}

final class _NoAccount extends SettledActiveAccountId {
  @override
  String? build() => null;
}

final class _Delivery implements NotificationDeliveryPort {
  var _id = 0;

  @override
  int nextNotificationId() => ++_id;

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async => true;

  @override
  Future<void> cancel(int id, {required String tag}) async {}

  @override
  Future<List<PostedWaitingAlert>> postedWaitingAlerts() async => const [];
}

final class _Sound implements NotificationSoundPort {
  @override
  Future<void> play() async {}
}
