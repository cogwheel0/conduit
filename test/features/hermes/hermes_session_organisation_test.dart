import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/hermes/services/hermes_dashboard_sign_in.dart';
import 'package:conduit/features/hermes/widgets/hermes_rooms_section.dart';
import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/features/hermes/widgets/hermes_sessions_tab.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveProgressIndicator;
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/on_screen_scope.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_set_aside_session_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/native_database.dart';

final _l10n = AppLocalizationsEn();

/// Where `_FlagsService` keeps its set-aside chats.
final _scope = hermesSetAsideScope(
  const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'synthetic-key',
    connectionId: 'conn-1',
  ),
);

/// An API server with a fixed session list that records flag edits.
class _FlagsService extends HermesApiService {
  _FlagsService({
    this.sessions = const [],
    Map<String, Map<String, dynamic>>? rows,
  }) : rows = rows ?? {},
       super(
         config: const HermesConfig(
           enabled: true,
           baseUrl: 'https://hermes.example',
           apiKey: 'synthetic-key',
           connectionId: 'conn-1',
         ),
       );

  List<Map<String, dynamic>> sessions;
  final Map<String, Map<String, dynamic>> rows;

  /// While set, no list can be read.
  bool gone = false;

  /// While set, a list waits for it.
  Completer<void>? answers;

  /// `id key=value ...` per edit, in the order the flags were given.
  final edits = <String>[];

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async {
    await answers?.future;
    return gone ? throw Exception('gone') : sessions;
  }

  @override
  Future<Map<String, dynamic>> getCapabilities() async => const {};

  @override
  Future<List<Map<String, dynamic>>> listJobs() async => const [];

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => rows[id];

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    final flags = {'pinned': ?pinned, 'archived': ?archived, 'hidden': ?hidden};
    edits.add(
      [id, for (final flag in flags.entries) '${flag.key}=${flag.value}']
          .join(' '),
    );
    final row = rows[id];
    if (row != null) {
      rows[id] = {
        ...row,
        'pinned': ?pinned,
        'archived': ?archived,
        'hidden': ?hidden,
      };
    }
  }
}

/// A gateway with one chat, whose flags are changed once [answer] says so.
final class _Holds extends _FlagsService {
  _Holds(this.answer)
    : super(
        sessions: const [
          {'id': 'chat-1', 'title': 'Tide tables'},
        ],
      );

  final Future<void> answer;
  final deleted = <String>[];

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) {
    deleted.add(id);
    return answer;
  }

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) => answer;
}

/// A dashboard page on which the person signs in: [error] is over.
final class _SignsIn extends HermesDashboardSignIn {
  Object? error = HermesDashboardSignInExpired(401, signedOut: true);

  /// While set, the chats wait for it.
  Completer<void>? answers;

  @override
  Future<HermesDashboardSignInOutcome> signIn(HermesConfig config) async {
    error = null;
    return HermesDashboardSignInOutcome.signedIn;
  }
}

/// The chats of a gateway whose dashboard is signed in to at [dashboard].
final class _BehindSignIn extends HermesSessionsController {
  _BehindSignIn(this.dashboard);

  final _SignsIn dashboard;

  @override
  Future<List<HermesSessionSummary>> build() async {
    await dashboard.answers?.future;
    if (dashboard.error case final error?) throw error;
    return hermesReadFrom(ref.watch(hermesApiServiceProvider)!, const [
      HermesSessionSummary(id: 'chat-1', title: 'Tide tables'),
    ]);
  }
}

/// A gateway with chats by title, each with news or not, or no read state.
final class _ReadStateService extends _FlagsService {
  _ReadStateService(this.unread, {this.refuses});

  final Map<String, bool?> unread;
  final String? refuses;

  /// While set, a mark waits for it.
  Completer<void>? hold;

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => [
    for (final MapEntry(key: title, value: news) in unread.entries)
      {'id': title.replaceAll(' ', '-'), 'title': title, 'unread': ?news},
  ];

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    await hold?.future;
    final title = id.replaceAll('-', ' ');
    if (title == refuses) throw StateError('synthetic refusal');
    this.unread[title] = unread;
  }
}

Widget _host(ProviderContainer container, Widget child) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        home: Scaffold(body: child),
      ),
    );

