import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart'
    show notificationsEnabledForScope;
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
}

final class _Sound implements NotificationSoundPort {
  @override
  Future<void> play() async {}
}
