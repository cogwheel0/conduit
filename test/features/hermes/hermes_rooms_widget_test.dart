import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit/features/hermes/views/hermes_room_page.dart';
import 'package:conduit/features/hermes/widgets/hermes_room_timeline.dart';
import 'package:conduit/features/hermes/widgets/hermes_rooms_section.dart';
import 'package:conduit/features/hermes/widgets/hermes_sessions_tab.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/on_screen_scope.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/timeline_day_headers.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_lists_return.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_names.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_sends.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/utils/recency_sections.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _bots = [
  HermesBot(name: 'research', title: 'Research'),
  HermesBot(name: 'scout', title: 'Scout'),
];

final _room = HermesRoom.fromJson({
  'room_id': 'standup',
  'name': 'Daily standup',
  'members': [
    {
      'member_id': 'research',
      'profile': 'research',
      'handle': 'research',
      'display_name': 'Research',
    },
    {
      'member_id': 'scout',
      'profile': 'scout',
      'handle': 'scout',
      'display_name': 'Scout',
    },
  ],
  'updated_at': 1767229200.0,
})!;

HermesRoomEvent _event(
  int seq,
  String kind,
  Map<String, Object?> payload, {
  Map<String, Object?>? actor,
  String? id,
  DateTime? at,
}) => HermesRoomEvent.fromJson({
  'seq': seq,
  'kind': kind,
  'event_id': id ?? 'e$seq',
  'actor': ?actor,
  'payload': payload,
  if (at != null) 'created_at': at.millisecondsSinceEpoch / 1000,
})!;

final class _StatusAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'auth_required': false, 'gateway_running': true}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

final class _MockWebSocketChannel extends Mock implements WebSocketChannel {}

final class _MockWebSocketSink extends Mock implements WebSocketSink {}

/// A Desktop Gateway that creates a room once [created] completes.
final class _CreatingGateway {
  _CreatingGateway() {
    when(() => channel.ready).thenAnswer((_) async {});
    when(() => channel.stream).thenAnswer((_) {
      scheduleMicrotask(
        () => incoming.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {'type': 'gateway.ready', 'payload': {}},
          }),
        ),
      );
      return incoming.stream;
    });
    when(() => channel.sink).thenReturn(sink);
    when(() => sink.close()).thenAnswer((_) async {});
    when(() => sink.add(any())).thenAnswer((invocation) {
      final frame = Map<String, dynamic>.from(
        jsonDecode(invocation.positionalArguments.single as String) as Map,
      );
      final id = frame['id'];
      if (id == null) return;
      void reply(Object? result) => incoming.add(
        jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      );
      if (frame['method'] == 'groups.create') {
        created.future.then((room) => reply({'room': room}));
      } else {
        scheduleMicrotask(() => reply(<String, Object?>{}));
      }
    });
  }

  final channel = _MockWebSocketChannel();
  final sink = _MockWebSocketSink();
  final incoming = StreamController<dynamic>.broadcast();
  final created = Completer<Map<String, Object?>>();

  late final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _StatusAdapter(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => channel,
    ),
  );

  Future<void> close() async {
    service.close();
    await incoming.close();
  }
}

/// A room controller that shows a fixed view and records what was asked.
class _FakeRoom extends HermesRoomController {
  _FakeRoom(super.roomId, this.seed);

  final HermesRoomView seed;
  final sent = <String>[];
  final continued = <String>[];
  final answers = <(String, String?)>[];
  final saved = <HermesRoomContext>[];
  var stops = 0;
  var disbanded = 0;
  var refreshes = 0;

  /// Holds sends until completed.
  Completer<void>? sendGate;

  /// How a send ends, after [sendGate]: null posts it.
  Future<void> Function(String text)? sendOutcome;

  /// Shows [view], as a read of the room does.
  void show(HermesRoomView view) => state = view;

  HermesRoomView get view => state;

  @override
  HermesRoomView build() => seed;

  @override
  Future<void> refresh() async => refreshes++;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    await sendGate?.future;
    await sendOutcome?.call(text);
  }

  final again = <String>[];

  @override
  Future<void> sendAgain(String id) async => again.add(id);

  @override
  Future<int> stop() async {
    stops++;
    return 1;
  }

  @override
  Future<void> continueDiscussion(String discussionEventId) async =>
      continued.add(discussionEventId);

  @override
  Future<void> answer(HermesRoomPendingAction action, {String? choice}) async {
    if (refusal case final refusal?) {
      witnessed(refusal);
      throw StateError('Hermes gateway disconnected.');
    }
    answers.add((action.taskId, choice));
  }

  /// What Tailscale holds an answer back with, when set.
  TailscaleRouteRefused? refusal;

  Completer<void>? saveGate;
  @override
  Future<HermesRoomContext> saveContext(HermesRoomContext context) async {
    saved.add(context);
    await saveGate?.future;
    return context;
  }

  @override
  Future<void> disband() async => disbanded++;
}

Widget _app({required List overrides, required Widget home}) => ProviderScope(
  overrides: [...overrides],
  child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ),
);

