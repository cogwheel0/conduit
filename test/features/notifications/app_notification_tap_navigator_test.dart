import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart'
    show sidebarOverlayDismissRequestProvider;
import 'package:conduit/features/navigation/widgets/drawer_shell_page.dart'
    show SidebarOverlayDismissListener;
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/features/notifications/services/notification_tap_router.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart'
    show NativeSheetHostApi;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatDatabaseRepository, ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show chatDatabaseRepositoryProvider;
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show BasicMessageChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' as app;

import 'support/chat_stubs.dart';

import '../../support/attached_router.dart';

/// Calls [onRead] as the database is read.
final class _ReadHook extends QueryInterceptor {
  void Function()? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    onRead?.call();
    return executor.runSelect(statement, args);
  }
}

/// Records the chat a tap asked to open and answers with [result].
final class _RecordingSelection extends ConversationSelection {
  _RecordingSelection(this.result, this.selected);

  final ConversationSelectionResult result;
  final List<Conversation> selected;

  @override
  Future<ConversationSelectionResult> select(Conversation summary) async {
    selected.add(summary);
    return result;
  }
}

/// The Hermes service of one connection; nothing else is called on it.
class _HermesService extends Fake implements HermesBackendService {
  _HermesService(this.connectionId);

  final String? connectionId;

  @override
  HermesConfig get config => HermesConfig(connectionId: connectionId);
}

/// The Hermes connection in use, switchable by the test.
class _ActiveHermes extends Notifier<String?> {
  @override
  String? build() => 'conn-home';

  void use(String connectionId) => state = connectionId;
}

final _activeHermesProvider = NotifierProvider<_ActiveHermes, String?>(
  _ActiveHermes.new,
);

/// A session list that loads when the test says.
class _PendingSessions extends HermesSessionsController {
  _PendingSessions(this._sessions);

  final Future<List<HermesSessionSummary>> _sessions;

  @override
  Future<List<HermesSessionSummary>> build() => _sessions;
}

/// Records the connections switched to.
class _Switches extends HermesConfigController {
  final switches = <String>[];

  @override
  HermesConfig build() => const HermesConfig();

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async => switches.add(connectionId);
}

final _navigatorProvider = Provider<AppNotificationTapNavigator>(
  AppNotificationTapNavigator.new,
);

