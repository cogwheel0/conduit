import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion, markAllConversationsRead;
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/features/notifications/services/in_app_banners.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/features/notifications/services/notification_threads.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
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

final _libreChatReply = appNotificationForLibreChatTurn(
  LibreChatTurnCompletion(
    accountId: 'libre-a',
    conversationId: 'c1',
    title: 'Weather',
    message: ChatMessage(
      id: 'm1',
      role: 'assistant',
      content: 'Sunny all week',
      timestamp: DateTime(2026, 12, 1),
    ),
  ),
);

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
        _libreChatReply,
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
        (
          shown('c1', ChatStorageKind.libreChat),
          'acct-a',
          {_libreChatReply.dedupKey},
        ),
      ];
      for (final (id, account, expected) in cases) {
        final threads = notificationThreadsOfChat(
          id,
          openWebUiAccountId: account,
          libreChatAccountId: 'libre-a',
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
    late _Socket socket;
    late ProviderContainer container;

    setUp(() {
      lifecycle = FakeAppLifecycle();
      port = _Port();
      socket = _Socket();
      directDb = AppDatabase(NativeDatabase.memory());
      addTearDown(directDb.close);
      container = ProviderContainer(
        overrides: [
          directLocalDatabaseProvider.overrideWithValue(directDb),
          apiServiceProvider.overrideWithValue(null),
          activeServerProvider.overrideWith((ref) => null),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          deliveredNotificationsPortProvider.overrideWithValue(port),
          appLifecycleProvider.overrideWithValue(lifecycle),
          shownChatsProvider.overrideWith(_Shown.new),
          conversationsProvider.overrideWith(_Chats.new),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          hermesActiveConnectionIdProvider.overrideWithValue('conn-1'),
          activeLibreChatAccountProvider.overrideWithValue(
            LibreChatAccount(
              id: 'libre-a',
              server: LibreChatServer(baseUrl: 'https://libre.example.test'),
              userId: 'me',
            ),
          ),
          channelsListProvider.overrideWith(_Channels.new),
          socketServiceProvider.overrideWithValue(socket),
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
      (
        'a LibreChat chat',
        'c1',
        ChatStorageKind.libreChat,
        'librechat:libre-a|chat:c1',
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

    // A message that comes while the channel's page is covered counts as
    // unread (#1814). The page reads the channel as it loads, and it is not
    // loaded again when the page comes back.
    test('a selected channel that comes to show again is read, badge and '
        'server, once each time: back from another page or with the app '
        'back', () async {
      Future<void> page(String? channelId) {
        container
            .read(shownChannelsProvider.notifier)
            .show('channel-page/1', channelId);
        return container.pump();
      }

      Future<int> unread() async =>
          (await container.read(channelsListProvider.future))
              .single
              .unreadCount;

      final channels = container.read(channelsListProvider.notifier);
      await container.read(channelsListProvider.future);
      // Opening it shows the page before its load selects and reads it.
      channels.bumpUnread('ch1');
      await page('ch1');
      check(await unread()).equals(1);
      check(socket.channelReads).isEmpty();
      container
          .read(activeChannelProvider.notifier)
          .set(const Channel(id: 'ch1', name: 'harbour'));
      channels.markRead('ch1');

      // Settings goes over it, a message comes, Settings closes.
      await page(null);
      channels.bumpUnread('ch1');
      await page('ch1');
      check(await unread()).equals(0);
      check(socket.channelReads).deepEquals(['ch1']);

      // Redrawn, it still shows: nothing more.
      await page('ch1');
      check(socket.channelReads).deepEquals(['ch1']);

      lifecycle.emit(AppLifecyclePhase.paused);
      await page(null);
      channels.bumpUnread('ch1');
      lifecycle.emit(AppLifecyclePhase.resumed);
      await page('ch1');
      check(await unread()).equals(0);
      check(socket.channelReads).deepEquals(['ch1', 'ch1']);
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

      // Another account settles while the read is stored: the clear stays
      // in the account it was made for.
      chats.storing = Completer<void>();
      final marking = markConversationRead(container, id, explicit: true);
      (container.read(settledActiveAccountIdProvider.notifier) as _Account)
          .settle('acct-b');
      chats.storing!.complete();
      check(await marking).isTrue();
      check(port.cleared).deepEquals([
        {'owui:acct-a|chat:c7'},
      ]);
    });

    test('Open WebUI Mark All as Read clears only the chats it read, of what '
        'was there when asked, in the account it was asked for', () async {
      final serverDb = AppDatabase(NativeDatabase.memory());
      addTearDown(serverDb.close);
      final api = _Api();
      final owui = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: serverDb),
          apiServiceProvider.overrideWithValue(api),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'me',
              username: 'me',
              email: 'me@example.test',
              role: 'user',
            ),
          ),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          deliveredNotificationsPortProvider.overrideWithValue(port),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
        ],
      );
      addTearDown(owui.dispose);
      for (final id in ['c1', 'c2']) {
        await serverDb.chatsDao.upsertEnvelopeStub(
          id: id,
          title: 'Garden plans',
          createdAt: 1,
          updatedAt: 500,
          lastReadAt: 100,
        );
      }
      port.shown.addAll({
        'c1-seen': 'owui:acct-a|chat:c1',
        'c2-seen': 'owui:acct-a|chat:c2',
        'other-account': 'owui:acct-b|chat:c1',
      });

      final listing = port.listing = Completer<void>();
      final all = markAllConversationsRead(owui);
      // The server is asked though the system has not listed anything yet.
      await api.markAllArrived.future;
      // While the server is asked: a reply arrives in c1 and is stored, c2 is
      // marked unread here, and another account settles.
      port.shown['c1-late'] = 'owui:acct-a|chat:c1';
      await serverDb.chatsDao.upsertEnvelopeStub(
        id: 'c1',
        title: 'Garden plans',
        createdAt: 1,
        updatedAt: 600,
        lastReadAt: 100,
      );
      await serverDb.chatsDao.markUnread('c2');
      await serverDb.chatsDao.finishUnread('c2', refused: false, previous: 100);
      (owui.read(settledActiveAccountIdProvider.notifier) as _Account).settle(
        'acct-b',
      );
      api.markAllGate.complete();
      await all;
      // Stored without the list, and through what was there when asked.
      check((await serverDb.chatsDao.getChat('c1'))!.lastReadAt).equals(500);
      check(port.shown).length.equals(4);
      listing.complete();
      await pumpEventQueue();

      check(port.shown.keys).unorderedEquals([
        'c1-late',
        'c2-seen',
        'other-account',
      ]);
    });

    test('Mark All as Read clears what every chat it read had when asked, once '
        'stored', () async {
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
      await container.read(activeServerProvider.future);
      port.shown.addAll({
        'one': 'direct|chat:direct-local:1',
        'two': 'direct|chat:direct-local:2',
        'elsewhere': 'owui:acct-a|chat:c1',
      });
      final listing = port.listing = Completer<void>();
      final marking = markAllConversationsRead(container);
      port.shown['late'] = 'direct|chat:direct-local:1';
      await marking;
      for (final id in ['direct-local:1', 'direct-local:2']) {
        check((await directDb.chatsDao.getChat(id))!.lastReadAt).equals(200);
      }
      listing.complete();
      await pumpEventQueue();
      check(port.shown.keys).unorderedEquals(['elsewhere', 'late']);
    });

    test('the app\'s own banner of a chat goes once that is read, and one that '
        'came since the read was asked for stays', () async {
      final waiting = _push('owui:acct-a', {
        'src': 'owui',
        'k': 'waiting',
        'dk': 'waiting:c1:m1',
        'g': 'chat:c1',
        'ids': {'chat': 'c1', 'msg': 'm1'},
      });
      final banners = container.read(inAppBannersProvider);
      final there = <String>{};
      void show(String name, AppNotification notification) {
        there.add(name);
        banners.shown(
          notification,
          takeAway: () => there.remove(name),
          isThere: () => there.contains(name),
        );
      }

      void showAll() {
        show('reply', _owuiReply);
        show('waiting', waiting);
        show('channel', _owuiChannel);
        show('hermes', _hermesReply);
      }

      showAll();
      clearReadChatThreads(container, ['c1'], 'acct-b');
      await pumpEventQueue();
      check(there).length.equals(4);
      clearReadChatThreads(container, ['c1'], 'acct-a');
      await pumpEventQueue();
      check(there).unorderedEquals(['channel', 'hermes']);

      // Mark All as Read, which waits on the server.
      show('reply', _owuiReply);
      final among = notificationsDeliveredNow(container);
      show('late', _owuiReply);
      clearReadChatThreads(container, ['c1'], 'acct-a', among: among);
      await pumpEventQueue();
      check(there).unorderedEquals(['late', 'channel', 'hermes']);

      // Read on another device: told by a list asked for after the banner came.
      there.clear();
      showAll();
      final clear = container.read(
        Provider((ref) => repliesReadElsewhereClearer(ref)!),
      );
      show('late', _owuiReply);
      clear({'c1': 200});
      await pumpEventQueue();
      check(there).length.equals(5);
      clear({'c1': 200}, readSinceChange: {'c1'});
      await pumpEventQueue();
      check(there).unorderedEquals(['waiting', 'late', 'channel', 'hermes']);
    });

    test('a chat read elsewhere loses the replies it had by then, and keeps '
        'what may be newer', () async {
      port
        ..shown.addAll({
          for (final id in ['before', 'same-second', 'after', 'no-time'])
            id: 'owui:acct-a|chat:c1',
          'other-chat': 'owui:acct-a|chat:c2',
          'marked-unread': 'owui:acct-a|chat:c3',
          'other-account': 'owui:acct-b|chat:c1',
          'on-device': 'direct|chat:c1',
          'channel': 'owui:acct-a|channel:c1',
        })
        ..builtAt.addAll({
          for (final id in port.shown.keys)
            if (id != 'no-time') id: 100,
          'same-second': 200,
          'after': 300,
        });

      container.read(Provider((ref) => repliesReadElsewhereClearer(ref)!))({
        'c1': 200,
        'c3': 0,
      });
      await pumpEventQueue();
      check(port.shown.keys).unorderedEquals([
        'same-second',
        'after',
        'no-time',
        'other-chat',
        'marked-unread',
        'other-account',
        'on-device',
        'channel',
      ]);
    });

    for (final (name, change) in <(String, void Function(_Account account))>[
      ('another account is in use', (account) => account.settle('acct-b')),
      (
        'its account signed in anew',
        (account) => container
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider),
      ),
      ('nothing changed', (_) {}),
    ]) {
      test('a read elsewhere, with the alerts listed slowly, clears '
          '${name == 'nothing changed' ? '' : 'nothing '}when $name by '
          'then', () async {
        port
          ..shown['seen'] = 'owui:acct-a|chat:c1'
          ..builtAt['seen'] = 100
          ..listing = Completer<void>();
        final clear = container.read(
          Provider((ref) => repliesReadElsewhereClearer(ref)!),
        );
        clear({'c1': 200});
        await pumpEventQueue();
        change(
          container.read(settledActiveAccountIdProvider.notifier) as _Account,
        );
        port.listing!.complete();
        await pumpEventQueue();
        check(port.shown.isEmpty).equals(name == 'nothing changed');
      });
    }

    test(
      'an alert replaced by a newer one while they are listed stays',
      () async {
        port
          ..shown['reply'] = 'owui:acct-a|chat:c1'
          ..builtAt['reply'] = 100
          ..listing = Completer<void>();
        final clear = container.read(
          Provider((ref) => repliesReadElsewhereClearer(ref)!),
        );
        clear({'c1': 200});
        await pumpEventQueue();
        // The same id, as a success that replaces its failure has.
        port
          ..builtAt['reply'] = 300
          ..listing!.complete();
        await pumpEventQueue();
        check(port.shown).isNotEmpty();
      },
    );

    test('a system that never lists its notifications is given up on', () {
      fakeAsync((async) {
        port
          ..shown['seen'] = 'direct|chat:direct-local:1'
          ..listing = Completer<void>();
        List<DeliveredNotification>? among;
        unawaited(
          notificationsDeliveredNow(container).then((listed) => among = listed),
        );
        async.elapse(const Duration(seconds: 4));
        check(among).isNull();
        async.elapse(const Duration(seconds: 1));
        check(among).isNotNull().isEmpty();
      });
    });
  });
}