const _archived = [HermesSessionSummary(id: 'a1', title: 'Tides', archived: true)];

final class _Chats extends HermesSessionsController {
  _Chats(this.gone);

  final FutureOr<bool> Function() gone;

  @override
  Future<List<HermesSessionSummary>> build() async =>
      await gone() ? throw Exception('gone') : const [];
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  group('sidebar section', () {
    var roomReads = 0;

    Future<void> pumpSection(
      WidgetTester tester, {
      HermesRoomCapabilities? capabilities,
      List<HermesRoom> rooms = const [],
      List<HermesBot> bots = _bots,
      HermesDesktopApiService? service,
      Map<String, String> names = const {},
    }) async {
      roomReads = 0;
      await tester.pumpWidget(
        _app(
          overrides: [
            hermesRoomCapabilitiesProvider.overrideWith(
              (ref) async => capabilities,
            ),
            hermesRoomsProvider.overrideWith((ref) async {
              roomReads++;
              return rooms;
            }),
            hermesBotsProvider.overrideWith((ref) async => bots),
            hermesApiServiceProvider.overrideWithValue(service),
            hermesRoomNamesProvider.overrideWithBuild((_, _) => names),
          ],
          home: const Scaffold(
            body: CustomScrollView(slivers: [HermesRoomsSection()]),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    testWidgets('lists rooms with their bots, and offers a new one', (
      tester,
    ) async {
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        rooms: [_room],
      );

      expect(find.text('Rooms'), findsOneWidget);
      expect(find.text('Daily standup'), findsOneWidget);
      expect(find.textContaining('2 bots'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('hermes-rooms-create')),
        findsOneWidget,
      );

      // Collapsing hides the rooms.
      await tester.tap(find.byKey(const ValueKey('hermes-rooms-header')));
      await tester.pump();
      expect(find.text('Daily standup'), findsNothing);
    });

    testWidgets('a room has the name asked for before Hermes took it', (
      tester,
    ) async {
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        rooms: [_room],
        names: {_room.id: 'Weekly'},
      );
      expect(find.text('Weekly'), findsOneWidget);
      expect(find.text(_room.name), findsNothing);
    });

    testWidgets('a room with news has its dot, but not while it is open', (
      tester,
    ) async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({'desktop_hermes_room_seen_v1': '{"news":4}'}),
      );
      addTearDown(PreferencesStore.debugReset);
      final semantics = tester.ensureSemantics();
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        rooms: const [
          HermesRoom(id: 'news', name: 'Harbour watch', latestSeq: 5),
          HermesRoom(id: 'quiet', name: 'Rope store'),
        ],
      );
      final dot = find.byType(SidebarUnreadDot);
      expect(dot, findsOneWidget);
      expect(
        find.ancestor(of: dot, matching: find.byType(HermesRoomTile)),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel(RegExp(r'^Harbour watch\. Unread\. ')),
        findsOneWidget,
      );

      ProviderScope.containerOf(
        tester.element(find.byType(HermesRoomsSection)),
      ).read(hermesOpenRoomProvider.notifier).set('news');
      await tester.pump();
      expect(dot, findsNothing);
      semantics.dispose();
    });

    testWidgets('news in the rooms comes by itself, only while they are on '
        'screen', (tester) async {
      final onScreen = ValueNotifier(true);
      addTearDown(onScreen.dispose);
      var reads = 0;
      await tester.pumpWidget(
        _app(
          overrides: [
            hermesRoomCapabilitiesProvider.overrideWith(
              (ref) async => const HermesRoomCapabilities(driver: true),
            ),
            hermesRoomsProvider.overrideWith((ref) async {
              reads++;
              return [_room];
            }),
            hermesBotsProvider.overrideWith((ref) async => _bots),
            hermesApiServiceProvider.overrideWithValue(null),
          ],
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: onScreen,
              builder: (_, shown, child) =>
                  OnScreenScope(onScreen: shown, child: child!),
              child: const CustomScrollView(slivers: [HermesRoomsSection()]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final first = reads;
      await tester.pump(kHermesRoomListInterval);
      expect(reads, first + 1);
      onScreen.value = false;
      await tester.pumpAndSettle();
      await tester.pump(kHermesRoomListInterval * 2);
      expect(reads, first + 1);
    });

    testWidgets('is absent without rooms to show or bots to seat', (
      tester,
    ) async {
      await pumpSection(tester, rooms: [_room]);
      expect(find.text('Rooms'), findsNothing);

      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        bots: _bots.take(1).toList(),
      );
      expect(find.text('Rooms'), findsNothing);

      // Hermes seats only the profiles it names.
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(
          driver: true,
          seatableProfiles: {'research'},
        ),
      );
      expect(find.text('Rooms'), findsNothing);
    });

    testWidgets('creating needs a name and two bots', (tester) async {
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
      );

      await tester.tap(find.byKey(const ValueKey('hermes-rooms-create')));
      await tester.pumpAndSettle();
      ConduitButton submit() => tester.widget<ConduitButton>(
        find.byKey(const ValueKey('hermes-room-create-submit')),
      );

      expect(find.text('Research'), findsOneWidget);
      check(submit().onPressed).isNull();
      await tester.enterText(
        find.byKey(const ValueKey('hermes-room-create-name')),
        'Planning',
      );
      await tester.tap(
        find.byKey(const ValueKey('hermes-room-create-bot-research')),
      );
      await tester.pump();
      check(submit().onPressed).isNull();
      await tester.tap(
        find.byKey(const ValueKey('hermes-room-create-bot-scout')),
      );
      await tester.pump();
      check(submit().onPressed).isNotNull();

      // 101 two-code-point emoji (101 graphemes, 202 code points) truncate to
      // Hermes' 200-code-point limit so Create stays enabled.
      const heart = '\u2764\uFE0F';
      await tester.enterText(
        find.byKey(const ValueKey('hermes-room-create-name')),
        heart * 101,
      );
      await tester.pump();
      final entered = tester
          .widget<AdaptiveTextField>(
            find.byKey(const ValueKey('hermes-room-create-name')),
          )
          .controller!
          .text;
      check(entered).equals(heart * 100);
      check(entered.runes.length).equals(kMaxHermesRoomNameInput);
      check(submit().onPressed).isNotNull();

      // Android's counter comes with maxLength, whose own limit, enforced by
      // default there, would cut a composition the code-point limit keeps.
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _composePastLimit(
          tester,
          find.byKey(const ValueKey('hermes-room-create-name')),
          kMaxHermesRoomNameInput,
        );
      }
    });

