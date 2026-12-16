import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show markAllConversationsRead;
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/features/notifications/services/notification_threads.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

AppNotification _push(String scope, Map<String, Object?> fields) =>
    appNotificationFromCp1({'v': 1, ...fields}, scope: scope)!;

final _owuiReply = _push('owui:acct-a', {
  'src': 'owui',
  'k': 'reply',
  'dk': 'chat:c1:m1',
  'g': 'chat:c1',
  'ids': {'chat': 'c1', 'msg': 'm1'},
});

final _owuiChannel = _push('owui:acct-a', {
  'src': 'owui',
  'k': 'channel',
  'dk': 'channel:ch1:m2',
  'g': 'channel:ch1',
  'ids': {'channel': 'ch1', 'msg': 'm2'},
});

final _hermesReply = _push('hermes:conn-1', {
  'src': 'hermes',
  'k': 'reply',
  'dk': 'hermes:s1:t1',
  'g': 'hermes:s1',
  'ids': {'session': 's1', 'turn': 't1'},
});

AppNotification _directReply(ChatStorageKind storage, {String? accountId}) =>
    appNotificationForDirectRun(
      DirectRunCompletion(
        conversationId: 'c1',
        message: ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: 'Sunny all week',
          timestamp: DateTime(2026, 12, 1),
        ),
        runId: 'run-1',
        title: 'Weather',
        storage: storage,
        openWebUiAccountId: accountId,
      ),
    )!;

Conversation _chat(
  String id, {
  required int updated,
  int? read,
  ChatStorageKind? storage,
}) => Conversation(
  id: id,
  title: 'Garden plans',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026, 1, 1, 0, 0, updated),
  lastReadAt: read == null ? null : DateTime.utc(2026, 1, 1, 0, 0, read),
  metadata: {if (storage != null) kChatStorageKindMetadataKey: storage.name},
);

