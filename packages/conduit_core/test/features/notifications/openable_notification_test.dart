import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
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
      'back, and a stored one goes by its id now', () async {
    // The store holds one chat: any other `local:` id in it is a temporary one.
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    await store.chatsDao.upsertServerChat(
      rows: ChatRows(
        chat: ChatRowData(
          id: 'kiln-log',
          title: 'Kiln log',
          currentMessageId: null,
          createdAt: 1,
          updatedAt: 1,
        ),
        messages: const [],
        blobHadTitle: true,
        blobTitleValue: 'Kiln log',
        blobHadHistory: true,
        historyHadMessages: true,
        historyHadCurrentId: true,
      ),
    );
    await store.syncMetaDao.setChatRemapTarget('local:kiln', 'kiln-log');
    const temporary = 'local:s1:harbour';
    for (final (scope, chatId, open, shown, opened) in [
      ('direct', temporary, null, null, true),
      ('direct', temporary, temporary, temporary, true),
      ('direct', 'direct-local:tides', null, 'direct-local:tides', true),
      ('owui:acct-1', temporary, null, null, true),
      ('owui:acct-1', temporary, temporary, temporary, true),
      ('owui:acct-1', 'tides', null, 'tides', true),
      ('owui:acct-1', 'local:kiln', null, 'kiln-log', true),
      // Nothing says yet that it is gone: a tap looks again.
      ('owui:acct-1', temporary, null, temporary, false),
      ('owui:acct-1', 'local:kiln', null, 'local:kiln', false),
      // Another account's store is not open to ask.
      ('owui:acct-2', temporary, null, temporary, true),
      ('hermes:home', temporary, null, temporary, true),
      ('librechat:lc-1', temporary, null, temporary, true),
      ('no scope', temporary, null, temporary, true),
    ]) {
      final container = ProviderContainer(
        overrides: [
          settledActiveAccountIdProvider.overrideWith(_InUse.new),
          activeConversationProvider.overrideWith(() => _Open(open)),
          chatDatabaseRepositoryProvider.overrideWithValue(
            ChatDatabaseRepository(
              openWebUiDatabase: opened ? store : null,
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
        group: 'chat:$chatId',
        dedupKey: '$scope|chat:$chatId',
      );
      check(
        because: '$scope, $chatId, open: $open, store: $opened',
        await openableNotification(container, notification),
      ).equals(
        shown == null
            ? null
            : notification.copyWith(sourceId: shown, group: 'chat:$shown'),
      );
    }
  });
}
