import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

/// Two replies of one chat, built at 100 and at 300 on the server's clock.
final class _Port extends NoDeliveredNotifications {
  final builtAt = {'before': 100, 'after': 300};

  @override
  Future<Map<String, int>> replyTimes() async => {...builtAt};

  @override
  Future<List<DeliveredNotification>> delivered() async => [
    for (final id in builtAt.keys) (id: id, thread: 'owui:acct-a|chat:c1'),
  ];

  @override
  Future<void> cancel(List<String> ids) async =>
      builtAt.removeWhere((id, _) => ids.contains(id));
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';
}

void main() {
  test(
    'a sync clears the replies a chat had when it was read on another '
    'device',
    () => onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 200)
        ..seedChat(
          id: 'c1',
          blob: {'title': 'Herons'},
          createdAt: 1,
          updatedAt: 99,
        )
        ..markChatRead('c1');
      final port = _Port();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(
              id: FakeOpenWebUiServer.userId,
              username: 'ada',
              email: 'ada@example.com',
              role: 'user',
            ),
          ),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWith(
            (ref) => FakeSyncApiClient(server),
          ),
          isOnlineProvider.overrideWith((ref) => true),
          deliveredNotificationsPortProvider.overrideWithValue(port),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      container.listen(syncEngineProvider, (_, _) {});
      try {
        await container
            .read(syncEngineProvider.notifier)
            .requestPull(reason: 'test');
        await Future<void>.delayed(Duration.zero);

        check(port.builtAt.keys).deepEquals(['after']);
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );
}