void main() {
  group('openOpenWebUiChat', () {
    late List<Conversation> selected;

    ProviderContainer containerAnswering(
      ConversationSelectionResult result, {
      String? open,
      AppDatabase? chats,
    }) {
      selected = [];
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(() => OpenChatStub(open)),
          if (chats != null)
            chatDatabaseRepositoryProvider.overrideWithValue(
              ChatDatabaseRepository(
                openWebUiDatabase: chats,
                directLocalDatabase: chats,
              ),
            ),
          conversationSelectionProvider.overrideWith(
            () => _RecordingSelection(result, selected),
          ),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('opens the chat through the selection flow', () async {
      final container = containerAnswering(
        const ConversationSelectionResult.canceled(),
      );

      await container.read(_navigatorProvider).openOpenWebUiChat('c1');

      // The flow waits for the account's storage, loads the chat (from the
      // server without a copy here) and makes it the active conversation.
      check(selected).length.equals(1);
      check(selected.single.id).equals('c1');
      check(selected.single.metadata[kChatStorageKindMetadataKey])
          .equals(ChatStorageKind.openWebUi.name);
    });

    /// A router on a channel's page.
    void attachRouter() {
      final router = GoRouter(
        initialLocation: '/channel/general',
        routes: [
          GoRoute(path: '/chat', builder: (_, _) => const SizedBox()),
          GoRoute(path: '/channel/:id', builder: (_, _) => const SizedBox()),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
    }

    test('a temporary chat still open is gone back to, not loaded', () async {
      final container = containerAnswering(
        const ConversationSelectionResult.canceled(),
        open: 'local:s1:harbour',
      );
      attachRouter();
      check(NavigationService.currentRoute).not((it) => it.equals('/chat'));
      final loading = container.read(conversationSelectionProvider).generation;

      await container
          .read(_navigatorProvider)
          .openOpenWebUiChat('local:s1:harbour');

      check(
        because: 'a chat still loading would take over from it',
        container.read(conversationSelectionProvider).generation,
      ).not((it) => it.equals(loading));

      check(selected).isEmpty();
      check(NavigationService.currentRoute).equals('/chat');
      check(container.read(sidebarOverlayDismissRequestProvider)).equals(1);
    });

    test('the choice changes with another chat or New Chat, not with the '
        "open chat's id", () {
      final container = containerAnswering(
        const ConversationSelectionResult.canceled(),
        open: 'local:tides',
      );
      final navigator = container.read(_navigatorProvider);
      final open = container.read(activeConversationProvider.notifier);
      final before = navigator.chatChoice();

      open.remapIdInPlace(fromId: 'local:tides', toId: 'tides');
      check(container.read(activeConversationProvider)?.id).equals('tides');
      check(navigator.chatChoice()).equals(before);

      open.clear();
      final cleared = navigator.chatChoice();
      check(cleared).not((it) => it.equals(before));
      container.read(conversationSelectionProvider.notifier).cancel();
      check(navigator.chatChoice()).not((it) => it.equals(cleared));
    });

    test('a chat that took its server id meanwhile is looked up again, '
        'once', () async {
      final reads = _ReadHook();
      final db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      addTearDown(db.close);
      await db.chatsDao.upsertServerChat(rows: storedChatRows('kiln-log'));
      await db.syncMetaDao.setChatRemapTarget('local:kiln', 'kiln-log');
      for (final since in ['nothing', 'another chat', 'another tap']) {
        final container = containerAnswering(
          ConversationSelectionResult.failed(
            StateError('not found'),
            StackTrace.empty,
          ),
          chats: db,
        );

        if (since == 'another chat') {
          reads.onRead = container
              .read(conversationSelectionProvider.notifier)
              .cancel;
        }
        await container
            .read(_navigatorProvider)
            .openOpenWebUiChat(
              'local:kiln',
              stillLatest: () => since != 'another tap',
            );
        reads.onRead = null;

        // Not over another chat chosen, or notification tapped, since.
        check([for (final c in selected) c.id])
            .deepEquals(['local:kiln', if (since == 'nothing') 'kiln-log']);
      }
    });

    test('a chat that has opened does not go in front of a channel tapped '
        'since', () async {
      for (final latest in [true, false]) {
        final container = containerAnswering(
          const ConversationSelectionResult.committed(),
        );
        attachRouter();
        await container
            .read(_navigatorProvider)
            .openOpenWebUiChat('c1', stillLatest: () => latest);
        check(NavigationService.currentRoute)
            .equals(latest ? '/chat' : '/channel/general');
      }
    });

    test('a chat still loading as a channel is tapped is not chosen', () async {
      final container = containerAnswering(
        const ConversationSelectionResult.canceled(),
      );
      attachRouter();
      final loading = container.read(conversationSelectionProvider).generation;

      container.read(_navigatorProvider).openChannel('general');

      check(container.read(conversationSelectionProvider).generation)
          .not((it) => it.equals(loading));
      check(NavigationService.currentRoute).equals('/channel/general');
    });

    test('a chat that fails to load does not throw', () async {
      final container = containerAnswering(
        ConversationSelectionResult.failed(
          StateError('storage'),
          StackTrace.empty,
        ),
      );

      await container.read(_navigatorProvider).openOpenWebUiChat('c1');

      check(selected.single.id).equals('c1');
    });
  });

  group('the sidebar', () {
    /// The app's shape: the sidebar around chat and channels, and Settings a
    /// page over them, opened from the open sidebar.
    Future<(ProviderContainer, ResponsiveDrawerLayoutState)> underSettings(
      WidgetTester tester,
      Size size,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer(
        overrides: [
          conversationSelectionProvider.overrideWith(
            () => _RecordingSelection(
              const ConversationSelectionResult.committed(),
              [],
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      final router = GoRouter(
        initialLocation: Routes.chat,
        routes: [
          ShellRoute(
            builder: (_, _, child) => ResponsiveDrawerLayout(
              key: layoutKey,
              drawer: const SizedBox.expand(),
              layoutBuilder: (layout) =>
                  SidebarOverlayDismissListener(child: layout),
              child: child,
            ),
            routes: [
              GoRoute(path: Routes.chat, builder: (_, _) => const Text('Chat')),
              GoRoute(
                path: Routes.channel,
                builder: (_, _) => const Text('Channel'),
              ),
            ],
          ),
          GoRoute(
            path: Routes.profile,
            builder: (_, _) => const Text('Settings'),
          ),
        ],
      );
      addTearDown(router.dispose);
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      layoutKey.currentState!.open();
      await tester.pumpAndSettle();
      unawaited(NavigationService.pushTo(Routes.profile));
      await tester.pumpAndSettle();
      check(find.text('Settings').evaluate()).isNotEmpty();
      check(layoutKey.currentState!.isOpen).isTrue();
      return (container, layoutKey.currentState!);
    }

    for (final (device, size, staysOpen) in [
      ('phone', const Size(390, 844), false),
      ('tablet', const Size(1024, 1366), true),
    ]) {
      for (final (target, page, open)
          in <
            (
              String,
              String,
              FutureOr<void> Function(AppNotificationTapNavigator),
            )
          >[
            (
              'chat',
              'Chat',
              (navigator) =>
                  navigator.openLibreChatConversation('c1', title: 'Plan'),
            ),
            ('channel', 'Channel', (navigator) => navigator.openChannel('ch1')),
          ]) {
        testWidgets(
          staysOpen
              ? 'stays beside a $target opened on a $device'
              : 'makes way for a $target opened on a $device',
          (tester) async {
            final (container, sidebar) = await underSettings(tester, size);

            await open(container.read(_navigatorProvider));
            await tester.pumpAndSettle();

            check(find.text('Settings').evaluate()).isEmpty();
            check(find.text(page).evaluate()).isNotEmpty();
            check(sidebar.isOpen).equals(staysOpen);
          },
        );
      }
    }
  });

  group('on the iPhone, with Settings open over the app,', () {
    const committed = ConversationSelectionResult.committed();
    const canceled = ConversationSelectionResult.canceled();
    final failed = ConversationSelectionResult.failed(
      StateError('gone'),
      StackTrace.empty,
    );
    const nothing = Duration.zero;
    const hermes = Duration(seconds: 6);

    late _Switches connections;

    /// The app under an open Settings: what happens to it, in order. iOS
    /// answers a request to close it after [answers], and says that it has
    /// gone after [gone].
    Future<(AppNotificationTapNavigator, List<String>)> underSettings(
      WidgetTester tester, {
      ConversationSelectionResult answer = committed,
      Future<void> Function()? answers,
      Future<void>? gone,
    }) async {
      final order = <String>[];
      final bridge = NativeSheetBridge.instance;
      final messenger = tester.binding.defaultBinaryMessenger;
      final dismissal = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.conduit.NativeSheetHostApi.dismiss',
        NativeSheetHostApi.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler<Object?>(dismissal, (_) async {
        order.add('asked to close');
        await answers?.call();
        unawaited(
          Future(() async {
            await gone;
            if (!bridge.settingsSheetOpen) return;
            order.add('closed');
            bridge.onDismissed();
          }),
        );
        return <Object?>[true];
      });
      bridge
        ..debugIsIOSOverride = true
        ..debugSettingsSheetOpen = true;
      addTearDown(() {
        bridge
          ..debugIsIOSOverride = null
          ..debugSettingsSheetOpen = false;
        messenger.setMockDecodedMessageHandler<Object?>(dismissal, null);
      });
      final container = ProviderContainer(
        overrides: [
          conversationSelectionProvider.overrideWith(
            () => _RecordingSelection(answer, []),
          ),
          activeConversationProvider.overrideWith(() => OpenChatStub(null)),
          hermesApiServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(() => connections = _Switches()),
          hermesActiveConnectionIdProvider.overrideWithValue('conn-home'),
          hermesEnabledProvider.overrideWithValue(true),
        ],
      );
      addTearDown(container.dispose);
      GoRoute at(String path, [String? name]) => GoRoute(
        path: path,
        name: name,
        builder: (_, state) => app.Scaffold(body: Text('at ${state.uri.path}')),
      );
      final router = GoRouter(
        navigatorKey: NavigationService.navigatorKey,
        initialLocation: '/start',
        routes: [
          at('/start'),
          at(Routes.chat),
          at(Routes.channel),
          at(Routes.authentication),
          at('/task/:id', RouteNames.scheduledTaskDetail),
          at('/calendar', RouteNames.calendar),
          at('/jobs', RouteNames.hermesJobs),
        ],
      );
      addTearDown(router.dispose);
      router.routerDelegate.addListener(() => order.add('shown'));
      attachRouterForTest(router);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: app.MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      order.clear();
      return (container.read(_navigatorProvider), order);
    }

    for (final (what, answer, waits, open, page, says)
        in <
          (
            String,
            ConversationSelectionResult,
            Duration,
            FutureOr<Object?> Function(AppNotificationTapNavigator),
            String?,
            String Function(AppLocalizations)?,
          )
        >[
          (
            'a chat',
            committed,
            nothing,
            (n) => n.openOpenWebUiChat('c1'),
            Routes.chat,
            null,
          ),
          (
            'a chat kept on the device',
            committed,
            nothing,
            (n) => n.openDirectConversation('c1', title: 'Plan'),
            Routes.chat,
            null,
          ),
          (
            'a LibreChat chat',
            committed,
            nothing,
            (n) => n.openLibreChatConversation('c1', title: 'Plan'),
            Routes.chat,
            null,
          ),
          (
            'a channel',
            committed,
            nothing,
            (n) => n.openChannel('ch1'),
            '/channel/ch1',
            null,
          ),
          (
            'a scheduled task',
            committed,
            nothing,
            (n) => n.openOpenWebUiScheduledTask('t1', accountId: 'a'),
            '/task/t1',
            null,
          ),
          (
            'a calendar event',
            committed,
            nothing,
            (n) => n.openCalendarEvent('e1', startAtNs: 1, accountId: 'a'),
            '/calendar',
            null,
          ),
          (
            "Hermes's scheduled tasks",
            committed,
            nothing,
            (n) => n.openHermesJobs(),
            '/jobs',
            null,
          ),
          (
            'a sign-in',
            committed,
            nothing,
            (n) => n.openSignIn(),
            Routes.authentication,
            null,
          ),
          (
            'a chat that is gone',
            failed,
            nothing,
            (n) => n.openDirectConversation('c1', title: 'Plan'),
            null,
            (l) => l.notificationDeviceChatGone,
          ),
          (
            'a chat that does not load',
            failed,
            nothing,
            (n) => n.openOpenWebUiChat('c1'),
            null,
            (l) => l.errorMessage,
          ),
          (
            'a temporary chat that is gone',
            committed,
            nothing,
            (n) => n.showChatGone(ChatGone.temporary),
            null,
            (l) => l.notificationTemporaryChatGone,
          ),
          (
            'an account that was removed',
            committed,
            nothing,
            (n) => n.showTargetUnavailable(),
            null,
            (l) => l.notificationTargetUnavailable,
          ),
          (
            'a question before the switch',
            committed,
            nothing,
            (n) {
              unawaited(n.confirmSwitchStopsReply());
              return null;
            },
            null,
            (l) => l.accountsSwitchStopsReply,
          ),
          (
            'a Hermes chat whose connection does not come up',
            committed,
            hermes,
            (n) {
              unawaited(
                n.openHermesSession(
                  's-1',
                  connectionId: 'conn-home',
                  title: 'Plan',
                ),
              );
              return null;
            },
            null,
            (l) => l.errorMessage,
          ),
          (
            'nothing, another chat having been chosen,',
            canceled,
            nothing,
            (n) => n.openOpenWebUiChat('c1'),
            null,
            null,
          ),
        ]) {
      final shows = page != null || says != null;
      testWidgets(
        '$what ${shows ? 'shows, and that closes' : 'leaves it open'}',
        (tester) async {
          final (navigator, order) = await underSettings(
            tester,
            answer: answer,
          );
          await open(navigator);
          if (waits > Duration.zero) {
            check(order).isEmpty();
            await tester.pump(waits);
          }
          for (var frame = 0; frame < 5; frame++) {
            await tester.pump(const Duration(milliseconds: 100));
          }

          final l10n = AppLocalizations.of(
            NavigationService.navigatorKey.currentContext!,
          )!;
          check(order.contains('asked to close')).equals(shows);
          check(NativeSheetBridge.instance.settingsSheetOpen).equals(!shows);
          if (page != null) {
            // Nothing newer can come between the tap and its page.
            check(order.first).equals('shown');
            check(find.text('at $page').evaluate()).isNotEmpty();
          }
          if (says != null) {
            check(find.text(says(l10n)).evaluate()).isNotEmpty();
          }
        },
      );
    }

    // Closing takes a moment, and one request longer than the next.
    Future<void> Function() slowFirst(Completer<void> first) {
      var asked = 0;
      return () => asked++ == 0 ? first.future : Future.value();
    }

    for (final (what, open)
        in <(String, void Function(AppNotificationTapNavigator))>[
          ('chat', (n) => unawaited(n.openOpenWebUiChat('c1'))),
          ('task', (n) => n.openOpenWebUiScheduledTask('t1', accountId: 'a')),
          ('list of Hermes tasks', (n) => n.openHermesJobs()),
          ('sign-in', (n) => n.openSignIn()),
        ]) {
      testWidgets('a $what tapped before a channel does not come over it', (
        tester,
      ) async {
        final first = Completer<void>();
        final (navigator, _) = await underSettings(
          tester,
          answers: slowFirst(first),
        );
        open(navigator);
        await tester.pump();
        navigator.openChannel('ch1');
        await tester.pump();
        first.complete();
        await tester.pumpAndSettle();
        check(find.text('at /channel/ch1').evaluate()).isNotEmpty();
      });
    }

    testWidgets('a Hermes connection is switched to before a later pick', (
      tester,
    ) async {
      final first = Completer<void>();
      final (navigator, _) = await underSettings(
        tester,
        answers: slowFirst(first),
      );
      final used = navigator.useHermesConnection('conn-work');
      await tester.pump();
      await connections.setActiveConnection('conn-lab');
      first.complete();
      await tester.pump();
      check(await used).isTrue();
      check(connections.switches).deepEquals(['conn-work', 'conn-lab']);
    });

    testWidgets('the question before a switch waits until that has gone', (
      tester,
    ) async {
      final gone = Completer<void>();
      final (navigator, _) = await underSettings(
        tester,
        gone: gone.future,
      );
      unawaited(navigator.confirmSwitchStopsReply());
      await tester.pump(const Duration(milliseconds: 100));
      check(find.byType(app.Dialog).evaluate()).isEmpty();
      gone.complete();
      await tester.pumpAndSettle();
      check(find.byType(app.Dialog).evaluate()).isNotEmpty();
    });
  });

  group('openHermesSession', () {
    late Completer<List<HermesSessionSummary>> sessions;
    late ProviderContainer container;

    Future<void> mount(WidgetTester tester) async {
      sessions = Completer<List<HermesSessionSummary>>();
      container = ProviderContainer(
        overrides: [
          hermesActiveConnectionIdProvider.overrideWith(
            (ref) => ref.watch(_activeHermesProvider),
          ),
          hermesApiServiceProvider.overrideWith(
            (ref) => _HermesService(ref.watch(_activeHermesProvider)),
          ),
          hermesSessionsProvider.overrideWith(
            () => _PendingSessions(sessions.future),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            navigatorKey: NavigationService.navigatorKey,
            home: const SizedBox(),
          ),
        ),
      );
    }

    /// Whether opening the session started (it bumps the navigation epoch
    /// before anything else).
    bool started() => container.read(hermesSessionNavigationEpochProvider) > 0;

    testWidgets('opens on the connection it was tapped for', (tester) async {
      await mount(tester);
      final opening = container
          .read(_navigatorProvider)
          .openHermesSession('s-1', connectionId: 'conn-home', title: 'Plan')
          // Opening reads providers this test leaves real; it only has to
          // start.
          .catchError((Object _) {});
      await tester.pump();
      sessions.complete(const []);
      await tester.pump();
      await opening;

      check(started()).isTrue();
    });

    testWidgets('does not open on a connection switched to meanwhile', (
      tester,
    ) async {
      await mount(tester);
      final opening = container
          .read(_navigatorProvider)
          .openHermesSession('s-1', connectionId: 'conn-home', title: 'Plan');
      await tester.pump();
      // Another tap, or the user, switches while the session list loads.
      container.read(_activeHermesProvider.notifier).use('conn-work');
      sessions.complete(const []);
      await tester.pump();
      await opening;

      check(started()).isFalse();
    });
  });

  // The root navigator, whose context a tap opens with, is above the sidebar:
  // the tap itself has to close it.
  for (final opens in [true, false]) {
    testWidgets(
      'a Hermes session that ${opens ? 'opens closes' : 'does not '
                'open leaves'} the sidebar',
      (tester) async {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            hermesActiveConnectionIdProvider.overrideWithValue('conn-home'),
            hermesApiServiceProvider.overrideWithValue(_Transcripts(opens)),
            hermesSessionsProvider.overrideWith(
              () => _PendingSessions(Future.value(const [])),
            ),
          ],
        );
        addTearDown(container.dispose);
        final router = GoRouter(
          navigatorKey: NavigationService.navigatorKey,
          initialLocation: Routes.profile,
          routes: [
            for (final path in [Routes.chat, Routes.profile])
              GoRoute(
                path: path,
                builder: (_, _) => Scaffold(body: Text(path)),
              ),
          ],
        );
        addTearDown(router.dispose);
        attachRouterForTest(router);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );

        await container
            .read(_navigatorProvider)
            .openHermesSession('s-1', connectionId: 'conn-home', title: 'Plan');
        await tester.pumpAndSettle();

        check(find.text(Routes.chat).evaluate().isNotEmpty).equals(opens);
        check(container.read(sidebarOverlayDismissRequestProvider))
            .equals(opens ? 1 : 0);
      },
    );
  }
}

/// A connection whose sessions can be read, or not.
class _Transcripts extends HermesApiService {
  _Transcripts(this.readable)
    : super(
        config: const HermesConfig(
          enabled: true,
          connectionId: 'conn-home',
          baseUrl: 'https://hermes.example',
          apiKey: 'test-key',
        ),
      );

  final bool readable;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String sessionId, {
    CancelToken? cancelToken,
  }) async => readable ? const [] : throw StateError('socket closed');
}
