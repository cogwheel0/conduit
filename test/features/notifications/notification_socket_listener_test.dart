import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/notifications/providers/notification_socket_listener.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit/features/notifications/providers/notification_tap_listener.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show NotificationSurface;
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show HermesBackendMode;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/features/notifications/services/notification_router.dart';
import 'package:conduit/features/notifications/services/notification_sound_service.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/notifications/services/removed_connection_notifications.dart';
import 'package:conduit/platform/native_chat_page.dart' show NativeChatPage;
import 'package:conduit/platform/native_screens.dart'
    show nativeScreenFinishedProvider, nativeScreenPushedProvider;
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatDatabaseRepository, ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/database/database_provider.dart'
    show chatDatabaseRepositoryProvider;
import 'package:drift/native.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart'
    show MaterialApp, MediaQuery, Scaffold, SizedBox;
import 'package:flutter/foundation.dart' show TargetPlatform, ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'support/chat_stubs.dart';

import '../../support/attached_router.dart';

class _CapturedChat {
  _CapturedChat({required this.requireFocus, required this.handler});
  final bool requireFocus;
  final SocketChatEventHandler handler;
}

class _CapturedChannel {
  _CapturedChannel({required this.requireFocus, required this.handler});
  final bool requireFocus;
  final SocketChannelEventHandler handler;
}

/// SocketService stand-in that records the wildcard chat/channel handlers the
/// listener registers and lets the test drive them + pump reconnect.
class _MockSocketService implements SocketService {
  final List<_CapturedChat> chat = <_CapturedChat>[];
  final List<_CapturedChannel> channel = <_CapturedChannel>[];
  final _reconnect = StreamController<void>.broadcast();

  @override
  void Function()? roomsJoinedHandler;

  void emitReconnect() => _reconnect.add(null);
  void disposeController() => _reconnect.close();

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    final reg = _CapturedChat(requireFocus: requireFocus, handler: handler);
    chat.add(reg);
    return SocketEventSubscription(() => chat.remove(reg));
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    final reg = _CapturedChannel(requireFocus: requireFocus, handler: handler);
    channel.add(reg);
    return SocketEventSubscription(() => channel.remove(reg));
  }

  @override
  Stream<void> get onReconnect => _reconnect.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The active account, settled as [accountId].
class _SettledAccount extends SettledActiveAccountId {
  _SettledAccount(this.accountId);

  final String? accountId;

  @override
  String? build() => accountId;
}

/// Channels list whose `refresh` is counted (reconnect reconciliation).
/// Delivers notification taps without the platform plugin.
class _TapSource extends LocalNotificationService {
  final StreamController<NotificationTap> _taps =
      StreamController<NotificationTap>.broadcast();

  @override
  Stream<NotificationTap> get taps => _taps.stream;

  @override
  Future<void> initialize() async {}

  void tap(NotificationTap tap) => _taps.add(tap);
}

class _FakeChannelsList extends ChannelsList {
  _FakeChannelsList([
    this.initial = const [Channel(id: 'chan-1', name: 'general')],
  ]);

  final List<Channel> initial;
  int refreshCalls = 0;

  @override
  Future<List<Channel>> build() async => initial;

  @override
  Future<void> refresh({bool quiet = false}) async {
    refreshCalls += 1;
  }
}

class _ReconnectChannelApi extends ApiService {
  _ReconnectChannelApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  String messageId = 'before-reconnect';
  int messageRequests = 0;

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    messageRequests += 1;
    return <Map<String, dynamic>>[
      <String, dynamic>{'id': messageId, 'content': messageId},
    ];
  }
}

/// Records the system notifications shown.
class _ShownNotifications extends LocalNotificationService {
  final List<String> shown = [];
  int _nextId = 0;

  @override
  int nextNotificationId() => ++_nextId;

  /// While set, the platform is ready to post only once it completes.
  Future<void>? readyHeld;

  @override
  Future<bool> ready() async {
    await readyHeld;
    return true;
  }

  @override
  Future<bool> show(
    AppNotification notification, {
    bool playSound = false,
    int? id,
  }) async {
    shown.add(notification.sourceId);
    return true;
  }
}

/// Takes a connection's push off its server once [left] completes.
class _LeavingPush extends PushCoordinator {
  _LeavingPush(this.left);

  final Completer<void> left;

  @override
  PushState build() => const PushState();

  @override
  Future<void> releaseHermesConnection(String connectionId) => left.future;
}

/// Counts the sounds played, each over once [playing] completes.
class _Sounds extends NotificationSoundService {
  final playing = Completer<void>();
  int plays = 0;

  @override
  Future<void> play() async {
    plays++;
    await playing.future;
  }
}

/// An API that answers the details of a channel the list does not hold.
class _ChannelLookupApi extends ApiService {
  _ChannelLookupApi(this.channel)
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final Map<String, dynamic> channel;
  final List<String> reads = [];

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    reads.add(channelId);
    return channel;
  }
}