final class _Port implements DeliveredNotificationsPort {
  final cleared = <Set<String>>[];

  /// What the system shows: each notification's thread, by its id.
  final shown = <String, String>{};

  @override
  Future<void> cancelThreads(List<String> threads) async {
    cleared.add(threads.toSet());
    shown.removeWhere((_, thread) => threads.contains(thread));
  }

  /// While set, what was listed is answered only once this completes.
  Completer<void>? listing;

  @override
  Future<List<({String id, String thread})>> delivered() async {
    final listed = [
      for (final MapEntry(key: id, value: thread) in shown.entries)
        (id: id, thread: thread),
    ];
    await listing?.future;
    return listed;
  }

  /// When the server built each reply push shown, by its id.
  final builtAt = <String, int>{};

  @override
  Future<Map<String, int>> replyTimes() async => {
    for (final MapEntry(:key, :value) in builtAt.entries)
      if (shown.containsKey(key)) key: value,
  };

  @override
  Future<void> cancel(List<String> ids) async =>
      shown.removeWhere((id, _) => ids.contains(id));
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

  /// Holds a stored read until completed.
  Completer<void>? storing;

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
      : storing?.future ?? Future.value();
}

/// Holds Open WebUI's Mark All as Read at the server until released.
final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'acct-a',
          name: 'Harbour',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final markAllArrived = Completer<void>();
  final markAllGate = Completer<void>();

  @override
  Future<void> markAllConversationsRead() async {
    markAllArrived.complete();
    await markAllGate.future;
  }
}

final class _Channels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => [
    const Channel(id: 'ch1', name: 'harbour'),
  ];
}

/// Records the channels the server is told are read.
final class _Socket extends SocketService {
  _Socket()
    : super(
        serverConfig: const ServerConfig(
          id: 'acct-a',
          name: 'Harbour',
          url: 'https://example.test',
        ),
      );

  final channelReads = <String>[];

  @override
  bool get isConnected => true;

  @override
  void emit(String event, dynamic data) {
    if (event == 'events:channel' &&
        data is Map &&
        (data['data'] as Map?)?['type'] == 'last_read_at') {
      channelReads.add('${data['channel_id']}');
    }
  }
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';

  void settle(String accountId) => state = accountId;
}
