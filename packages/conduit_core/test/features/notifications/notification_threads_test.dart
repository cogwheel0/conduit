import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/features/notifications/services/notification_threads.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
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

  group('notificationThreadsOnScreen', () {
    test('holds the thread of every notification the view counts as on '
        'screen, and no other', () {
      final notifications = [
        _owuiReply,
        _owuiChannel,
        _hermesReply,
        _directReply(ChatStorageKind.directLocal),
        _directReply(ChatStorageKind.openWebUi, accountId: 'acct-a'),
        _directReply(ChatStorageKind.openWebUi, accountId: 'acct-b'),
      ];
      const views = [
        ActiveView(),
        ActiveView(chatId: 'c1', openWebUiAccountId: 'acct-a'),
        ActiveView(chatId: 'c1', openWebUiAccountId: 'acct-b'),
        ActiveView(chatId: 'c2', openWebUiAccountId: 'acct-a'),
        ActiveView(channelId: 'ch1', openWebUiAccountId: 'acct-a'),
        ActiveView(channelId: 'ch1', openWebUiAccountId: 'acct-b'),
        ActiveView(
          chatId: 'local:hermes_s1',
          hermesConnectionId: 'conn-1',
          hermesSessionId: 's1',
        ),
        ActiveView(
          chatId: 'local:hermes_s1',
          hermesConnectionId: 'conn-2',
          hermesSessionId: 's1',
        ),
      ];
      var onScreen = 0;
      for (final view in views) {
        final threads = notificationThreadsOnScreen(view);
        for (final notification in notifications) {
          final viewing = view.isViewing(notification);
          if (viewing) onScreen++;
          check(
            because: '${notification.dedupKey} in $threads',
            threads.contains(notificationThreadOf(notification)),
          ).equals(viewing);
        }
      }
      check(onScreen).equals(7);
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
      container = ProviderContainer(
        overrides: [
          deliveredNotificationsPortProvider.overrideWithValue(port),
          appLifecycleProvider.overrideWithValue(lifecycle),
          activeViewProvider.overrideWith((ref) => ref.watch(_view)),
          conversationsProvider.overrideWith(_Chats.new),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(lifecycle.dispose);
      container.listen(notificationThreadClearerProvider, (_, _) {});
    });

    test(
      'clears what comes on screen, once, and again on coming back',
      () async {
        Future<void> show(ActiveView view) {
          container.read(_view.notifier).show(view);
          return container.pump();
        }

        await show(_onChat('c1'));
        check(port.cleared).deepEquals([
          {'owui:acct-a|chat:c1', 'direct|chat:c1'},
        ]);

        // The same chat, rebuilt as its messages change.
        await show(_onChat('c1'));
        check(port.cleared).length.equals(1);

        lifecycle.emit(AppLifecyclePhase.paused);
        await show(_onChannel('ch1'));
        check(port.cleared).length.equals(1);

        lifecycle.emit(AppLifecyclePhase.resumed);
        check(port.cleared.last).deepEquals({'owui:acct-a|channel:ch1'});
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

ActiveView _onChat(String id) =>
    ActiveView(chatId: id, openWebUiAccountId: 'acct-a');

ActiveView _onChannel(String id) =>
    ActiveView(channelId: id, openWebUiAccountId: 'acct-a');

final _view = NotifierProvider<_View, ActiveView>(_View.new);

final class _View extends Notifier<ActiveView> {
  @override
  ActiveView build() => const ActiveView();

  void show(ActiveView view) => state = view;
}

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