    testWidgets('a picked bot the roster drops is not seated', (tester) async {
      final roster = [..._bots];
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        bots: roster,
      );

      await tester.tap(find.byKey(const ValueKey('hermes-rooms-create')));
      await tester.pumpAndSettle();
      ConduitButton submit() => tester.widget<ConduitButton>(
        find.byKey(const ValueKey('hermes-room-create-submit')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('hermes-room-create-name')),
        'Planning',
      );
      for (final bot in ['research', 'scout']) {
        await tester.tap(find.byKey(ValueKey('hermes-room-create-bot-$bot')));
        await tester.pump();
      }
      check(submit().onPressed).isNotNull();

      // The roster refreshes without one of the picked bots.
      roster.removeWhere((bot) => bot.name == 'scout');
      ProviderScope.containerOf(tester.element(find.byType(HermesRoomsSection)))
          .invalidate(hermesBotsProvider);
      await tester.pumpAndSettle();

      check(submit().onPressed).isNull();
    });

    testWidgets('the tab says when bots and rooms could not be read, once, '
        'and keeps those it has', (tester) async {
      final service = _CreatingGateway().service;
      var gone = true;
      var chatsGone = false;
      var none = false;
      var noRooms = false;
      var signedOut = false;
      final search = TextEditingController();
      addTearDown(search.dispose);
      Future<T> read<T extends Object>(T rows) async =>
          gone ? throw Exception('gone') : hermesReadFrom(service, rows);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => HermesCapabilities.desktopCoreOnly,
          ),
          hermesSessionsProvider.overrideWith(
            () => _Chats(() => chatsGone),
          ),
          hermesArchivedSessionsProvider.overrideWith((ref) async => const []),
          hermesBotsProvider.overrideWith((ref) => read(none ? [] : [..._bots])),
          hermesRoomCapabilitiesProvider.overrideWith(
            (ref) async => noRooms && !gone
                ? null
                : await read(HermesRoomCapabilities.fromJson(const {})),
          ),
          hermesRoomsProvider.overrideWith(
            (ref) => signedOut
                ? Future.error(
                    HermesDashboardSignInExpired(401, signedOut: true),
                  )
                : read(none ? [] : [_room]),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: HermesSessionsTab(
              showBottomNavigationBar: false,
              searchController: search,
            ),
          ),
        ),
      );
      Future<void> readAgain() async {
        container
          ..invalidate(hermesSessionsProvider)
          ..invalidate(hermesBotsProvider)
          ..invalidate(hermesRoomCapabilitiesProvider)
          ..invalidate(hermesRoomsProvider);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
      }

      void expectShown({required bool rows, required bool failed}) {
        expect(find.text('Scout'), rows ? findsOneWidget : findsNothing);
        expect(
          find.text('Daily standup'),
          rows ? findsOneWidget : findsNothing,
        );
        for (final key in ['hermes-bots-error', 'hermes-rooms-error']) {
          expect(
            find.byKey(ValueKey(key)),
            failed ? findsOneWidget : findsNothing,
          );
        }
      }

      await readAgain();
      expectShown(rows: false, failed: true);
      // An ended sign-in is told, whatever failed beside it.
      final ended = find.text(
        AppLocalizationsEn().answerErrorSignedOut('Hermes'),
      );
      expect(ended, findsNothing);
      signedOut = true;
      await readAgain();
      expect(ended, findsOneWidget);
      signedOut = gone = false;
      await readAgain();
      expectShown(rows: true, failed: false);
      gone = true;
      await readAgain();
      expectShown(rows: true, failed: true);
      // The chats' message speaks for all of them.
      chatsGone = true;
      await readAgain();
      expectShown(rows: true, failed: false);

      // Back from a search, they are read again.
      chatsGone = false;
      await readAgain();
      expectShown(rows: true, failed: true);
      search.text = 'harbour';
      await tester.pump(const Duration(milliseconds: 400));
      gone = false;
      search.clear();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expectShown(rows: true, failed: false);

      // With none to list yet, a failure is still one.
      none = true;
      await readAgain();
      expectShown(rows: false, failed: false);
      gone = true;
      await readAgain();
      expectShown(rows: false, failed: true);

      // A gateway that says it has none shows nothing; away, it says nothing.
      gone = false;
      noRooms = true;
      await readAgain();
      expectShown(rows: false, failed: false);
      expect(find.text('Bots'), findsNothing);
      expect(find.text('Rooms'), findsNothing);
      gone = true;
      await readAgain();
      expectShown(rows: false, failed: true);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Retry reads what failed, and nothing that is being read', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final service = _CreatingGateway().service;
      final failing = <String>{};
      final reads = <String>[];
      Completer<void>? slow, slowChats;
      Future<T> read<T extends Object>(String list, T rows) async {
        reads.add(list);
        final fails = failing.contains(list);
        await slow?.future;
        return fails ? throw Exception('gone') : hermesReadFrom(service, rows);
      }

      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => HermesCapabilities.desktopCoreOnly,
          ),
          hermesSessionsProvider.overrideWith(
            () => _Chats(() async {
              reads.add('sessions');
              final fails = failing.contains('sessions');
              await (slowChats ?? slow)?.future;
              return fails;
            }),
          ),
          hermesArchivedSessionsProvider.overrideWith(
            (ref) => read('archived', [..._archived]),
          ),
          hermesBotsProvider.overrideWith((ref) => read('bots', [..._bots])),
          hermesRoomCapabilitiesProvider.overrideWith(
            (ref) =>
                read('capabilities', HermesRoomCapabilities.fromJson(const {})),
          ),
          hermesRoomsProvider.overrideWith((ref) => read('rooms', [_room])),
        ],
      );
      addTearDown(container.dispose);
      Future<void> show(Widget tab) => tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: tab,
          ),
        ),
      );
      const tab = HermesSessionsTab(showBottomNavigationBar: false);
      await show(tab);
      Future<void> settle() async {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
      }

      await settle();
      const sections = {'bots', 'rooms', 'archived'};
      for (final (failed, message, read) in [
        ({'rooms'}, 'hermes-rooms-error', {'rooms'}),
        ({'capabilities'}, 'hermes-rooms-error', {'capabilities'}),
        (sections, 'hermes-bots-error', {'bots'}),
        (sections, 'hermes-rooms-error', {'rooms'}),
        (sections, 'hermes-archived-sessions-error', {'archived'}),
        ({'sessions'}, null, {'sessions'}),
        // The chats' message speaks for the bots and rooms too.
        ({'sessions', ...sections}, null, {'sessions', ...sections}),
      ]) {
        failing.addAll(failed);
        hermesTabLists.forEach(container.invalidate);
        await settle();
        failing.clear();
        reads.clear();
        final retry = message == null
            ? find.text('Retry')
            : find.descendant(
                of: find.byKey(ValueKey(message)),
                matching: find.text('Retry'),
              );
        slow = Completer();
        final there = tester.getCenter(retry);
        for (var tap = 0; tap < 2; tap++) {
          await tester.tapAt(there);
          await settle();
        }
        expect(reads, unorderedEquals(read));
        slow.complete();
        slow = null;
        await settle();
        expect(retry, findsNothing);
      }

      // As the gateway comes back the chats are read first. What failed while it
      // was away is read at once, and isn't told meanwhile.
      const errors = [
        'hermes-bots-error',
        'hermes-rooms-error',
        'hermes-archived-sessions-error',
      ];
      for (final lasts in [false, true]) {
        failing.addAll(['sessions', ...sections]);
        hermesTabLists.forEach(container.invalidate);
        await settle();
        lasts ? failing.remove('sessions') : failing.clear();
        reads.clear();
        container
          ..invalidate(hermesSessionsProvider)
          ..read(hermesSessionsProvider);
        slow = Completer();
        await settle();
        expect(reads, unorderedEquals(['sessions', ...sections]));
        for (final key in errors) {
          expect(find.byKey(ValueKey(key)), findsNothing);
        }
        slow.complete();
        slow = null;
        await settle();
        for (final key in errors) {
          expect(
            find.byKey(ValueKey(key)),
            lasts ? findsOneWidget : findsNothing,
          );
        }
      }

      // The rooms come back first, and the chats take long: what fails on is told.
      // Back while another tab was shown, nothing is as this one is.
      failing.addAll(['sessions', ...sections]);
      for (final shown in [true, false]) {
        hermesTabLists.forEach(container.invalidate);
        await settle();
        if (!shown) await show(const SizedBox());
        slowChats = shown ? Completer() : null;
        shown ? failing.remove('rooms') : failing.clear();
        readFailedHermesListsAgain(container, [
          shown ? hermesRoomsProvider : hermesSessionsProvider,
        ]);
        if (!shown) container.read(hermesSessionsProvider);
        await settle();
        slow = shown ? null : Completer();
        if (!shown) await show(tab);
        await settle();
        for (final key in errors) {
          final told = shown && key != 'hermes-rooms-error';
          expect(find.byKey(ValueKey(key)), told ? findsOne : findsNothing);
        }
        (slowChats ?? slow)!.complete();
        slowChats = slow = null;
        await settle();
        failing.add('rooms');
      }

      // The gateway goes, and the chats are the last to fail: one message tells of it.
      failing.addAll(['sessions', ...sections]);
      slowChats = Completer();
      hermesTabLists.forEach(container.invalidate);
      await settle();
      expect(find.text('Retry'), findsNothing);
      slowChats.complete();
      await settle();
      expect(find.text('Retry'), findsOne);
      slowChats = null;
      failing.clear();

      // A pull reads them all.
      reads.clear();
      await tester.fling(
        find.byType(CustomScrollView),
        const Offset(0, 400),
        1000,
      );
      await tester.pumpAndSettle();
      expect(
        reads,
        unorderedEquals([
          'sessions',
          'archived',
          'bots',
          'capabilities',
          'rooms',
        ]),
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a room created after the sheet closed still lists', (
      tester,
    ) async {
      final gateway = _CreatingGateway();
      await pumpSection(
        tester,
        capabilities: const HermesRoomCapabilities(driver: true),
        service: gateway.service,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-rooms-create')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('hermes-room-create-name')),
        'Planning',
      );
      for (final bot in ['research', 'scout']) {
        await tester.tap(find.byKey(ValueKey('hermes-room-create-bot-$bot')));
        await tester.pump();
      }
      await tester.tap(find.byKey(const ValueKey('hermes-room-create-submit')));
      await tester.pump();
      final reads = roomReads;

      // Closed while Hermes creates the room.
      final name = find.byKey(const ValueKey('hermes-room-create-name'));
      Navigator.of(tester.element(name)).pop();
      await tester.pumpAndSettle();
      gateway.created.complete({
        'room_id': 'planning',
        'name': 'Planning',
        'members': [
          for (final bot in ['research', 'scout'])
            {'member_id': bot, 'profile': bot, 'handle': bot},
        ],
      });
      await tester.pumpAndSettle();

      check(roomReads).isGreaterThan(reads);
      await gateway.close();
    });

    testWidgets('says when a room was active in the app language', (
      tester,
    ) async {
      final now = DateTime(2026, 1, 7, 12);
      final monday = DateTime(2026, 1, 5, 9);
      String? label;
      String? yesterday;
      await tester.pumpWidget(
        Localizations(
          locale: const Locale('de'),
          delegates: AppLocalizations.localizationsDelegates,
          child: Builder(
            builder: (context) {
              label = hermesRoomActivityLabel(
                monday,
                context: context,
                now: now,
              );
              yesterday = hermesRoomActivityLabel(
                DateTime(2026, 1, 6, 9),
                context: context,
                now: now,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pump();

      check(label).equals('Mo');
      check(yesterday).equals('Gestern');
    });
  });

  group('room page', () {
    late _FakeRoom room;

    Future<void> pumpRoom(
      WidgetTester tester,
      HermesRoomView view, {
      ValueListenable<bool>? inView,
    }) async {
      const page = HermesRoomPage(roomId: 'standup');
      await tester.pumpWidget(
        _app(
          overrides: [
            hermesRoomProvider.overrideWith2(
              (roomId) => room = _FakeRoom(roomId, view),
            ),
            hermesBotsProvider.overrideWith((ref) async => _bots),
            hermesApiServiceProvider.overrideWithValue(null),
          ],
          // The router keeps a page of a hidden destination mounted, with
          // its tickers muted.
          home: inView == null
              ? page
              : ValueListenableBuilder<bool>(
                  valueListenable: inView,
                  builder: (_, enabled, child) =>
                      TickerMode(enabled: enabled, child: child!),
                  child: page,
                ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    Future<void> unmount(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }

    HermesRoomView liveView() {
      final now = DateTime.now();
      return HermesRoomView(
        loaded: true,
        snapshot: HermesRoomState(
          room: _room,
          context: const HermesRoomContext(),
          driver: HermesRoomDriverStatus(
            working: true,
            maxContinues: 5,
            memberActivity: [
              HermesRoomMemberActivity(
                memberId: 'research',
                status: 'running',
                startedAt: now.subtract(const Duration(seconds: 7)),
                tool: 'terminal',
              ),
            ],
            pendingActions: [
              HermesRoomPendingAction.fromJson({
                'kind': 'approval',
                'member_id': 'scout',
                'task_id': 'task-9',
                'execution_generation': 1,
                'request_id': 'req-9',
                'approval': {
                  'command': 'ls -la',
                  'choices': ['once', 'deny'],
                },
              })!,
            ],
          ),
        ),
        events: [
          _event(
            1,
            'message.user',
            {'text': 'Plan the week', 'thread_id': 'm1'},
            actor: {'kind': 'user', 'id': 'desktop'},
            id: 'm1',
          ),
          _event(
            2,
            'message.member',
            {
              'text': 'Here is a plan',
              'thread_id': 'm1',
              'discussion_event_id': 'm1',
            },
            actor: {'kind': 'member', 'id': 'research'},
          ),
          _event(3, 'turn.failed', {
            'member_id': 'scout',
            'discussion_event_id': 'm1',
            'thread_id': 'm1',
            'error': 'Model timed out',
          }),
          _event(4, 'room.activity', {
            'status': 'bounded',
            'reason_code': 'max_rounds',
            'thread_id': 'm1',
            'discussion_event_id': 'm1',
          }),
        ],
      );
    }

    testWidgets('reads like a chat with live status and decisions', (
      tester,
    ) async {
      await pumpRoom(tester, liveView());

      expect(
        find.byKey(const ValueKey('hermes-room-title-name')),
        findsOneWidget,
      );
      final status = tester.widget<Text>(
        find.byKey(const ValueKey('hermes-room-status')),
      );
      // A pending approval outranks who is working.
      check(status.data).equals('Needs your answer');
      expect(find.text('Plan the week'), findsOneWidget);
      expect(find.text('Research'), findsWidgets);
      expect(find.textContaining('Model timed out'), findsOneWidget);
      expect(find.text('Paused after 1 message'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hermes-room-continue')));
      await tester.pump();
      check(room.continued).deepEquals(['m1']);

      await tester.tap(find.text('Allow Once'));
      await tester.pump();
      check(room.answers).deepEquals([('task-9', 'once')]);

      await unmount(tester);
    });

    testWidgets('an answer Tailscale holds back says why', (tester) async {
      final l10n = lookupAppLocalizations(const Locale('en'));
      await pumpRoom(tester, liveView());
      room.refusal = const TailscaleRouteRefused(
        TailscaleRefusalReason.needsLogin,
        always: true,
      );
      await tester.tap(find.text('Allow Once'));
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.tailscaleAlwaysNotConnected), findsOneWidget);
      expect(find.text(l10n.hermesRoomActionFailed), findsNothing);
      check(room.answers).isEmpty();
      await unmount(tester);
    });

    testWidgets('separates the days of its messages', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        await pumpRoom(
          tester,
          HermesRoomView(
            loaded: true,
            snapshot: HermesRoomState(
              room: _room,
              context: const HermesRoomContext(),
              driver: const HermesRoomDriverStatus(),
            ),
            events: [
              _event(
                1,
                'message.user',
                {'text': 'Plan the week', 'thread_id': 'm1'},
                actor: {'kind': 'user', 'id': 'desktop'},
                id: 'm1',
                at: DateTime(2026, 11, 7, 23, 59),
              ),
              _event(
                2,
                'message.user',
                {'text': 'And the weekend', 'thread_id': 'm2'},
                actor: {'kind': 'user', 'id': 'desktop'},
                id: 'm2',
                at: DateTime(2026, 11, 8),
              ),
            ],
          ),
        );

        final labels = tester
            .widgetList<TimelineDayLabel>(
              find.descendant(
                of: find.byKey(const ValueKey('hermes-room-timeline')),
                matching: find.byType(TimelineDayLabel),
              ),
            )
            .map((label) => label.day.kind);
        check(
          labels.toList(),
        ).unorderedEquals([TimelineDayKind.yesterday, TimelineDayKind.today]);
        await unmount(tester);
      });
    });

    testWidgets('a paused discussion with nothing running ends from its '
        'card', (tester) async {
      final live = liveView();
      await pumpRoom(
        tester,
        HermesRoomView(
          loaded: true,
          snapshot: HermesRoomState(
            room: _room,
            context: const HermesRoomContext(),
            driver: const HermesRoomDriverStatus(
              working: false,
              maxContinues: 5,
            ),
          ),
          events: live.events,
        ),
      );

      final stop = find.descendant(
        of: find.byKey(const ValueKey('hermes-room-pause-4')),
        matching: find.text('Stop'),
      );
      check(
        tester
            .widget<ConduitButton>(
              find.ancestor(of: stop, matching: find.byType(ConduitButton)),
            )
            .onPressed,
      ).isNotNull();
      await tester.tap(stop);
      await tester.pump();
      check(room.stops).equals(1);

      await unmount(tester);
    });

    testWidgets('shows who works by the title', (tester) async {
      final live = liveView();
      await pumpRoom(
        tester,
        HermesRoomView(
          loaded: true,
          events: live.events,
          snapshot: HermesRoomState(
            room: _room,
            driver: HermesRoomDriverStatus(
              working: true,
              memberActivity: live.driver!.memberActivity,
            ),
          ),
        ),
      );

      final status = tester.widget<Text>(
        find.byKey(const ValueKey('hermes-room-status')),
      );
      check(status.data).isNotNull().startsWith('Research · terminal · ');
      // Stop sits in the composer while nothing is typed.
      await tester.tap(find.byKey(const ValueKey('hermes-room-stop')));
      await tester.pump();
      check(room.stops).equals(1);

      await unmount(tester);
    });

    testWidgets('completes @mentions and sends', (tester) async {
      await pumpRoom(tester, liveView());

      final field = find.byKey(const ValueKey('hermes-room-composer'));
      await tester.enterText(field, 'Hi @sc');
      await tester.pump();
      expect(
        find.byKey(const ValueKey('hermes-room-mention-scout')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-room-mention-scout')));
      await tester.pump();
      expect(find.text('Hi @scout '), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hermes-room-send')));
      await tester.pump();
      check(room.sent).deepEquals(['Hi @scout']);
      expect(find.text('Hi @scout '), findsNothing);

      await unmount(tester);
    });

    testWidgets(
      'a message stands in the room at the press, and the next can be '
      'sent meanwhile',
      (tester) async {
        await pumpRoom(tester, liveView());
        room.sendGate = Completer<void>();
        final field = find.byKey(const ValueKey('hermes-room-composer'));
        for (final text in ['First', 'Second']) {
          await tester.enterText(field, text);
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('hermes-room-send')));
          await tester.pump();
          check(
            tester
                .widget<EditableText>(
                  find.descendant(
                    of: field,
                    matching: find.byType(EditableText),
                  ),
                )
                .controller
                .text,
          ).equals('');
        }
        check(room.sent).deepEquals(['First', 'Second']);

        final unsent = [
          for (final text in room.sent)
            HermesRoomUnsent(
              send: HermesRoomSend(text: text),
              at: DateTime(2026),
            ),
        ];
        room.show(room.view.copyWith(unsent: unsent));
        await tester.pump();
        expect(find.text('First'), findsOneWidget);
        expect(find.text('Second'), findsOneWidget);
        expect(find.text('Retry'), findsNothing);
        await unmount(tester);
      },
    );

    testWidgets("a message that wasn't sent says why, and goes again", (
      tester,
    ) async {
      await pumpRoom(tester, liveView());
      final failed = HermesRoomUnsent(
        send: HermesRoomSend(text: 'Ship it'),
        at: DateTime(2026),
        state: HermesRoomSendState.failed,
        reason: 'The room is full.',
      );
      room.show(room.view.copyWith(unsent: [failed]));
      await tester.pump();
      expect(find.text('Not sent · The room is full.'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      check(room.again).deepEquals([failed.id]);
      await unmount(tester);
    });

    testWidgets('stops reading the room while it is out of sight, and is '
        'not the room showing meanwhile', (tester) async {
      final inView = ValueNotifier(true);
      addTearDown(inView.dispose);
      await pumpRoom(tester, liveView(), inView: inView);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesRoomPage)),
      );
      String? showing() => container.read(hermesOpenRoomProvider);
      check(showing()).equals('standup');
      await tester.pump(kHermesRoomPollInterval);
      final seen = room.refreshes;
      check(seen).isGreaterThan(0);

      inView.value = false;
      await tester.pump();
      await tester.pump();
      check(showing()).isNull();
      final hidden = room.refreshes;
      await tester.pump(kHermesRoomPollInterval * 5);
      check(room.refreshes).equals(hidden);

      inView.value = true;
      await tester.pump();
      await tester.pump();
      check(room.refreshes).isGreaterThan(hidden);
      check(showing()).equals('standup');

      await unmount(tester);
    });

    HermesRoomView settingsView() => HermesRoomView(
      loaded: true,
      snapshot: HermesRoomState(
        room: _room,
        context: const HermesRoomContext(
          purpose: 'Plan the week',
          routing: HermesRoomRouting.everyone,
        ),
        driver: const HermesRoomDriverStatus(
          routingModes: {
            HermesRoomRouting.everyone,
            HermesRoomRouting.lead,
            HermesRoomRouting.auto,
          },
        ),
      ),
    );

    testWidgets('room info saves purpose, notes and a lead', (tester) async {
      await pumpRoom(tester, settingsView());

      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      expect(find.text('Plan the week'), findsWidgets);
      ConduitButton save() => tester.widget<ConduitButton>(
        find.byKey(const ValueKey('hermes-room-save')),
      );
      check(save().onPressed).isNull();

      // 251 two-code-point emoji (251 graphemes, 502 code points) truncate to
      // Hermes' 500-code-point limit so Save stays enabled.
      const heart = '\u2764\uFE0F';
      final purposeField = find.byKey(const ValueKey('hermes-room-purpose'));
      await tester.enterText(purposeField, heart * 251);
      await tester.pump();
      final enteredPurpose = tester
          .widget<AdaptiveTextField>(purposeField)
          .controller!
          .text;
      check(enteredPurpose).equals(heart * 250);
      check(enteredPurpose.runes.length)
          .equals(kMaxHermesRoomPurposeCharacters);
      check(save().onPressed).isNotNull();
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _composePastLimit(
          tester,
          purposeField,
          kMaxHermesRoomPurposeCharacters,
        );
      }
      await tester.enterText(purposeField, 'Plan the week');
      await tester.pump();

      await tester.enterText(
        find.byKey(const ValueKey('hermes-room-notes')),
        'Keep it short',
      );
      await tester.tap(find.text('Lead Bot'));
      await tester.pump();
      await _scrollTo(tester, 'hermes-room-member-scout');
      await tester.tap(find.byKey(const ValueKey('hermes-room-member-scout')));
      await tester.pump();
      await _scrollTo(tester, 'hermes-room-save');
      final answer = room.saveGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
      await tester.pump();
      // It counts as saved with the press; refused, it can be saved again.
      check(save().onPressed).isNull();
      answer.completeError(StateError('no'));
      await tester.pumpAndSettle();
      check(save().onPressed).isNotNull();
      room.saveGate = null;
      await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
      await tester.pump();
      final saved = room.saved[1];
      check(saved.purpose).equals('Plan the week');
      check(saved.notes).equals('Keep it short');
      check(saved.routing).equals(HermesRoomRouting.lead);
      check(saved.leadMemberId).equals('scout');

      await unmount(tester);
    });

    testWidgets('disbanding asks first', (tester) async {
      await pumpRoom(tester, settingsView());

      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      await _scrollTo(tester, 'hermes-room-disband');
      await tester.tap(find.byKey(const ValueKey('hermes-room-disband')));
      await tester.pumpAndSettle();
      check(room.disbanded).equals(0);
      expect(find.text('Disband “Daily standup”?'), findsOneWidget);

      await tester.tap(find.text('Disband Room').last);
      await tester.pumpAndSettle();
      check(room.disbanded).equals(1);

      await unmount(tester);
    });

    testWidgets('two bots of one name each show who wrote', (tester) async {
      Map<String, Object?> seat(String id) => {
        'member_id': id,
        'profile': id,
        'handle': id,
        'display_name': 'Helper',
      };
      final twins = HermesRoom.fromJson({
        'room_id': 'twins',
        'name': 'Twins',
        'members': [seat('a'), seat('b')],
      })!;
      HermesRoomEvent reply(int seq, String member) => _event(
        seq,
        'message.member',
        {
          'text': 'Reply $seq',
          'thread_id': 'm1',
          'discussion_event_id': 'm1',
          'member_id': member,
        },
        actor: {'kind': 'member', 'id': member},
      );
      final items = projectHermesRoomTimeline([
        reply(1, 'a'),
        reply(2, 'b'),
        reply(3, 'b'),
      ], twins).whereType<HermesRoomMessageItem>().toList();

      await tester.pumpWidget(
        _app(
          overrides: const [],
          home: Scaffold(
            body: Column(
              children: [
                for (var i = 0; i < items.length; i++)
                  HermesRoomTimelineRow(
                    item: items[i],
                    roomId: 'twins',
                    previous: i == 0 ? null : items[i - 1],
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Each bot's first reply names it; the second bot's next one does not.
      expect(find.text('Helper'), findsNWidgets(2));
    });

    testWidgets('says when the room is gone', (tester) async {
      await pumpRoom(tester, const HermesRoomView(loaded: true, gone: true));

      expect(find.text('This room is no longer available.'), findsOneWidget);

      await unmount(tester);
    });
  });
}

/// Scrolls the room info sheet until the lazily built [key] exists and is on
/// screen.
Future<void> _scrollTo(WidgetTester tester, String key) async {
  await tester.scrollUntilVisible(
    find.byKey(ValueKey<String>(key)),
    120,
    scrollable: find.byType(Scrollable).last,
  );
  await tester.pump();
}

/// Types into [field] as an IME does: one letter short of [limit], then a
/// two-letter composition past it, committed as one character. The
/// composition stays whole while composing, and the counter shows.
Future<void> _composePastLimit(
  WidgetTester tester,
  Finder field,
  int limit,
) async {
  final base = 'a' * (limit - 1);
  await tester.enterText(field, base);
  await tester.pump();
  final controller = tester.widget<AdaptiveTextField>(field).controller!;
  final composing = TextEditingValue(
    text: '${base}ni',
    selection: TextSelection.collapsed(offset: base.length + 2),
    composing: TextRange(start: base.length, end: base.length + 2),
  );

  tester.testTextInput.updateEditingValue(composing);
  await tester.pump();
  check(controller.value).equals(composing);

  tester.testTextInput.updateEditingValue(
    TextEditingValue(
      text: '$base\u4f60',
      selection: TextSelection.collapsed(offset: base.length + 1),
    ),
  );
  await tester.pump();
  check(controller.text).equals('$base\u4f60');
  expect(find.text('$limit/$limit'), findsOneWidget);
}