Map<String, dynamic> _chatCompletion({
  String chatId = 'chat-1',
  bool done = true,
  String type = 'chat:completion',
}) => {
  'chat_id': chatId,
  'message_id': 'msg-1',
  'data': {
    'type': type,
    'data': {'done': done, 'content': 'hello', 'title': 'Greeting'},
  },
};

Map<String, dynamic> _channelMessage({
  String channelId = 'chan-1',
  String type = 'message',
  String content = 'hi',
  String id = 'm1',
  String? model,
}) => {
  'channel_id': channelId,
  'channel': {'type': 'group', 'name': 'general'},
  'data': {
    'type': type,
    'data': {
      'id': id,
      'content': content,
      'meta': ?(model == null ? null : {'model_id': model}),
      'created_at': 1790000000000000000,
      'user': {'id': 'other', 'name': 'Ada'},
    },
  },
};

final class _View extends Notifier<ActiveView> {
  @override
  ActiveView build() => const ActiveView();

  void show(ActiveView view) => state = view;
}

final _view = NotifierProvider<_View, ActiveView>(_View.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const settings = AppSettings(
    notificationsEnabled: true,
    notificationSound: false,
    notificationSoundAlways: false,
    notificationInAppBanner: true,
    notificationSystem: true,
    notificationChatEnabled: true,
    notificationChannelEnabled: true,
  );

  late List<AppNotification> routed;
  late List<AppNotification> unreads;

  ProviderContainer makeContainer(
    _MockSocketService socket, {
    ApiService? api,
    String? accountId = 'acct-1',
    List<Channel> channels = const [Channel(id: 'chan-1', name: 'general')],
    bool appRouter = false,
    AppDatabase? chats,
  }) {
    routed = <AppNotification>[];
    unreads = <AppNotification>[];
    final captureRouter = NotificationRouter(
      readSettings: () => settings,
      readActiveView: () => const ActiveView(),
      isAppForeground: () => true,
      localNotifications: LocalNotificationService(),
      sound: const NotificationSoundService(),
      showInAppBanner: routed.add,
      onChannelUnread: unreads.add,
    );
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        if (appRouter) ...[
          appSettingsProvider.overrideWithValue(settings),
          activeViewProvider.overrideWithValue(const ActiveView()),
          localNotificationServiceProvider.overrideWithValue(
            _ShownNotifications(),
          ),
        ] else
          notificationRouterProvider.overrideWithValue(captureRouter),
        channelsListProvider.overrideWith(() => _FakeChannelsList(channels)),
        if (api != null) apiServiceProvider.overrideWithValue(api),
        if (chats != null) ...[
          activeConversationProvider.overrideWith(() => OpenChatStub(null)),
          chatDatabaseRepositoryProvider.overrideWithValue(
            ChatDatabaseRepository(
              openWebUiDatabase: chats,
              directLocalDatabase: chats,
            ),
          ),
        ],
        settledActiveAccountIdProvider.overrideWith(
          () => _SettledAccount(accountId),
        ),
        currentUserProvider.overrideWith(
          (ref) async => const User(
            id: 'me',
            username: 'me',
            email: 'me@example.com',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  // The chat-back and filter rules of opening a chat belong to the chat
  // list's selection flow, which a tapped notification goes through; they
  // are tested with it.
  testWidgets('a tapped chat notification opens the chat through the chat '
      "list's selection flow", (tester) async {
    final taps = _TapSource();
    final selected = <Conversation>[];
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        localNotificationServiceProvider.overrideWithValue(taps),
        conversationSelectionProvider.overrideWith(
          () => _RecordingSelection(selected),
        ),
      ],
    );
    addTearDown(container.dispose);
    final router = GoRouter(
      initialLocation: '/channel/general',
      routes: [
        GoRoute(path: '/chat', builder: (_, _) => const SizedBox()),
        GoRoute(path: '/channel/:id', builder: (_, _) => const SizedBox()),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    container.read(notificationTapListenerProvider);

    taps.tap(
      const NotificationTap(
        kind: NotificationKind.chatCompletion,
        sourceId: 'chat-1',
      ),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 200 && NavigationService.currentRoute != '/chat'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    });

    check(selected.single.id).equals('chat-1');
    check(
      selected.single.metadata[kChatStorageKindMetadataKey],
    ).equals(ChatStorageKind.openWebUi.name);
    check(NavigationService.currentRoute).equals('/chat');
  });

  // A native screen pushed over the app hides Flutter's page though the app
  // is in front: a banner drawn there would go unseen, and the chat under it
  // is not on screen. The native chat page and the drawer hide it too, but
  // the chat the page shows is on screen.
  group('with a native screen over the app', () {
    late _ShownNotifications local;

    Future<NotificationSurface> route(
      AppNotification notification, {
      bool pushed = false,
    }) {
      final screen = ValueNotifier<bool>(pushed);
      addTearDown(screen.dispose);
      local = _ShownNotifications();
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(settings),
          activeViewProvider.overrideWithValue(
            const ActiveView(chatId: 'chat-open'),
          ),
          localNotificationServiceProvider.overrideWithValue(local),
          nativeScreenPushedProvider.overrideWithValue(screen),
        ],
      );
      addTearDown(container.dispose);
      return container.read(notificationRouterProvider).route(notification);
    }

    // A Direct reply: its switch is the device's, which these settings hold.
    AppNotification reply(String chatId, String key) => AppNotification(
      kind: NotificationKind.chatCompletion,
      scope: const DirectNotificationScope().value,
      title: 'Tide tables',
      body: 'Low tide is at noon.',
      sourceId: chatId,
      dedupKey: key,
    );

    test('a reply in another chat shows as a system notification, and as '
        'the banner with nothing pushed', () async {
      check(
        await route(reply('chat-other', 'k-1'), pushed: true),
      ).equals(NotificationSurface.system);
      check(local.shown).deepEquals(['chat-other']);
      check(
        await route(reply('chat-other', 'k-2')),
      ).equals(NotificationSurface.banner);
      check(local.shown).isEmpty();
    });

    test('a reply in the chat under the screen alerts, and stays quiet with '
        'nothing pushed', () async {
      check(
        await route(reply('chat-open', 'k-3'), pushed: true),
      ).equals(NotificationSurface.system);
      check(local.shown).deepEquals(['chat-open']);
      check(
        await route(reply('chat-open', 'k-4')),
      ).equals(NotificationSurface.suppressed);
      check(local.shown).isEmpty();
    });

    AppNotification waiting(String key) => AppNotification(
      kind: NotificationKind.chatWaiting,
      scope: const NotificationScope.hermes('conn-1').value,
      title: 'Tide tables',
      body: '',
      sourceId: 'session-9',
      dedupKey: key,
      group: 'hermes:session-9',
      sharesPushDedupKey: false,
    );

    test('a question held back while the screen came up goes once the screen '
        'is done, not before the chat it opens shows', () async {
      final screen = ValueNotifier<bool>(false);
      addTearDown(screen.dispose);
      final finished = ValueNotifier<int>(0);
      addTearDown(finished.dispose);
      final sounds = _Sounds();
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(
            settings.copyWith(
              notificationSystem: false,
              notificationSound: true,
              notificationSoundAlways: true,
            ),
          ),
          activeViewProvider.overrideWithValue(const ActiveView()),
          nativeScreenPushedProvider.overrideWithValue(screen),
          nativeScreenFinishedProvider.overrideWithValue(finished),
          notificationSoundServiceProvider.overrideWithValue(sounds),
        ],
      );
      addTearDown(container.dispose);
      final router = container.read(notificationRouterProvider);
      final first = router.route(waiting('push'), alreadyClaimed: true);
      check(
        await router.route(waiting('own')),
      ).equals(NotificationSurface.suppressed);
      screen.value = true;
      sounds.playing.complete();
      check(await first).equals(NotificationSurface.silent);
      await pumpEventQueue();
      check(sounds.plays).equals(1);
      screen.value = false;
      await pumpEventQueue();
      check(sounds.plays).equals(1);
      finished.value++;
      await pumpEventQueue();
      check(sounds.plays).equals(2);
    });

    test('an alert on its way for a Hermes connection that is removed is not '
        'posted', () async {
      final screen = ValueNotifier<bool>(true);
      addTearDown(screen.dispose);
      final getting = Completer<void>();
      final local = _ShownNotifications()..readyHeld = getting.future;
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({PreferenceKeys.pushEnabled: true}),
      );
      addTearDown(PreferencesStore.debugReset);
      final leaving = Completer<void>();
      final remove = Provider(
        (ref) =>
            (String id) => clearRemovedHermesConnection(ref, id),
      );
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(settings),
          activeViewProvider.overrideWithValue(const ActiveView()),
          localNotificationServiceProvider.overrideWithValue(local),
          nativeScreenPushedProvider.overrideWithValue(screen),
          pushCoordinatorProvider.overrideWith(() => _LeavingPush(leaving)),
        ],
      );
      addTearDown(container.dispose);
      final routing = container
          .read(notificationRouterProvider)
          .route(waiting('own'));
      await pumpEventQueue();
      // Told at once, not after push has been taken off the server.
      final removing = container.read(remove)('conn-1');
      getting.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      leaving.complete();
      await removing;
      check(local.shown).isEmpty();
    });

    testWidgets('a reply told while Settings is open shows once that has '
        'closed, not before', (tester) async {
      final bridge = NativeSheetBridge.instance..debugSettingsSheetOpen = true;
      addTearDown(() => bridge.debugSettingsSheetOpen = false);
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(settings),
          activeViewProvider.overrideWithValue(const ActiveView()),
          localNotificationServiceProvider.overrideWithValue(
            _ShownNotifications(),
          ),
          primaryAccountProvider.overrideWithValue(
            const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'acct-1'),
          ),
          hermesActiveConnectionIdProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );
      final said = find.textContaining('Tide tables');

      check(
        await container
            .read(notificationRouterProvider)
            .route(reply('chat-other', 'k-7')),
      ).equals(NotificationSurface.banner);
      await tester.pump(const Duration(seconds: 1));
      check(said.evaluate()).isEmpty();

      bridge.onDismissed();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      check(said.evaluate()).length.equals(1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      check(said.evaluate()).isEmpty();
    });

    testWidgets('a banner that Settings covers is gone once its account is '
        'signed out there', (tester) async {
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      PlatformUiCapabilities.debugNativeIOS26Override = false;
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final bridge = NativeSheetBridge.instance;
      addTearDown(() => bridge.debugSettingsSheetOpen = false);
      for (final signedOut in [false, true]) {
        final container = ProviderContainer(
          overrides: [
            appSettingsProvider.overrideWithValue(settings),
            activeViewProvider.overrideWithValue(const ActiveView()),
            localNotificationServiceProvider.overrideWithValue(
              _ShownNotifications(),
            ),
            // Another account has the chats all along.
            primaryAccountProvider.overrideWithValue(
              const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'other'),
            ),
            hermesActiveConnectionIdProvider.overrideWithValue(null),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: NavigationService.navigatorKey,
            home: const Scaffold(body: SizedBox.expand()),
          ),
        );
        final said = find.textContaining('Tide tables');
        final router = container.read(notificationRouterProvider);
        final notice = reply('chat-other', 'k-8$signedOut');
        await router.route(notice);
        await tester.pump(const Duration(seconds: 1));
        check(said.evaluate()).length.equals(1);

        bridge.debugSettingsSheetOpen = true;
        await tester.pump();
        check(said.evaluate()).isEmpty();
        if (signedOut) router.signedOut(notice.scope);
        bridge.onDismissed();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        check(said.evaluate()).length.equals(signedOut ? 0 : 1);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
    });

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('on ${platform.name}, a banner goes once its chat or channel is '
          'opened another way', (tester) async {
        PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
        PlatformUiCapabilities.debugNativeIOS26Override = false;
        PlatformUiCapabilities.debugPlatformOverride = platform;
        addTearDown(PlatformUiCapabilities.resetDebugOverrides);
        PreferencesStore.debugOverride(
          InMemoryKeyValueStore({PreferenceKeys.activeServerId: 'acct-1'}),
        );
        addTearDown(PreferencesStore.debugReset);
        final container = ProviderContainer(
          overrides: [
            appSettingsProvider.overrideWithValue(settings),
            activeViewProvider.overrideWith((ref) => ref.watch(_view)),
            localNotificationServiceProvider.overrideWithValue(
              _ShownNotifications(),
            ),
            primaryAccountProvider.overrideWithValue(
              const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'acct-1'),
            ),
            hermesActiveConnectionIdProvider.overrideWithValue(null),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              navigatorKey: NavigationService.navigatorKey,
              // A screen reader is on.
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(accessibleNavigation: true),
                child: child!,
              ),
              home: const Scaffold(body: SizedBox.expand()),
            ),
          ),
        );
        const direct = DirectNotificationScope();
        const account = OpenWebUiNotificationScope('acct-1');
        AppNotification of(NotificationKind kind, String scope, String id) =>
            AppNotification(
              kind: kind,
              scope: scope,
              title: 'Tides $id',
              body: 'At noon.',
              sourceId: id,
              dedupKey: '$scope|$id',
            );
        final router = container.read(notificationRouterProvider);
        // The later ones wait behind the first.
        for (final notification in [
          of(NotificationKind.chatCompletion, direct.value, 'chat'),
          of(NotificationKind.channelMessage, account.value, 'channel'),
          of(NotificationKind.chatCompletion, direct.value, 'other'),
        ]) {
          check(
            await router.route(notification),
          ).equals(NotificationSurface.banner);
        }
        List<String> shown() => [
          for (final id in ['chat', 'channel', 'other'])
            if (find.textContaining('Tides $id').evaluate().isNotEmpty) id,
        ];
        Future<void> look(ActiveView view) async {
          container.read(_view.notifier).show(view);
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump(const Duration(milliseconds: 500));
        }

        await tester.pump();
        // On Android it stays until it is pressed, on iOS for its time.
        await tester.pump(switch (platform) {
          TargetPlatform.android => const Duration(minutes: 1),
          _ => const Duration(seconds: 1),
        });
        check(shown()).deepEquals(['chat']);
        await look(const ActiveView(chatId: 'chat'));
        check(shown()).deepEquals(['channel']);
        await look(const ActiveView());
        check(shown()).deepEquals(['channel']);
        await look(
          const ActiveView(channelId: 'channel', openWebUiAccountId: 'acct-1'),
        );
        check(shown()).deepEquals(['other']);
        await look(const ActiveView(chatId: 'other'));
        check(shown()).isEmpty();
        await tester.pumpAndSettle();
      });
    }

    test('under the native chat page, a reply in another chat shows as a '
        'system notification, and one in its chat stays quiet', () async {
      final page = NativeChatPage.instance.covering;
      page.value = true;
      addTearDown(() => page.value = false);
      check(
        await route(reply('chat-other', 'k-5')),
      ).equals(NotificationSurface.system);
      check(local.shown).deepEquals(['chat-other']);
      check(
        await route(reply('chat-open', 'k-6')),
      ).equals(NotificationSurface.suppressed);
      check(local.shown).isEmpty();
    });
  });

  test('registers one wildcard chat + channel handler, requireFocus:false', () {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);

    container.read(notificationSocketListenerProvider);

    check(socket.chat).length.equals(1);
    check(socket.channel).length.equals(1);
    check(socket.chat.single.requireFocus).isFalse();
    check(socket.channel.single.requireFocus).isFalse();
  });

  test('routes a notifiable chat completion', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);

    socket.chat.single.handler(_chatCompletion(), null);
    await Future<void>.delayed(Duration.zero);

    check(routed).length.equals(1);
    check(routed.single.kind).equals(NotificationKind.chatCompletion);
    check(routed.single.scope).equals('owui:acct-1');
    check(routed.single.dedupKey).equals('owui:acct-1|chat:chat-1:msg-1');
  });

  test('a reply that ends without text after an error is told as failed, and '
      'one that has text as finished', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);

    for (final (id, content, kind) in [
      ('msg-1', '', NotificationKind.replyFailed),
      ('msg-2', 'hello', NotificationKind.chatCompletion),
    ]) {
      routed.clear();
      for (final data in [
        {
          'error': {'detail': 'The desk is closed.'},
        },
        {'done': true, 'content': content, 'title': 'Greeting'},
      ]) {
        socket.chat.single.handler({
          'chat_id': 'chat-1',
          'message_id': id,
          'data': {'type': 'chat:completion', 'data': data},
        }, null);
      }
      await Future<void>.delayed(Duration.zero);
      check(routed.single.kind).equals(kind);
    }
  });

  test('a finished reply in a chat with a local id is told under the id the '
      'chat goes by now, and not at all once a temporary chat is left', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in ['local:tides', 'kiln-log']) {
      await db.chatsDao.upsertServerChat(rows: storedChatRows(id));
    }
    await db.syncMetaDao.setChatRemapTarget('local:kiln', 'kiln-log');
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket, chats: db);
    container.read(notificationSocketListenerProvider);

    Future<List<(String, String?)>> told(String chatId) async {
      routed.clear();
      socket.chat.single.handler(_chatCompletion(chatId: chatId), null);
      await pumpEventQueue();
      return [for (final n in routed) (n.sourceId, n.group)];
    }

    check(await told('local:tides')).deepEquals([
      ('local:tides', 'chat:local:tides'),
    ]);
    check(await told('local:kiln')).deepEquals([
      ('kiln-log', 'chat:kiln-log'),
    ]);
    check(await told('local:s1:harbour')).isEmpty();
  });

  test('signing out while a finished reply\'s chat is looked up tells nothing',
      () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.upsertServerChat(rows: storedChatRows('local:tides'));
    for (final signsOut in [false, true]) {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = makeContainer(socket, chats: db);
      container.read(notificationSocketListenerProvider);

      socket.chat.single.handler(_chatCompletion(chatId: 'local:tides'), null);
      await Future<void>.value();
      check(routed).isEmpty();
      if (signsOut) {
        container.read(notificationRouterProvider).signedOut('owui:acct-1');
      }
      await pumpEventQueue();
      check(routed).length.equals(signsOut ? 0 : 1);
    }
  });

  test('routes nothing before an account settles', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket, accountId: null);
    container.read(notificationSocketListenerProvider);
    await container.read(currentUserProvider.future);

    socket.chat.single.handler(_chatCompletion(), null);
    socket.channel.single.handler(_channelMessage(), null);
    await Future<void>.delayed(Duration.zero);

    check(routed).isEmpty();
  });

  test('ignores a non-terminal completion frame', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);

    socket.chat.single.handler(_chatCompletion(done: false), null);
    await Future<void>.delayed(Duration.zero);

    check(routed).isEmpty();
  });

  test('ignores a non-notifiable chat type', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);

    socket.chat.single.handler(_chatCompletion(type: 'chat:title'), null);
    await Future<void>.delayed(Duration.zero);

    check(routed).isEmpty();
  });

  test('routes a notifiable channel message', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);
    await container.read(currentUserProvider.future); // resolve self id
    await container.read(channelsListProvider.future);

    socket.channel.single.handler(_channelMessage(), null);
    await Future<void>.delayed(Duration.zero);

    check(routed).length.equals(1);
    check(routed.single.kind).equals(NotificationKind.channelMessage);
    check(routed.single.dedupKey).equals('owui:acct-1|channel:chan-1:m1');
  });

  test('a message counted unread brings its time to the list, which Mark as '
      'Read goes by', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket, appRouter: true);
    container.read(notificationSocketListenerProvider);
    await container.read(currentUserProvider.future);
    await container.read(channelsListProvider.future);

    socket.channel.single.handler(_channelMessage(), null);
    await pumpEventQueue();

    final row = container.read(channelsListProvider).value!.single;
    check(row.unreadCount).equals(1);
    check(row.lastMessageAt).equals(1790000000000000000);
  });

  test('a message that mentions the user and a model alerts once: not for the '
      'answer, which comes empty and as the asker\'s', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);
    await container.read(currentUserProvider.future);
    await container.read(channelsListProvider.future);

    socket.channel.single.handler(
      _channelMessage(content: '<@U:me|Me>, and <@M:oak|Oak>?'),
      null,
    );
    socket.channel.single.handler(
      _channelMessage(id: 'm2', content: '', model: 'oak'),
      null,
    );
    await pumpEventQueue();

    check(routed.map((it) => it.dedupKey))
        .deepEquals(['owui:acct-1|channel:chan-1:m1']);
    check(unreads).length.equals(2);
  });

  // Open WebUI 0.12.1 +layout.svelte with shouldNotifyChannelMessage.
  group('a channel set to mentions only', () {
    const muted = [
      Channel(id: 'chan-1', name: 'general', isChannelMuted: true),
    ];

    Future<ProviderContainer> start(
      _MockSocketService socket, {
      ApiService? api,
      List<Channel> channels = muted,
    }) async {
      final container = makeContainer(socket, api: api, channels: channels);
      container.read(notificationSocketListenerProvider);
      await container.read(currentUserProvider.future);
      await container.read(channelsListProvider.future);
      return container;
    }

    test('counts a message without a mention but does not alert', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      await start(socket);

      socket.channel.single.handler(_channelMessage(), null);
      await Future<void>.delayed(Duration.zero);

      check(routed).isEmpty();
      check(unreads).length.equals(1);
    });

    test('alerts for a message that mentions the user', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      await start(socket);

      socket.channel.single.handler(
        _channelMessage(content: 'ping <@U:me|Me>'),
        null,
      );
      await Future<void>.delayed(Duration.zero);

      check(routed).length.equals(1);
    });

    test('reads the setting of a channel the list does not hold', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final api = _ChannelLookupApi({
        'id': 'chan-2',
        'name': 'new',
        'is_channel_muted': true,
      });
      await start(socket, api: api, channels: const []);

      socket.channel.single.handler(_channelMessage(channelId: 'chan-2'), null);
      await Future<void>.delayed(Duration.zero);

      check(api.reads).deepEquals(['chan-2']);
      check(routed).isEmpty();
    });

    test('channel:mute updates the list for any channel', () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = await start(
        socket,
        channels: const [Channel(id: 'chan-1', name: 'general')],
      );

      socket.channel.single.handler({
        'channel_id': 'chan-1',
        'data': {
          'type': 'channel:mute',
          'data': {'is_channel_muted': true},
        },
      }, null);
      await Future<void>.delayed(Duration.zero);

      check(
        container.read(channelsListProvider).value!.single.isChannelMuted,
      ).isTrue();
      check(routed).isEmpty();

      socket.channel.single.handler(_channelMessage(), null);
      await Future<void>.delayed(Duration.zero);
      check(routed).isEmpty();
    });
  });

  test(
    'skips channel classification until the current user resolves',
    () async {
      final socket = _MockSocketService();
      addTearDown(socket.disposeController);
      final container = makeContainer(socket);
      container.read(notificationSocketListenerProvider);

      // Do NOT await currentUserProvider: id is still unresolved, so a channel
      // message must be skipped rather than risk self-notifying.
      socket.channel.single.handler(_channelMessage(), null);
      await Future<void>.delayed(Duration.zero);

      check(routed).isEmpty();
    },
  );

  test('reconnect reconciles channel unread via refresh', () async {
    final socket = _MockSocketService();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket);
    container.read(notificationSocketListenerProvider);

    final channels =
        container.read(channelsListProvider.notifier) as _FakeChannelsList;
    final before = channels.refreshCalls;

    socket.emitReconnect();
    await Future<void>.delayed(Duration.zero);

    check(channels.refreshCalls).equals(before + 1);

    // Once the connection is in its rooms, again, to tell what was read; with
    // no channel shown there is nothing to tell.
    socket.roomsJoinedHandler!();
    check(channels.refreshCalls).equals(before + 1);
    container.read(newestShownInChannelsProvider)['chan-1'] = 1;
    socket.roomsJoinedHandler!();
    check(channels.refreshCalls).equals(before + 2);
  });

  test('reconnect also reloads cached channel messages', () async {
    final socket = _MockSocketService();
    final api = _ReconnectChannelApi();
    addTearDown(socket.disposeController);
    final container = makeContainer(socket, api: api);
    container.read(notificationSocketListenerProvider);
    final messages = channelMessagesProvider('chan-1');
    final messagesSubscription = container.listen(messages, (_, _) {});
    addTearDown(messagesSubscription.close);
    final initial = await container.read(messages.future);
    check(initial.single.id).equals('before-reconnect');

    api.messageId = 'after-reconnect';
    socket.emitReconnect();
    await Future<void>.delayed(Duration.zero);
    final refreshed = await container.read(messages.future);

    check(refreshed.single.id).equals('after-reconnect');
    check(api.messageRequests).equals(2);
  });

  test('re-binds handlers when the socket instance changes', () {
    final socket1 = _MockSocketService();
    final socket2 = _MockSocketService();
    addTearDown(socket1.disposeController);
    addTearDown(socket2.disposeController);
    final container = makeContainer(socket1);

    container.read(notificationSocketListenerProvider);
    check(socket1.chat).length.equals(1);

    container.updateOverrides([
      socketServiceProvider.overrideWithValue(socket2),
      notificationRouterProvider.overrideWithValue(
        container.read(notificationRouterProvider),
      ),
      channelsListProvider.overrideWith(_FakeChannelsList.new),
      settledActiveAccountIdProvider.overrideWith(
        () => _SettledAccount('acct-1'),
      ),
      currentUserProvider.overrideWith(
        (ref) async => const User(
          id: 'me',
          username: 'me',
          email: 'me@example.com',
          role: 'user',
        ),
      ),
    ]);

    // Old subscriptions disposed, fresh ones registered on the new socket.
    check(socket1.chat).isEmpty();
    check(socket1.channel).isEmpty();
    check(socket2.chat).length.equals(1);
    check(socket2.channel).length.equals(1);
  });

  group('pushCoversNotification', () {
    late DateTime now;
    late HermesPushWatches watches;

    setUp(() {
      now = DateTime(2026, 10, 10, 12);
      watches = HermesPushWatches(now: () => now);
    });

    PushState pushWith(
      PushTarget target, {
      PushStatus status = PushStatus.on,
      bool optedOut = false,
      bool enabled = true,
      PushOrigin origin = PushOrigin.conduit,
      String pluginVersion = '1.1.1',
      List<String> events = const ['reply', 'reply_failed'],
    }) => PushState(
      enabled: enabled,
      targets: {
        target.scope: PushTargetState(
          target: target,
          status: status,
          optedOut: optedOut,
          origin: origin,
          pluginVersion: pluginVersion,
          events: events,
        ),
      },
    );

    HermesPushTarget hermes(HermesBackendMode mode) => HermesPushTarget(
      connectionId: 'conn-1',
      label: 'Home',
      baseUrl: 'https://hermes.example',
      mode: mode,
    );

    final turn = AppNotification(
      kind: NotificationKind.chatCompletion,
      scope: 'hermes:conn-1',
      title: 'Plan',
      body: 'Done.',
      sourceId: 's-1',
      dedupKey: 'hermes:conn-1|hermes:s-1:local',
      group: 'hermes:s-1',
      sharesPushDedupKey: false,
    );

    // The rule is the core's `hermesPushCovers`: this checks that the watch,
    // the plugin's version and the dashboard's wire reach it.
    test('a Hermes reply is decided by its watch, plugin and wire', () {
      final target = hermes(HermesBackendMode.desktopGateway);
      bool covers({String plugin = '1.1.1', bool? authority, String? id}) =>
          pushCoversNotification(
            pushWith(target, pluginVersion: plugin),
            id == null ? turn : turn.copyWith(sourceId: id),
            watches: watches,
            sessionAuthority: (_) => authority,
          );
      check(covers(authority: false)).isTrue();
      check(covers(authority: true)).isFalse();
      watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
      check(covers(authority: true)).isTrue();
      check(covers(authority: true, id: 's-2')).isFalse();
      check(covers(authority: true, plugin: '1.1.0')).isFalse();
      // A watch taken after the turn's run started counts from the next one.
      watches.startTurn('conn-1', 's-3');
      watches.record('conn-1', 's-3', ttl: const Duration(hours: 6));
      check(covers(authority: true, id: 's-3')).isFalse();
    });

    // The plugin decides the prompt against the watch it held as the turn's
    // run started, as it does the reply: one of the two alerts, never none.
    test('a waiting Hermes chat counts as pushed exactly as its reply', () {
      final target = hermes(HermesBackendMode.desktopGateway);
      final waiting = turn.copyWith(
        kind: NotificationKind.chatWaiting,
        dedupKey: 'hermes:conn-1|waiting:local:1:hermes:conn-1:approval-1',
      );
      bool covers(String session, {List<String>? events}) =>
          pushCoversNotification(
            pushWith(
              target,
              events: events ?? const ['reply', 'reply_failed', 'waiting'],
            ),
            waiting.copyWith(sourceId: session),
            watches: watches,
            sessionAuthority: (_) => true,
          );
      // Watched before its run started: the push stands in for the alert.
      watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
      watches.startTurn('conn-1', 's-1');
      check(covers('s-1')).isTrue();
      // Watched only after: the app alerts by itself.
      watches.startTurn('conn-1', 's-2');
      watches.record('conn-1', 's-2', ttl: const Duration(hours: 6));
      check(covers('s-2')).isFalse();
      // Not subscribed (an older plugin, or the switch was off then).
      check(covers('s-1', events: const ['reply', 'reply_failed'])).isFalse();
    });

    // Waiting for You was off as the turn started, so the plugin queued no
    // push for its prompt; turning it on since changes the subscription, not
    // that prompt.
    test('a waiting chat whose turn started before waiting was subscribed '
        'is left to the app', () {
      final target = hermes(HermesBackendMode.responsesApi);
      final waiting = turn.copyWith(kind: NotificationKind.chatWaiting);
      final push = pushWith(
        target,
        events: const ['reply', 'reply_failed', 'waiting'],
      );
      watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
      watches.startTurn('conn-1', 's-1', waitingPushed: false);
      check(pushCoversNotification(push, waiting, watches: watches)).isFalse();
      watches.startTurn('conn-1', 's-1', waitingPushed: true);
      check(pushCoversNotification(push, waiting, watches: watches)).isTrue();
    });

    // A waiting push needs the plugin's version in every mode, unlike an API
    // server reply: a turn sent while it was read again keeps the alert.
    test('a waiting chat whose turn started during a version read is left '
        'to the app', () {
      final target = hermes(HermesBackendMode.responsesApi);
      final waiting = turn.copyWith(kind: NotificationKind.chatWaiting);
      final push = pushWith(
        target,
        events: const ['reply', 'reply_failed', 'waiting'],
      );
      watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
      watches.readingVersion('conn-1', reading: true);
      watches.startTurn('conn-1', 's-1', waitingPushed: true);
      check(pushCoversNotification(push, waiting, watches: watches)).isFalse();
      // Its reply still counts on the watch alone.
      check(pushCoversNotification(push, turn, watches: watches)).isTrue();
    });

    test('an Open WebUI chat waiting is never left to a push', () {
      final push = pushWith(
        const OpenWebUiPushTarget(accountId: 'acct-1', label: 'Ada'),
        origin: PushOrigin.any,
      );
      final frame = turn.copyWith(
        kind: NotificationKind.chatWaiting,
        scope: 'owui:acct-1',
        sourceId: 'c1',
      );
      check(pushCoversNotification(push, frame, watches: watches)).isFalse();
    });

    test('nothing pushes unless push is on for the scope', () {
      watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
      final target = hermes(HermesBackendMode.desktopGateway);
      for (final push in [
        null,
        pushWith(target, enabled: false),
        pushWith(target, status: PushStatus.verifying),
        pushWith(target, optedOut: true),
      ]) {
        check(pushCoversNotification(push, turn, watches: watches)).isFalse();
      }
      check(
        pushCoversNotification(
          pushWith(target, status: PushStatus.updateAvailable),
          turn,
          watches: watches,
        ),
      ).isTrue();
    });

    test('an Open WebUI account pushes replies for all chats', () {
      final push = pushWith(
        const OpenWebUiPushTarget(accountId: 'acct-1', label: 'Ada'),
        origin: PushOrigin.any,
      );
      final frame = turn.copyWith(
        scope: 'owui:acct-1',
        sourceId: 'c1',
        dedupKey: 'owui:acct-1|chat:c1:x',
      );
      check(pushCoversNotification(push, frame, watches: watches)).isTrue();
    });

    test('a reply may not push for an account notifying Conduit chats', () {
      // Its server pushes only replies to Conduit's own requests, and the
      // event does not say whose request this answered.
      final push = pushWith(
        const OpenWebUiPushTarget(accountId: 'acct-1', label: 'Ada'),
      );
      final frame = turn.copyWith(
        scope: 'owui:acct-1',
        sourceId: 'c1',
        dedupKey: 'owui:acct-1|chat:c1:x',
      );
      check(pushCoversNotification(push, frame, watches: watches)).isFalse();
      check(
        pushCoversNotification(
          push,
          frame.copyWith(kind: NotificationKind.replyFailed),
          watches: watches,
        ),
      ).isFalse();
      // Channel messages push whatever the origin.
      final message = frame.copyWith(
        kind: NotificationKind.channelMessage,
        sourceId: 'chan-1',
        dedupKey: 'owui:acct-1|channel:chan-1:x',
        group: 'channel:chan-1',
      );
      check(pushCoversNotification(push, message, watches: watches)).isTrue();
    });
  });
}

/// Records what a tap asks the chat list to open, and opens it.
final class _RecordingSelection extends ConversationSelection {
  _RecordingSelection(this.selected);

  final List<Conversation> selected;

  @override
  Future<ConversationSelectionResult> select(
    Conversation summary, {
    ChatOpenAttempt? page,
  }) async {
    selected.add(summary);
    return const ConversationSelectionResult.committed();
  }
}
