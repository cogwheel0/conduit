import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/openable_notification.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _InUse extends SettledActiveAccountId {
  @override
  String? build() => 'acct-1';
}

final class _Open extends ActiveConversationNotifier {
  _Open(this.chatId);

  final String? chatId;

  @override
  Conversation? build() => chatId == null
      ? null
      : Conversation(
          id: chatId!,
          title: 'New Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        );
}

void main() {
  // Which ids open is [openableChatId]'s to say, and its own test's.
  test('only a left temporary chat of Direct or the account in use is kept '
      'back', () async {
    // The store holds no chat: a `local:` id in it is a temporary one.
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    const temporary = 'local:s1:harbour';
    for (final (scope, chatId, open, shown) in [
      ('direct', temporary, null, false),
      ('direct', temporary, temporary, true),
      ('direct', 'direct-local:tides', null, true),
      ('owui:acct-1', temporary, null, false),
      ('owui:acct-1', temporary, temporary, true),
      ('owui:acct-1', 'tides', null, true),
      // Another account's store is not open to ask.
      ('owui:acct-2', temporary, null, true),
      ('hermes:home', temporary, null, true),
      ('librechat:lc-1', temporary, null, true),
      ('no scope', temporary, null, true),
    ]) {
      final container = ProviderContainer(
        overrides: [
          settledActiveAccountIdProvider.overrideWith(_InUse.new),
          activeConversationProvider.overrideWith(() => _Open(open)),
          chatDatabaseRepositoryProvider.overrideWithValue(
            ChatDatabaseRepository(
              openWebUiDatabase: store,
              directLocalDatabase: store,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notification = AppNotification(
        kind: NotificationKind.chatCompletion,
        scope: scope,
        title: 'Tide tables',
        body: 'High water at noon',
        sourceId: chatId,
        dedupKey: '$scope|chat:$chatId',
      );
      check(
        because: '$scope, $chatId, open: $open',
        await openableNotification(container, notification),
      ).equals(shown ? notification : null);
    }
  });
}