ProviderContainer _container(
  _FlagsService service, {
  String Function()? connection,
}) {
  final container = ProviderContainer(
    overrides: [
      hermesApiServiceProvider.overrideWithValue(service),
      if (connection != null)
        hermesActiveConnectionIdProvider.overrideWith((ref) => connection()),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// A connection with one archived chat, whose list cannot be read while
/// [fails].
Future<ProviderContainer> _withArchived(bool Function() fails) async {
  final service = _FlagsService(
    rows: {
      'old': {'id': 'old', 'title': 'Synthetic archived', 'archived': true},
    },
  );
  await HermesSetAsideSessionStore.remember(
    HermesSetAsideSession(
      scope: _scope,
      sessionId: 'old',
      title: 'Synthetic archived',
      kind: HermesSetAsideKind.archived,
      archived: false,
      source: null,
    ),
  );
  final container = ProviderContainer(
    overrides: [
      hermesApiServiceProvider.overrideWithValue(service),
      hermesArchivedSessionsProvider.overrideWith(
        (ref) => fails()
            ? throw StateError('synthetic outage')
            : hermesArchivedSessionsListedBy(service),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// The connection in use, switched by a test.
final class _InUse extends Notifier<_FlagsService> {
  _InUse(this.first);

  final _FlagsService first;

  @override
  _FlagsService build() => first;

  void use(_FlagsService service) => state = service;
}

ConduitContextMenu _menu(WidgetTester tester, String title) =>
    tester.widget<ConduitContextMenu>(
      find
          .ancestor(
            of: find.text(title),
            matching: find.byType(ConduitContextMenu),
          )
          .first,
    );

List<String> _menuLabels(WidgetTester tester, String title) => [
  for (final action in _menu(tester, title).actions) action.label,
];

Future<void> _select(WidgetTester tester, String title, String label) async {
  await _menu(
    tester,
    title,
  ).actions.singleWhere((action) => action.label == label).onSelected();
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  testWidgets('a chat with news has its dot, and Mark All as Read takes them '
      'away but for one the gateway will not mark', (tester) async {
    final service = _ReadStateService({
      'Tide tables': true,
      'Rope log': true,
      'Harbour plan': false,
    }, refuses: 'Rope log');
    final container = _container(service);
    await tester.pumpWidget(_host(container, const HermesSessionsTab()));
    await tester.pumpAndSettle();
    List<String> dots() => [
      for (final tile in tester.widgetList<ConversationTile>(
        find.byType(ConversationTile),
      ))
        if (tile.unread) tile.title,
    ]..sort();
    expect(dots(), ['Rope log', 'Tide tables']);

    await tester.tap(
      find.byKey(const ValueKey<String>('hermes-sessions-menu')),
    );
    await tester.pumpAndSettle();
    service.hold = Completer<void>();
    await tester.tap(find.text(_l10n.markAllAsRead));
    await tester.pump(const Duration(milliseconds: 400));
    expect(dots(), isEmpty);
    service.hold!.complete();
    await tester.pumpAndSettle();
    expect(dots(), ['Rope log']);
    expect(find.text(_l10n.hermesMarkAllReadPartly(1)), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 10));
  });

  for (final chats in [false, true]) {
    testWidgets(
      'Mark All as Read stands beside the ${chats ? 'chats' : 'rooms '
                'where there is no chat'}, once',
      (tester) async {
        const seen = 'desktop_hermes_room_seen_v1';
        PreferencesStore.debugOverride(
          InMemoryKeyValueStore({seen: '{"news":4}'}),
        );
        final service = _ReadStateService({if (chats) 'Tide tables': false});
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(service),
            hermesRoomCapabilitiesProvider.overrideWith(
              (ref) async => const HermesRoomCapabilities(),
            ),
            hermesRoomsProvider.overrideWith(
              (ref) async => const [
                HermesRoom(id: 'news', name: 'Harbour watch', latestSeq: 5),
              ],
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(_host(container, const HermesSessionsTab()));
        await tester.pumpAndSettle();
        final dot = find.byType(SidebarUnreadDot);
        expect(dot, findsOneWidget);
        final menu = find.byKey(const ValueKey<String>('hermes-sessions-menu'));
        expect(menu, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(HermesRoomsSection),
            matching: menu,
            skipOffstage: false,
          ),
          chats ? findsNothing : findsOneWidget,
        );

        await tester.tap(menu);
        await tester.pumpAndSettle();
        await tester.tap(find.text(_l10n.markAllAsRead));
        await tester.pumpAndSettle();
        expect(dot, findsNothing);
        expect(PreferencesStore.getString(seen), '{"news":5}');
        await tester.pumpAndSettle(const Duration(seconds: 10));
      },
    );
  }

  testWidgets('a gateway that keeps no read state offers no Mark All as Read', (
    tester,
  ) async {
    final container = _container(_ReadStateService({'Tide tables': null}));
    await tester.pumpWidget(_host(container, const HermesSessionsTab()));
    await tester.pumpAndSettle();
    expect(find.text('Tide tables'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('hermes-sessions-menu')),
      findsNothing,
    );
  });

  group('conversations that could not be read', () {
    final failed = find.text(_l10n.hermesConversationsLoadError);
    final row = find.text('Tide tables');
    final retry = find.text(_l10n.retry);
    _FlagsService away([List<Map<String, dynamic>>? sessions]) => _FlagsService(
      sessions:
          sessions ??
          [
            {'id': 'chat-1', 'title': 'Tide tables'},
          ],
    )..gone = true;
    Future<void> settle(WidgetTester tester) async {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('are read again by Retry, and as the drawer opens', (
      tester,
    ) async {
      final service = away();
      final container = _container(service);
      Widget drawer(bool open) => _host(
        container,
        OnScreenScope(onScreen: open, child: const HermesSessionsTab()),
      );
      await tester.pumpWidget(drawer(true));
      await settle(tester);
      expect(failed, findsOneWidget);
      service.gone = false;
      await tester.tap(retry);
      await settle(tester);
      expect(failed, findsNothing);
      expect(row, findsOneWidget);

      await tester.pumpWidget(drawer(false));
      service.gone = true;
      container.invalidate(hermesSessionsProvider);
      await settle(tester);
      service.gone = false;
      await tester.pump(const Duration(minutes: 1));
      expect(failed, findsOneWidget);
      await tester.pumpWidget(drawer(true));
      await settle(tester);
      expect(failed, findsNothing);
    });

    for (final kept in [false, true]) {
      testWidgets(
        kept
            ? 'say while they are read again that they are, and not the old '
                  'failure, with nothing moving'
            : 'load in place of the old failure while they are read again',
        (tester) async {
          final service = away()..gone = !kept;
          final container = _container(service);
          await tester.pumpWidget(_host(container, const HermesSessionsTab()));
          await settle(tester);
          if (kept) {
            service.gone = true;
            container.invalidate(hermesSessionsProvider);
            await settle(tester);
          }
          expect(failed, findsOneWidget);
          final top = kept ? tester.getTopLeft(row) : null;

          for (final fails in [true, false]) {
            final answers = service.answers = Completer<void>();
            await tester.tap(retry);
            await settle(tester);
            expect(failed.hitTestable(), findsNothing);
            expect(retry.hitTestable(), findsNothing);
            expect(
              kept
                  ? find.text(_l10n.connecting)
                  : find.byType(AdaptiveProgressIndicator),
              findsOneWidget,
            );
            if (kept) expect(tester.getTopLeft(row), top);

            service
              ..gone = fails
              ..answers = null;
            answers.complete();
            await settle(tester);
            expect(failed.hitTestable(), fails ? findsOneWidget : findsNothing);
            expect(find.text(_l10n.connecting), findsNothing);
          }
          expect(row, findsOneWidget);
        },
      );
    }

    testWidgets('say that the sign-in ended, and are read after the next', (
      tester,
    ) async {
      final service = HermesDesktopApiService(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
        ),
        rpc: HermesDesktopRpcClient(
          channelFactory: (_, _, {httpClient}) =>
              throw StateError('no socket in this test'),
        ),
      );
      addTearDown(service.close);
      final dashboard = _SignsIn();
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesActiveConnectionNameProvider.overrideWithValue('Gate pier'),
          hermesDashboardSignInProvider.overrideWithValue(dashboard),
          hermesSessionsProvider.overrideWith(() => _BehindSignIn(dashboard)),
          hermesBotsProvider.overrideWith((ref) async => const []),
          hermesArchivedSessionsProvider.overrideWith((ref) async => const []),
          hermesRoomCapabilitiesProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await settle(tester);
      final ended = find.text(_l10n.answerErrorSignedOut('Gate pier'));
      final again = find.text(_l10n.hermesGatewaySignInAgain);
      final connecting = find.text(_l10n.connecting);
      expect(failed, findsNothing);
      expect(retry, findsNothing);
      // First with no chats known, then with some: read by itself, it goes on saying
      // so, with its button. Signed in to, it is read because somebody asked.
      for (final known in [false, true]) {
        if (known) {
          dashboard.error = HermesDashboardSignInExpired(401, signedOut: true);
          container.invalidate(hermesSessionsProvider);
          await settle(tester);
          expect(row, findsOneWidget);
        }
        for (final asked in [false, true]) {
          final answers = dashboard.answers = Completer<void>();
          asked
              ? await tester.tap(again)
              : container.invalidate(hermesSessionsProvider);
          await settle(tester);
          expect(ended.hitTestable(), asked ? findsNothing : findsOne);
          expect(again.hitTestable(), asked ? findsNothing : findsOne);
          expect(connecting, asked && known ? findsOne : findsNothing);
          dashboard.answers = null;
          answers.complete();
          await settle(tester);
        }
        expect(ended, findsNothing);
        expect(row, findsOneWidget);
      }

      // A proxy in front of Hermes, or a refusal of this one request.
      dashboard.error = HermesDashboardSignInExpired(401);
      container.invalidate(hermesSessionsProvider);
      await settle(tester);
      expect(failed, findsOneWidget);
      expect(retry, findsOneWidget);
    });

    testWidgets('keep the rows of the connection in use', (tester) async {
      final service = away()..gone = false;
      final inUse = NotifierProvider<_InUse, _FlagsService>(
        () => _InUse(service),
      );
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await settle(tester);
      service.gone = true;
      container.invalidate(hermesSessionsProvider);
      await settle(tester);
      expect(failed, findsOneWidget);
      expect(row, findsOneWidget);

      container.read(inUse.notifier).use(away());
      await settle(tester);
      expect(failed, findsOneWidget);
      expect(row, findsNothing);
    });

    testWidgets('show no archived row of the last connection', (tester) async {
      final first = _FlagsService(
        rows: {
          'old': {'id': 'old', 'title': 'Old plans', 'archived': true},
        },
      );
      await HermesSetAsideSessionStore.remember(
        HermesSetAsideSession(
          scope: _scope,
          sessionId: 'old',
          title: 'Old plans',
          kind: HermesSetAsideKind.archived,
          archived: false,
          source: null,
        ),
      );
      final inUse = NotifierProvider<_InUse, _FlagsService>(() => _InUse(first));
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => ref.watch(inUse)),
          hermesArchivedSessionsProvider.overrideWith((ref) {
            final service = ref.watch(inUse);
            return identical(service, first)
                ? hermesArchivedSessionsListedBy(service)
                : throw StateError('synthetic outage');
          }),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await settle(tester);
      final section = find.byKey(
        const ValueKey<String>('hermes-archived-sessions'),
      );
      expect(section, findsOneWidget);

      container.read(inUse.notifier).use(away()..gone = false);
      await settle(tester);
      expect(row, findsOneWidget);
      expect(find.text(_l10n.hermesArchivedLoadError), findsOneWidget);
      expect(section, findsNothing);
    });

    testWidgets('lose the row that was archived meanwhile', (tester) async {
      final service = away([
        {'id': 'chat-1', 'title': 'Tide tables'},
        {'id': 'chat-2', 'title': 'Kite repairs', 'unread': true},
      ])..gone = false;
      final container = _container(service);
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await settle(tester);
      service.gone = true;
      container.invalidate(hermesSessionsProvider);
      await settle(tester);
      final chats = container.read(hermesSessionsProvider.notifier);
      HermesSessionSummary kept(String id) => hermesSessionRowsOf(
        service,
        container.read(hermesSessionsProvider),
      ).singleWhere((session) => session.id == id);

      await chats.setArchived(kept('chat-1'), true);
      await settle(tester);
      expect(row, findsNothing);
      expect(find.text('Kite repairs'), findsOneWidget);
      expect(failed, findsOneWidget);

      await chats.setUnread(kept('chat-2'), false);
      await settle(tester);
      expect(kept('chat-2').unread, isFalse);
      expect(failed, findsOneWidget);
    });

    testWidgets('leave the archived ones on screen', (tester) async {
      final service = away([]);
      final container = ProviderContainer(
        overrides: [hermesApiServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);
      await HermesSetAsideSessionStore.remember(
        HermesSetAsideSession(
          scope: _scope,
          sessionId: 'old',
          title: 'Synthetic archived',
          kind: HermesSetAsideKind.archived,
          archived: false,
          source: null,
        ),
      );
      service.rows['old'] = {
        'id': 'old',
        'title': 'Synthetic archived',
        'archived': true,
      };
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await settle(tester);
      expect(failed, findsOneWidget);
      expect(retry, findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('hermes-archived-sessions')),
        findsOneWidget,
      );
    });
  });

  testWidgets('a session tile pins, archives and hides its chat', (
    tester,
  ) async {
    final service = _FlagsService();
    final container = _container(service);
    await tester.pumpWidget(
      _host(
        container,
        const Column(
          children: [
            HermesSessionTile(
              session: HermesSessionSummary(id: 'one', title: 'Synthetic one'),
            ),
            HermesSessionTile(
              session: HermesSessionSummary(
                id: 'two',
                title: 'Synthetic two',
                pinned: true,
              ),
            ),
            HermesSessionTile(
              session: HermesSessionSummary(
                id: 'three',
                title: 'Synthetic three',
                archived: true,
              ),
            ),
          ],
        ),
      ),
    );

    check(_menuLabels(tester, 'Synthetic one')).containsEqualInOrder([
      _l10n.pin,
      _l10n.archive,
      _l10n.hermesSessionHide,
    ]);
    check(_menuLabels(tester, 'Synthetic two')).contains(_l10n.unpin);
    final archived = _menuLabels(tester, 'Synthetic three');
    check(archived).contains(_l10n.unarchive);
    check(archived).not((it) => it.contains(_l10n.pin));

    await _select(tester, 'Synthetic one', _l10n.pin);
    await _select(tester, 'Synthetic two', _l10n.archive);
    await _select(tester, 'Synthetic one', _l10n.hermesSessionHide);

    check(service.edits).deepEquals([
      'one pinned=true',
      // Archiving unpins: Hermes keeps listing a pinned chat.
      'two pinned=false archived=true',
      'one hidden=true',
    ]);
    expect(find.text(_l10n.hermesSessionHiddenNotice), findsOneWidget);
    check(
      HermesSetAsideSessionStore.forScope(_scope).map((r) => r.sessionId),
    ).deepEquals(['two', 'one']);
  });

  testWidgets('a chat archived leaves the list at once; refused, it is back, and '
      'the page says so', (tester) async {
    final answer = Completer<void>();
    final container = _container(_Holds(answer.future));
    await tester.pumpWidget(_host(container, const HermesSessionsTab()));
    await tester.pumpAndSettle();
    final action = _menu(
      tester,
      'Tide tables',
    ).actions.singleWhere((action) => action.label == _l10n.archive);
    unawaited(Future<void>.value(action.onSelected()));
    await tester.pumpAndSettle();
    expect(find.text('Tide tables'), findsNothing);
    expect(find.text(_l10n.archived), findsOneWidget);

    answer.completeError(StateError('synthetic refusal'));
    await tester.pumpAndSettle();
    expect(find.text('Tide tables'), findsOneWidget);
    expect(find.text(_l10n.archived), findsNothing);
    expect(find.text(_l10n.hermesSessionUpdateFailed), findsOneWidget);
  });

  for (final refused in [false, true]) {
    testWidgets('a chat deleted from its row, which is gone at once, is deleted '
        'by a slow agent${refused ? ', which refuses' : ''}', (tester) async {
      final database = AppDatabase(NativeDatabase.memory());
      final answer = Completer<void>();
      final service = _Holds(answer.future);
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          directLocalDatabaseProvider.overrideWithValue(database),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_host(container, const HermesSessionsTab()));
      await tester.pumpAndSettle();
      final chat = markNativeHermesConversation(
        Conversation(
          id: 'local:hermes_chat-1',
          title: 'Tide tables',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
          metadata: const {'hermesSessionId': 'chat-1'},
        ),
      );
      final open = container.read(activeConversationProvider.notifier)
        ..set(chat);
      await tester.pumpAndSettle();

      final action = _menu(
        tester,
        'Tide tables',
      ).actions.singleWhere((action) => action.label == _l10n.delete);
      unawaited(Future<void>.value(action.onSelected()));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_l10n.delete).last);
      await tester.pumpAndSettle();
      expect(find.text('Tide tables'), findsNothing);
      expect(service.deleted, ['chat-1']);
      expect(container.read(activeConversationProvider), isNull);

      // Opened once more before the agent answers.
      open.set(chat);
      refused
          ? answer.completeError(StateError('synthetic refusal'))
          : answer.complete();
      if (!refused) service.sessions = const [];
      await pumpDatabaseOperation(tester, () async {});
      await tester.pumpAndSettle();
      expect(
        find.text(_l10n.hermesSessionDeleteFailed),
        refused ? findsOneWidget : findsNothing,
      );
      expect(
        find.text('Tide tables'),
        refused ? findsOneWidget : findsNothing,
      );
      expect(
        container.read(activeConversationProvider),
        refused ? isNotNull : isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpDatabaseOperation(tester, database.close);
    });
  }

  testWidgets('the search field searches the chats; without a chat search on '
      'the connection, titles are matched and the tab says so', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final service = _FlagsService(
      sessions: [
        {'id': 'ferry', 'title': 'Synthetic ferry times', 'last_active': 2},
        {'id': 'garden', 'title': 'Synthetic garden plan', 'last_active': 1},
      ],
    );
    final container = _container(service);
    final search = TextEditingController();
    addTearDown(search.dispose);
    await tester.pumpWidget(
      _host(
        container,
        HermesSessionsTab(
          showBottomNavigationBar: false,
          searchController: search,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final notice = find.text(_l10n.hermesSearchTitlesOnlyNoServerSearch);

    search.text = 'FERRY';
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Synthetic ferry times'), findsOneWidget);
    expect(find.text('Synthetic garden plan'), findsNothing);
    expect(notice, findsOneWidget);

    search.text = 'tide';
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text(_l10n.noResults), findsOneWidget);
    expect(notice, findsOneWidget);

    search.clear();
    await tester.pump();
    expect(find.text('Synthetic garden plan'), findsOneWidget);
    expect(notice, findsNothing);

    // A field handed over while the last one's typing waits: the new
    // field's words are searched, not the old one's.
    search.text = 'ferry';
    await tester.pump(const Duration(milliseconds: 100));
    final other = TextEditingController(text: 'garden');
    addTearDown(other.dispose);
    await tester.pumpWidget(
      _host(
        container,
        HermesSessionsTab(showBottomNavigationBar: false, searchController: other),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('Synthetic garden plan'), findsOneWidget);
    expect(find.text('Synthetic ferry times'), findsNothing);
  });

  testWidgets('the sessions tab lists pinned chats first and archived ones '
      'under a row that expands in place', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final service = _FlagsService(
      sessions: [
        {'id': 'recent', 'title': 'Synthetic recent', 'last_active': 300},
        {
          'id': 'pinned',
          'title': 'Synthetic pinned',
          'pinned': true,
          'last_active': 100,
        },
      ],
      rows: {
        'old': {'id': 'old', 'title': 'Synthetic archived', 'archived': true},
      },
    );
    await HermesSetAsideSessionStore.remember(
      HermesSetAsideSession(
        scope: _scope,
        sessionId: 'old',
        title: 'Synthetic archived',
        kind: HermesSetAsideKind.archived,
      ),
    );
    final container = _container(service);
    await tester.pumpWidget(
      _host(
        container,
        const HermesSessionsTab(showBottomNavigationBar: false),
      ),
    );
    await tester.pumpAndSettle();

    final pinnedHeader = tester.getTopLeft(find.text(_l10n.pinned));
    final pinnedTile = tester.getTopLeft(find.text('Synthetic pinned'));
    final recentHeader = tester.getTopLeft(
      find.text(_l10n.hermesConversationsTitle),
    );
    final recentTile = tester.getTopLeft(find.text('Synthetic recent'));
    check(pinnedHeader.dy).isLessThan(pinnedTile.dy);
    check(pinnedTile.dy).isLessThan(recentHeader.dy);
    check(recentHeader.dy).isLessThan(recentTile.dy);

    final archivedRow = find.byKey(
      const ValueKey<String>('hermes-archived-sessions'),
    );
    expect(archivedRow, findsOneWidget);
    expect(find.text('Synthetic archived'), findsNothing);

    await tester.tap(archivedRow);
    await tester.pumpAndSettle();
    expect(find.text('Synthetic archived'), findsOneWidget);
    check(
      tester.getTopLeft(find.text('Synthetic archived')).dy,
    ).isGreaterThan(tester.getTopLeft(archivedRow).dy);
  });

  testWidgets('scheduled runs leave the list when switched off; a pinned '
      'one stays', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final service = _FlagsService(
      sessions: [
        {
          'id': 'chat',
          'title': 'Synthetic chat',
          'source': 'api_server',
          'last_active': 300,
        },
        {
          'id': 'run',
          'title': 'Synthetic nightly digest',
          'source': 'cron',
          'last_active': 200,
        },
        {
          'id': 'kept-run',
          'title': 'Synthetic pinned digest',
          'source': 'cron',
          'pinned': true,
          'last_active': 100,
        },
      ],
      rows: {
        'old-run': {
          'id': 'old-run',
          'title': 'Synthetic archived digest',
          'source': 'cron',
          'archived': true,
        },
      },
    );
    await HermesSetAsideSessionStore.remember(
      HermesSetAsideSession(
        scope: _scope,
        sessionId: 'old-run',
        title: 'Synthetic archived digest',
        kind: HermesSetAsideKind.archived,
      ),
    );
    final container = _container(service);
    await tester.pumpWidget(
      _host(
        container,
        const HermesSessionsTab(showBottomNavigationBar: false),
      ),
    );
    await tester.pumpAndSettle();

    // On by default: nothing changes for anyone who has not chosen.
    expect(find.text('Synthetic chat'), findsOneWidget);
    expect(find.text('Synthetic nightly digest'), findsOneWidget);
    expect(find.text('Synthetic pinned digest'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('hermes-archived-sessions')),
      findsOneWidget,
    );

    await container
        .read(appSettingsProvider.notifier)
        .setHermesShowScheduledSessions(false);
    await tester.pumpAndSettle();

    expect(find.text('Synthetic chat'), findsOneWidget);
    expect(find.text('Synthetic nightly digest'), findsNothing);
    expect(find.text('Synthetic pinned digest'), findsOneWidget);
    // The only archived chat was a run: no archived row is left.
    expect(
      find.byKey(const ValueKey<String>('hermes-archived-sessions')),
      findsNothing,
    );
    // This server listed the runs anyway, so the list says how many it
    // leaves out, and Show lists them again.
    final hiddenRow = find.byKey(
      const ValueKey<String>('hermes-hidden-scheduled-runs'),
    );
    expect(
      find.descendant(
        of: hiddenRow,
        matching: find.text(_l10n.hermesScheduledRunsHidden(2)),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(
        of: hiddenRow,
        matching: find.text(_l10n.hermesShowScheduledRunsAction),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      container.read(appSettingsProvider).hermesShowScheduledSessions,
      isTrue,
    );
    expect(find.text('Synthetic nightly digest'), findsOneWidget);
    expect(hiddenRow, findsNothing);
  });

  testWidgets('a list of nothing but runs says they are hidden rather than '
      'that there are no chats', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final service = _FlagsService(
      sessions: [
        for (var i = 0; i < 3; i++)
          {
            'id': 'run-$i',
            'title': 'Synthetic digest $i',
            'source': 'cron',
            'last_active': 300 - i,
          },
      ],
    );
    final container = _container(service);
    await container
        .read(appSettingsProvider.notifier)
        .setHermesShowScheduledSessions(false);
    await tester.pumpWidget(
      _host(
        container,
        const HermesSessionsTab(showBottomNavigationBar: false),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Synthetic digest 0'), findsNothing);
    expect(find.text(_l10n.hermesNoConversationsMessage), findsNothing);
    expect(find.text(_l10n.hermesScheduledRunsHidden(3)), findsOneWidget);
  });

  for (final switched in [false, true])
    testWidgets(switched
        ? 'a hidden chat is not shown again on a connection that came into use '
              'since the list was read'
        : 'hidden chats are listed in Settings and can be unhidden', (
      tester,
    ) async {
    final service = _FlagsService(
      rows: {
        'secret': {
          'id': 'secret',
          'title': 'Synthetic hidden',
          'hidden': true,
        },
      },
    );
    await HermesSetAsideSessionStore.remember(
      HermesSetAsideSession(
        scope: _scope,
        sessionId: 'secret',
        title: 'Synthetic hidden',
        kind: HermesSetAsideKind.hidden,
      ),
    );
    var connection = 'harbour';
    final container = _container(service, connection: () => connection);
    final pages = container
        .read(settingsPageModulesProvider)
        .whereType<HermesSettingsPages>()
        .single;
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: hermesHiddenChatsPageId, title: ''),
    ]);
    Future<void> settle(Future<Object?> work) async {
      var done = false;
      unawaited(work.whenComplete(() => done = true));
      while (!done) {
        await tester.pump(const Duration(milliseconds: 10));
      }
    }

    List<String> titles() => [
      for (final section
          in container
              .read(settingsPagesProvider)[hermesHiddenChatsPageId]!
              .sections)
        for (final row in section.items) row.title,
    ];

    await settle(pages.hydrate(hermesHiddenChatsPageId, _l10n));
    check(titles()).contains('Synthetic hidden');
    if (switched) {
      connection = 'orchard';
      container.invalidate(hermesActiveConnectionIdProvider);
    }

    await settle(
      pages.handleChange(
        hermesHiddenChatRowId('unhide', 'secret'),
        true,
        _l10n,
      ),
    );

    if (switched) {
      check(service.edits).isEmpty();
      check(titles())
        ..contains('Synthetic hidden')
        ..contains(_l10n.hermesSessionUpdateFailed);
      return;
    }
    check(service.edits).deepEquals(['secret hidden=false']);
    check(titles()).not((it) => it.contains('Synthetic hidden'));
    // The last one shown again, the page says none are hidden.
    check(titles()).contains(_l10n.hermesHiddenChatsEmpty);
    check(HermesSetAsideSessionStore.forScope(_scope)).isEmpty();
  });

  testWidgets('an archived list that fails says so and retries', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var fail = true;
    final container = await _withArchived(() => fail);
    await tester.pumpWidget(
      _host(
        container,
        const HermesSessionsTab(showBottomNavigationBar: false),
      ),
    );
    await tester.pumpAndSettle();

    // Every chat is archived: the failure is not read as having none.
    expect(find.text(_l10n.hermesNoConversationsMessage), findsNothing);
    expect(find.text(_l10n.hermesArchivedLoadError), findsOneWidget);

    fail = false;
    await tester.tap(find.text(_l10n.retry));
    await tester.pumpAndSettle();
    expect(find.text(_l10n.hermesArchivedLoadError), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('hermes-archived-sessions')),
      findsOneWidget,
    );
  });

  testWidgets('a refresh that fails keeps the archived chats it listed', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var fail = false;
    final container = await _withArchived(() => fail);
    await tester.pumpWidget(
      _host(
        container,
        const HermesSessionsTab(showBottomNavigationBar: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('hermes-archived-sessions')),
      findsOneWidget,
    );

    fail = true;
    container.invalidate(hermesArchivedSessionsProvider);
    await tester.pumpAndSettle();

    // The chats it listed stay, and the failure is said, with a retry.
    expect(find.text(_l10n.hermesNoConversationsMessage), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('hermes-archived-sessions')),
      findsOneWidget,
    );
    expect(find.text(_l10n.hermesArchivedLoadError), findsOneWidget);
  });
}
