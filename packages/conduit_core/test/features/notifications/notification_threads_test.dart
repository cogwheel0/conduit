import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/features/notifications/services/notification_threads.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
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
  group('notificationThreadOf', () {
    AppNotification notification(String scope, String? group) =>
        AppNotification(
          kind: NotificationKind.chatCompletion,
          scope: scope,
          title: 't',
          body: 'b',
          sourceId: 'c1',
          dedupKey: '$scope|chat:c1:m',
          group: group,
        );

    test('scopes the group to its account, as the push extension does', () {
      check(notificationThreadOf(notification('owui:acct-1', 'chat:c1')))
          .equals('owui:acct-1|chat:c1');
      check(notificationThreadOf(notification('owui:acct-2', 'chat:c1')))
          .equals('owui:acct-2|chat:c1');
    });

    test('falls back to the account alone without a group', () {
      check(notificationThreadOf(notification('direct', null)))
          .equals('direct');
    });
  });

  group('notificationThreadsOfShownChat', () {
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
        final threads = notificationThreadsOfShownChat(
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

  group('notificationThreadsOfReadChats', () {
    test('a chat read through its latest message, here or elsewhere, '
        'clears its thread', () {
      final before = [
        _chat('unread', updated: 10, read: 5),
        _chat('stale', updated: 10, read: 10),
        _chat(
          'device',
          updated: 10,
          read: 5,
          storage: ChatStorageKind.directLocal,
        ),
      ];
      final after = [
        _chat('unread', updated: 10, read: 12),
        // Read on another device after a reply this list had not seen.
        _chat('stale', updated: 20, read: 25),
        _chat(
          'device',
          updated: 10,
          read: 12,
          storage: ChatStorageKind.directLocal,
        ),
      ];
      check(
        notificationThreadsOfReadChats(
          before,
          after,
          openWebUiAccountId: 'acct-a',
        ),
      ).deepEquals({
        'owui:acct-a|chat:unread',
        'owui:acct-a|chat:stale',
        'direct|chat:device',
      });
    });

    test('a chat still unread, newly listed, or read no later keeps its '
        'notifications', () {
      final kept = _chat('kept', updated: 10, read: 10);
      final before = [
        _chat('newer', updated: 10, read: 10),
        _chat('same', updated: 10, read: 10),
        kept,
        _chat(
          'libre',
          updated: 10,
          read: 5,
          storage: ChatStorageKind.libreChat,
        ),
        _chat('local:hermes_s1', updated: 10, read: 5),
      ];
      final after = [
        // Read elsewhere, then a reply came after that read.
        _chat('newer', updated: 30, read: 25),
        _chat('same', updated: 10, read: 10).copyWith(title: 'Renamed'),
        kept,
        _chat('fresh', updated: 10, read: 12),
        _chat(
          'libre',
          updated: 10,
          read: 12,
          storage: ChatStorageKind.libreChat,
        ),
        _chat('local:hermes_s1', updated: 10, read: 12),
      ];
      check(
        notificationThreadsOfReadChats(
          before,
          after,
          openWebUiAccountId: 'acct-a',
        ),
      ).isEmpty();
      check(
        notificationThreadsOfReadChats(
          null,
          after,
          openWebUiAccountId: 'acct-a',
        ),
      ).isEmpty();
    });
  });

  group('notificationThreadClearerProvider', () {
    late FakeAppLifecycle lifecycle;
    late _Port port;
    late ProviderContainer container;

    setUp(() {
      lifecycle = FakeAppLifecycle();
      port = _Port();
      final directDb = AppDatabase(NativeDatabase.memory());
      addTearDown(directDb.close);
      container = ProviderContainer(
        overrides: [
          directLocalDatabaseProvider.overrideWithValue(directDb),
          deliveredNotificationsPortProvider.overrideWithValue(port),
          appLifecycleProvider.overrideWithValue(lifecycle),
          shownChatsProvider.overrideWith(_Shown.new),
          activeChannelProvider.overrideWith(_Channel.new),
          channelsListProvider.overrideWith(_Channels.new),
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

    // Each kind of chat, as it comes to show and again once it shows after
    // the app comes back: its own thread, once each time.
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

    for (final cover in ['a Settings page', 'a native screen']) {
      for (final (id, storage) in [
        ('c1', ChatStorageKind.openWebUi),
        ('local:hermes_s1', null),
      ]) {
        test(
          '$id behind $cover keeps what came while the app was away',
          () async {
            await report(id, storage: storage);
            check(port.cleared).length.equals(1);

            // $cover goes over the chat, which stays the one selected.
            await report(null);
            lifecycle.emit(AppLifecyclePhase.paused);
            // A reply notification for it arrives here.
            lifecycle.emit(AppLifecyclePhase.resumed);
            await container.pump();
            check(port.cleared).length.equals(1);
          },
        );
      }
    }

    test(
      'a channel clears on each visit, the same one reopened included',
      () async {
        // As the channel page does each time it opens; leaving it keeps the
        // channel as the active one.
        Future<void> visit(String id) {
          container.read(activeChannelProvider.notifier).set(_channelNamed(id));
          container.read(channelsListProvider.notifier).markRead(id);
          return container.pump();
        }

        await visit('ch1');
        await visit('ch1');
        check(port.cleared).deepEquals([
          {'owui:acct-a|channel:ch1'},
          {'owui:acct-a|channel:ch1'},
        ]);
      },
    );

    test('clears a chat the list shows read', () async {
      await container.read(conversationsProvider.future);
      (container.read(conversationsProvider.notifier) as _Chats).show([
        _chat('c7', updated: 10, read: 12),
      ]);
      await container.pump();
      check(port.cleared).deepEquals([
        {'owui:acct-a|chat:c7'},
      ]);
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

final class _Channels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}

final class _Channel extends ActiveChannel {
  @override
  Channel? build() => null;
}

Channel _channelNamed(String id) => Channel(id: id, name: 'garden-club');

final class _Chats extends Conversations {
  @override
  Future<List<Conversation>> build() async => [
    _chat('c7', updated: 10, read: 5),
  ];

  void show(List<Conversation> chats) => state = AsyncData(chats);
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';
}