void main() {
  group('notificationThreadsOfChat', () {
    String shown(String id, ChatStorageKind? storage) =>
        ChatStorageIdentity(rawId: id, storage: storage).scopedId;

    test('holds the thread of each notification for the chat shown, in its '
        'own account, and no other', () {
      final notifications = [
        _owuiReply,
        _owuiChannel,
        _hermesReply,
        _directReply(ChatStorageKind.directLocal),
        _directReply(ChatStorageKind.openWebUi, accountId: 'acct-a'),
        _directReply(ChatStorageKind.openWebUi, accountId: 'acct-b'),
      ];
      final cases = <(String, String?, Set<String>)>[
        // (shown id, account, dedup keys whose thread it holds)
        (
          shown('c1', ChatStorageKind.openWebUi),
          'acct-a',
          {_owuiReply.dedupKey, 'owui:acct-a|direct:c1:assistant-1:run-1'},
        ),
        (
          shown('c1', ChatStorageKind.openWebUi),
          'acct-b',
          {'owui:acct-b|direct:c1:assistant-1:run-1'},
        ),
        (
          shown('c1', ChatStorageKind.directLocal),
          'acct-a',
          {'direct|direct:c1:assistant-1:run-1'},
        ),
        // A Hermes session's thread follows the sessions shown instead.
        (shown('local:hermes_s1', null), 'acct-a', <String>{}),
        (shown('c1', ChatStorageKind.libreChat), 'acct-a', <String>{}),
      ];
      for (final (id, account, expected) in cases) {
        final threads = notificationThreadsOfChat(
          id,
          openWebUiAccountId: account,
        );
        check(because: '$id in $account', {
          for (final n in notifications)
            if (threads.contains(notificationThreadOf(n))) n.dedupKey,
        }).deepEquals(expected);
      }
    });
  });

  group('notificationThreadClearerProvider', () {
    late FakeAppLifecycle lifecycle;
    late _Port port;
    late AppDatabase directDb;
    late ProviderContainer container;

    setUp(() {
      lifecycle = FakeAppLifecycle();
      port = _Port();
      directDb = AppDatabase(NativeDatabase.memory());
      addTearDown(directDb.close);
      container = ProviderContainer(
        overrides: [
          directLocalDatabaseProvider.overrideWithValue(directDb),
          apiServiceProvider.overrideWithValue(null),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          deliveredNotificationsPortProvider.overrideWithValue(port),
          appLifecycleProvider.overrideWithValue(lifecycle),
          shownChatsProvider.overrideWith(_Shown.new),
          conversationsProvider.overrideWith(_Chats.new),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          hermesActiveConnectionIdProvider.overrideWithValue('conn-1'),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(lifecycle.dispose);
      container.listen(notificationThreadClearerProvider, (_, _) {});
    });

    /// What the phone's chat page reports, through [ShownChats.show]: the
    /// chat it shows, or none (covered, or the app away). On the phone the
    /// native chat page sits over that page, which reports for it.
    Future<void> report(String? chatId, {ChatStorageKind? storage}) {
      container
          .read(shownChatsProvider.notifier)
          .show(
            'phone/chat-page',
            chatId == null
                ? null
                : ChatStorageIdentity(rawId: chatId, storage: storage).scopedId,
          );
      return container.pump();
    }

    // Each kind, as it comes to show and again once it shows after the app
    // comes back: its own thread, once each time.
    for (final (kind, id, storage, thread) in [
      (
        'an Open WebUI chat',
        'c1',
        ChatStorageKind.openWebUi,
        'owui:acct-a|chat:c1',
      ),
      (
        'a Direct chat',
        'direct-local:1',
        ChatStorageKind.directLocal,
        'direct|chat:direct-local:1',
      ),
      // Apple's models are Direct profiles: their chats are Direct chats.
      (
        'an Apple model\'s chat',
        'direct-local:2',
        ChatStorageKind.directLocal,
        'direct|chat:direct-local:2',
      ),
      ('a Hermes session', 'local:hermes_s1', null, 'hermes:conn-1|hermes:s1'),
    ]) {
      test('$kind clears as it comes to show, and again when it shows after '
          'the app comes back', () async {
        await report(id, storage: storage);
        check(port.cleared).deepEquals([
          {thread},
        ]);

        // Redrawn as its messages change, it still shows: nothing more.
        await report(id, storage: storage);
        check(port.cleared).length.equals(1);

        lifecycle.emit(AppLifecyclePhase.paused);
        await report(null);
        lifecycle.emit(AppLifecyclePhase.resumed);
        await report(id, storage: storage);
        check(port.cleared).deepEquals([
          {thread},
          {thread},
        ]);
      });
    }

    test('a chat behind another page keeps what came while the app was '
        'away', () async {
      await report('c1', storage: ChatStorageKind.openWebUi);
      check(port.cleared).length.equals(1);

      // Settings or a native screen goes over the chat, which stays the one
      // selected; the page reports nothing.
      await report(null);
      lifecycle.emit(AppLifecyclePhase.paused);
      // A reply notification for c1 arrives here.
      lifecycle.emit(AppLifecyclePhase.resumed);
      await container.pump();
      check(port.cleared).length.equals(1);
    });

    test('a channel clears as it comes to show: opened, reopened, and on '
        'screen again when the app comes back', () async {
      Future<void> page(String? channelId) {
        container
            .read(shownChannelsProvider.notifier)
            .show('channel-page/1', channelId);
        return container.pump();
      }

      await page('ch1');
      // The app goes away with the channel open; a notification for it
      // arrives; the app comes back to it.
      lifecycle.emit(AppLifecyclePhase.paused);
      await page(null);
      lifecycle.emit(AppLifecyclePhase.resumed);
      await page('ch1');
      // Left, then opened again.
      await page(null);
      await page('ch1');
      check(port.cleared).deepEquals([
        for (var i = 0; i < 3; i++) {'owui:acct-a|channel:ch1'},
      ]);
    });

    test('Mark as Read clears a chat once it is stored, and a read that '
        'fails to store leaves its notifications', () async {
      final chats = container.read(conversationsProvider.notifier) as _Chats;
      await container.read(conversationsProvider.future);
      final id = ChatStorageIdentity(
        rawId: 'c7',
        storage: ChatStorageKind.openWebUi,
      ).scopedId;

      chats.writeFails = true;
      check(await markConversationRead(container, id, explicit: true))
          .isFalse();
      check(port.cleared).isEmpty();

      // The app's own read, as opening the chat makes, clears nothing here.
      chats.writeFails = false;
      check(await markConversationRead(container, id)).isTrue();
      check(port.cleared).isEmpty();

      check(await markConversationRead(container, id, explicit: true)).isTrue();
      check(port.cleared).deepEquals([
        {'owui:acct-a|chat:c7'},
      ]);
    });

    test('Mark All as Read clears every chat it read, once stored', () async {
      for (final id in ['direct-local:1', 'direct-local:2']) {
        await directDb.chatsDao.upsertLocalOnlyChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: id,
            blob: {
              'title': 'Garden plans',
              'history': {'currentId': null, 'messages': <String, Object?>{}},
            },
            title: 'Garden plans',
            createdAt: 100,
            updatedAt: 200,
          ),
        );
      }
      await markAllConversationsRead(container);
      check(port.cleared.single).deepEquals({
        'direct|chat:direct-local:1',
        'direct|chat:direct-local:2',
      });
    });
  });
}

final class _Port implements DeliveredNotificationsPort {
  final cleared = <Set<String>>[];

  @override
  Future<void> cancelThreads(List<String> threads) async =>
      cleared.add(threads.toSet());
}

/// The real [ShownChats], with nothing shown yet and no database to read
/// chats in.
final class _Shown extends ShownChats {
  @override
  Map<String, String> build() => const {};
}

final class _Chats extends Conversations {
  /// Whether storing a read fails, as a full disk would.
  bool writeFails = false;

  @override
  Future<List<Conversation>> build() async => [
    _chat('c7', updated: 10, read: 5),
  ];

  @override
  Future<void> markConversationRead(
    String id,
    DateTime readAt, {
    bool explicit = false,
  }) => writeFails
      ? Future.error(StateError('the disk is full'))
      : Future.value();
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';
}
