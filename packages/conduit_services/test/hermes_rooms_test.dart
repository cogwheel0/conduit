@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart' as core;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart' as core;
import 'package:conduit_core/features/hermes/models/hermes_session.dart'
    show HermesSessionSummary;
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart'
    as core;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart'
    as core;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart'
    as core;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/hermes_connection.dart';
import 'package:conduit_services/src/hermes_rooms_service.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// A synthetic two-bot room on a gateway that runs rooms.
Map<String, Object?> _roomJson({
  String name = 'Greenhouse crew',
  int latest = 4,
  bool working = false,
  List<Map<String, Object?>> pending = const [],
  List<Map<String, Object?>> activity = const [],
}) => {
  'room': {
    'room_id': 'room-1',
    'name': name,
    'members': [
      {'member_id': 'fern', 'profile': 'fern', 'handle': 'fern'},
      {
        'member_id': 'moss',
        'profile': 'moss',
        'handle': 'moss',
        'display_name': 'Moss',
      },
    ],
    'updated_at': 1767225600.0,
    'latest_seq': latest,
    'authority_epoch': 1,
  },
  'context': {
    'purpose': 'Plan the spring beds',
    'notes': '',
    'routing': 'everyone',
  },
  'driver_status': {
    'working': working,
    'pending_actions': pending,
    'member_activity': activity,
    'max_continues': 5,
    'routing_modes': ['everyone', 'lead', 'auto'],
  },
};

core.HermesRoomEvent _event(
  int seq,
  String kind, {
  Map<String, Object?> actor = const {'kind': 'user', 'id': 'desktop'},
  Map<String, Object?> payload = const {},
  String? eventId,
}) => core.HermesRoomEvent.fromJson({
  'seq': seq,
  'kind': kind,
  'event_id': eventId ?? 'e$seq',
  'actor': actor,
  'payload': payload,
  'created_at': 1767225600.0 + seq,
})!;

final _log = <core.HermesRoomEvent>[
  _event(
    1,
    'message.user',
    eventId: 'user:d1',
    payload: {'text': '@fern how many seed trays?', 'thread_id': 't1'},
  ),
  _event(
    2,
    'message.member',
    actor: {'kind': 'member', 'id': 'fern'},
    payload: {
      'text': 'Twelve trays.',
      'thread_id': 't1',
      'discussion_event_id': 'user:d1',
    },
  ),
  _event(
    3,
    'message.member',
    actor: {'kind': 'member', 'id': 'fern'},
    payload: {
      'text': 'Labels too. @moss can you check the shelf?',
      'thread_id': 't1',
      'discussion_event_id': 'user:d1',
    },
  ),
  _event(
    4,
    'turn.settled',
    payload: {
      'member_id': 'moss',
      'thread_id': 't1',
      'discussion_event_id': 'user:d1',
    },
  ),
];

/// A room controller that answers from a script instead of a gateway.
final class _ScriptedRoom extends core.HermesRoomController {
  _ScriptedRoom(super.roomId, this.script);

  final _Script script;

  @override
  core.HermesRoomView build() => const core.HermesRoomView();

  @override
  Future<void> refresh() async {
    script.reads++;
    final during = script.duringRead;
    script.duringRead = null;
    during?.call();
    final json = script.state;
    state = state.copyWith(
      snapshot: core.HermesRoomState.fromJson(json),
      events: script.events,
      loaded: true,
      gone: script.gone,
    );
  }

  @override
  Future<void> send(String text) async {
    script.sent.add(text);
    state = state.copyWith(sending: true, unsentText: text);
    final gate = script.sendGate;
    if (gate != null) await gate.future;
    final error = script.sendError;
    // An unclear answer keeps the words (Hermes may have them); a post or a
    // refusal settles them.
    final keeps = error != null && !core.hermesRoomSendAdmittedNothing(error);
    if (ref.mounted) {
      state = state.copyWith(sending: false, unsentText: keeps ? text : null);
    }
    if (error != null) throw error;
  }

  @override
  Future<int> stop() async {
    script.stops++;
    return 2;
  }

  @override
  Future<void> rename(String name) async {
    script.state = _roomJson(name: name);
    await refresh();
  }

  @override
  Future<void> answer(
    core.HermesRoomPendingAction action, {
    String? choice,
  }) async => script.answers.add('${action.taskId}:$choice');
}

final class _Script {
  /// What the gateway can do cannot be read.
  bool capabilitiesGone = false;

  bool noBots = false;
  bool noRooms = false;
  Map<String, Object?> state = _roomJson();
  List<core.HermesRoomEvent> events = _log;
  bool gone = false;
  int reads = 0;
  int stops = 0;
  Object? sendError;

  /// Runs once inside the next read (a connection edit while it is out).
  void Function()? duringRead;

  /// Runs once inside the next roster read.
  void Function()? duringRoster;

  /// Holds a send until completed.
  Completer<void>? sendGate;
  final List<String> sent = <String>[];
  final List<String> answers = <String>[];
}

/// The Hermes service in use, switched by a test as a connection edit
/// switches it.
final class _Connection extends Notifier<HermesDesktopApiService?> {
  @override
  HermesDesktopApiService? build() => null;

  void use(HermesDesktopApiService? service) => state = service;
}

final _connection = NotifierProvider<_Connection, HermesDesktopApiService?>(
  _Connection.new,
);

/// The gateways a test's services tried to reach: none is reachable.
final _reached = <String>[];

HermesDesktopApiService _gateway(String address) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: address,
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    rpc: HermesDesktopRpcClient(
      channelFactory: (uri, _, {httpClient}) {
        _reached.add(uri.host);
        throw StateError('No gateway in this test.');
      },
    ),
  );
  addTearDown(service.close);
  return service;
}

final class _FakeWsChannel with StreamChannelMixin<dynamic> implements WebSocketChannel {
  _FakeWsChannel(this._incoming, this._outgoing);

  final StreamController<dynamic> _incoming;
  final StreamController<dynamic> _outgoing;

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  WebSocketSink get sink => _FakeWsSink(_outgoing);

  @override
  Future<void> get ready => Future<void>.value();

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;
}

final class _FakeWsSink implements WebSocketSink {
  _FakeWsSink(this._controller);

  final StreamController<dynamic> _controller;

  @override
  void add(dynamic data) => _controller.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _controller.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<dynamic> stream) => _controller.addStream(stream);

  @override
  Future<void> close([int? closeCode, String? closeReason]) => _controller.close();

  @override
  Future<void> get done => _controller.done;
}

final class _StatusOkAdapter implements HttpClientAdapter {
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

HermesDesktopApiService _scriptedBotGateway({
  Map<String, Object?>? resumeError,
  bool closeOnResume = false,
}) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = _StatusOkAdapter(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) {
        final incoming = StreamController<dynamic>.broadcast();
        final outgoing = StreamController<dynamic>();
        outgoing.stream.listen((raw) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final id = frame['id'];
          final method = frame['method'];
          if (id == null) return;
          if (method == 'session.resume') {
            if (closeOnResume) {
              unawaited(incoming.close());
              return;
            }
            if (resumeError != null) {
              incoming.add(
                jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': resumeError}),
              );
              return;
            }
          }
          incoming.add(
            jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': const {}}),
          );
        });
        scheduleMicrotask(() {
          if (!incoming.isClosed) {
            incoming.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'method': 'event',
                'params': {
                  'type': 'gateway.ready',
                  'payload': {'session_authority': true},
                },
              }),
            );
          }
        });
        return _FakeWsChannel(incoming, outgoing);
      },
    ),
  );
  addTearDown(service.close);
  return service;
}

/// What a read changed has gone out: the service sends a room's view from
/// a microtask, which runs before this one.
Future<void> _sent() => Future<void>.microtask(() {});

/// Lists session `s-1` under the title [title] gives at each read.
final class _ListedSessions extends HermesSessionsController {
  _ListedSessions(this.title);

  final String Function() title;

  @override
  Future<List<HermesSessionSummary>> build() async => [
    HermesSessionSummary(id: 's-1', title: title()),
  ];
}

void main() {
  late EventBus events;
  late List<EventEnvelope> seen;
  late ProviderContainer container;
  late HermesRoomsService rooms;
  late _Script script;

  setUp(() {
    events = EventBus();
    seen = <EventEnvelope>[];
    events.attach('w1', seen.add);
    events.subscribe(
      'w1',
      EventSubscription(
        events: ConduitEvents.all.toList(),
        scopes: <String>[hermesRoomScope('room-1')],
      ),
    );
    script = _Script();
    _reached.clear();
    container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_connection)),
        hermesBotsProvider.overrideWith((ref) async {
          await Future<void>.value();
          final during = script.duringRoster;
          script.duringRoster = null;
          during?.call();
          if (script.noBots) return const <core.HermesBot>[];
          return const <core.HermesBot>[
            core.HermesBot(name: 'fern', title: 'Fern', chatSessionId: 'bc-1'),
            core.HermesBot(name: 'moss', title: 'Moss'),
          ];
        }),
        core.hermesRoomCapabilitiesProvider.overrideWith(
          (ref) async => script.capabilitiesGone
              ? throw StateError('gone')
              : const core.HermesRoomCapabilities(driver: true),
        ),
        core.hermesRoomsProvider.overrideWith(
          (ref) async => <core.HermesRoom>[
            if (!script.noRooms)
              core.HermesRoom.fromJson(script.state['room'])!,
          ],
        ),
        core.hermesRoomProvider.overrideWith2(
          (roomId) => _ScriptedRoom(roomId, script),
        ),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(_connection.notifier)
        .use(_gateway('https://hermes.example'));
    rooms = HermesRoomsService(container, events);
    addTearDown(rooms.dispose);
  });

  List<HermesRoomView> changes() => <HermesRoomView>[
    for (final e in seen)
      if (e.event == ConduitEvents.hermesRoomsChanged)
        HermesRoomView.fromJson(e.payload),
  ];

  test('an open room reads as the phone projects it', () async {
    script.state = _roomJson(
      working: true,
      activity: [
        {
          'member_id': 'moss',
          'status': 'running',
          'tool': 'web_search',
          'started_at':
              DateTime.now()
                  .subtract(const Duration(seconds: 45))
                  .millisecondsSinceEpoch /
              1000,
        },
      ],
      pending: [
        {
          'kind': 'approval',
          'member_id': 'moss',
          'task_id': 't-9',
          'execution_generation': 1,
          'request_id': 'r-1',
          'approval': {
            'request_id': 'r-1',
            'command': 'ls seeds',
            'choices': ['once', 'deny'],
          },
        },
      ],
    );
    final view = await rooms.watch('w1', 'room-1');
    expect(view.loaded, isTrue);
    expect(view.room!.name, 'Greenhouse crew');
    expect(view.room!.members.map((m) => m.name), ['fern', 'Moss']);
    expect(view.running && view.working && view.room!.needsYou, isTrue);
    expect(view.routingModes, HermesRoomRouting.values);
    expect(view.context!.purpose, 'Plan the spring beds');

    final kinds = view.items.map((i) => i.kind).toList();
    expect(kinds, [
      HermesRoomItemKind.message,
      HermesRoomItemKind.message,
      HermesRoomItemKind.message,
      // Moss took a turn after Fern asked it.
      HermesRoomItemKind.route,
    ]);
    final handoff = view.items.last;
    expect(
      (handoff.route, handoff.lead),
      (HermesRoomRouteKind.handoff, 'fern'),
    );
    expect(handoff.names, ['Moss']);
    final action = view.actions.single;
    expect(action.summary, 'ls seeds');
    expect(action.choices, ['once', 'deny']);
  });

  test('a watched room goes out when it changes, and stops after', () async {
    await rooms.watch('w1', 'room-1');
    final reads = script.reads;
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    expect(changes(), isEmpty, reason: 'nothing changed');

    script.events = [
      ..._log,
      _event(
        5,
        'message.member',
        actor: {'kind': 'member', 'id': 'moss'},
        payload: {'text': 'Shelf is clear.', 'thread_id': 't1'},
      ),
    ];
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    final sent = changes();
    expect(sent, hasLength(1));
    expect(
      sent.single.items
          .lastWhere((i) => i.kind == HermesRoomItemKind.message)
          .text,
      'Shelf is clear.',
    );
    expect(
      seen.lastWhere((e) => e.event == ConduitEvents.hermesRoomsChanged).scope,
      hermesRoomScope('room-1'),
    );
    expect(script.reads, greaterThan(reads));

    rooms.unwatch('w1', 'room-1');
    seen.clear();
    script.events = _log;
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    expect(changes(), isEmpty, reason: 'nobody shows it');
  });

  test('rooms stay while what the gateway can do cannot be read, but not for '
      'another connection', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await rooms.rooms('w1');
    script.state = _roomJson(latest: 7);
    expect((await rooms.rooms('w1')).rooms.single.unread, isTrue);
    script.capabilitiesGone = true;
    var list = await rooms.rooms('w1');
    expect(list.failed, isTrue);
    expect(list.rooms.single.unread, isTrue);
    // As they are now, not as they were listed.
    await rooms.markAllSeen();
    expect((await rooms.rooms('w1')).rooms.single.unread, isFalse);

    final other = _gateway('https://other-hermes.example');
    container.read(_connection.notifier).use(other);
    list = await rooms.rooms('w1');
    expect(list.failed, isTrue);
    expect(list.rooms, isEmpty);

    // Nothing to list is not the same as having no rooms at all.
    script
      ..capabilitiesGone = false
      ..noBots = script.noRooms = true;
    container.invalidate(hermesBotsProvider);
    expect((await rooms.rooms('w1')).available, isFalse);
    script.capabilitiesGone = true;
    expect((await rooms.rooms('w1')).failed, isTrue);
    other.lacksRooms = true;
    expect((await rooms.rooms('w1')).failed, isFalse);
  });

  test('the list marks news since a room was last shown', () async {
    var list = await rooms.rooms('w1');
    expect(list.available && list.canCreate, isTrue);
    expect(list.seatable, ['fern', 'moss']);
    // First listed here: read up to where it is.
    expect(list.rooms.single.unread, isFalse);

    script.state = _roomJson(latest: 7);
    list = await rooms.rooms('w1');
    expect(list.rooms.single.unread, isTrue);

    // Shown: read.
    await rooms.watch('w1', 'room-1');
    rooms.unwatch('w1', 'room-1');
    list = await rooms.rooms('w1');
    expect(list.rooms.single.unread, isFalse);
  });

  test(
    'Mark All as Read reads every room up to what was said, kept at once: '
    'a relaunch straight after finds it read',
    () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(<String, Object?>{
          'desktop_hermes_room_seen_v1': '{"room-1": 4}',
        }),
      );
      addTearDown(PreferencesStore.debugReset);
      final first = HermesRoomsService(container, events);
      addTearDown(first.dispose);
      script.state = _roomJson(latest: 7);
      var list = await first.rooms('w1');
      expect(list.rooms.single.unread, isTrue);

      await first.markAllSeen();
      list = await first.rooms('w1');
      expect(list.rooms.single.unread, isFalse);

      final again = HermesRoomsService(container, events);
      addTearDown(again.dispose);
      list = await again.rooms('w1');
      expect(list.rooms.single.unread, isFalse, reason: 'after a relaunch');
    },
  );

  test(
    'Mark All as Read begun under one connection stops once another is in '
    'use, asking nothing of it',
    () async {
      final persisting = Completer<void>();
      final hold = Completer<void>();
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, key, _) async {
          if (key == 'desktop_hermes_room_seen_v1' && !hold.isCompleted) {
            if (!persisting.isCompleted) persisting.complete();
            await hold.future;
          }
          return null;
        },
      );
      addTearDown(PreferencesStore.debugReset);
      await rooms.rooms('w1');
      script.state = _roomJson(latest: 7);
      await rooms.rooms('w1');

      final marking = rooms.markAllSeen(began: rooms.connection.current);
      await persisting.future;
      container
          .read(_connection.notifier)
          .use(_gateway('https://other.example'));
      _reached.clear();
      hold.complete();

      await expectLater(marking, throwsA(isA<RpcError>()));
      expect(_reached, isNot(contains('other.example')));
    },
  );

  test(
    'Mark All as Read whose marks cannot be kept is refused, and the rooms '
    'keep their dots',
    () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, key, _) async =>
            key == 'desktop_hermes_room_seen_v1' ? false : null,
      );
      addTearDown(PreferencesStore.debugReset);
      await rooms.rooms('w1');
      script.state = _roomJson(latest: 7);
      var list = await rooms.rooms('w1');
      expect(list.rooms.single.unread, isTrue);

      await expectLater(rooms.markAllSeen(), throwsA(isA<RpcError>()));
      list = await rooms.rooms('w1');
      expect(list.rooms.single.unread, isTrue);
    },
  );

  test(
    'Mark All as Read whose marks cannot be kept still keeps a read that was '
    'waiting to be written',
    () {
      fakeAsync((async) {
        final store = InMemoryKeyValueStore();
        var failing = true;
        PreferencesStore.debugOverride(
          store,
          writeInterceptor: (_, key, _) async =>
              key == 'desktop_hermes_room_seen_v1' && failing ? false : null,
        );
        addTearDown(PreferencesStore.debugReset);
        final service = HermesRoomsService(container, events);
        addTearDown(service.dispose);
        // First listed at 4: read up to there, its write waiting.
        service.rooms('w1');
        async.flushMicrotasks();
        script.state = _roomJson(latest: 7);
        service.rooms('w1');
        async.flushMicrotasks();

        Object? refused;
        service.markAllSeen().catchError((Object e) => refused = e);
        async.flushMicrotasks();
        expect(refused, isA<RpcError>());

        failing = false;
        async.elapse(const Duration(seconds: 1));
        expect(
          store.get('desktop_hermes_room_seen_v1'),
          '{"room-1":4}',
          reason: 'the read waiting to be written',
        );
      });
    },
  );

  test(
    'Mark All as Read whose marks cannot be kept leaves a room read while it '
    'waited',
    () async {
      final writing = Completer<void>();
      final fail = Completer<void>();
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, key, _) async {
          if (key != 'desktop_hermes_room_seen_v1' || fail.isCompleted) {
            return null;
          }
          if (!writing.isCompleted) writing.complete();
          await fail.future;
          return false;
        },
      );
      addTearDown(PreferencesStore.debugReset);
      await rooms.rooms('w1');
      script.state = _roomJson(latest: 7);
      await rooms.rooms('w1');

      final marking = rooms.markAllSeen();
      await writing.future;
      // Meanwhile the room is shown, and read up to what is said there now.
      script.state = _roomJson(latest: 8);
      await rooms.watch('w1', 'room-1');
      rooms.unwatch('w1', 'room-1');
      fail.complete();
      await expectLater(marking, throwsA(isA<RpcError>()));

      final list = await rooms.rooms('w1');
      expect(list.rooms.single.unread, isFalse, reason: 'read while it waited');
    },
  );

  test(
    'Mark All as Read whose marks cannot be kept keeps a room only as far '
    'as it was read while it waited',
    () async {
      final writing = Completer<void>();
      final fail = Completer<void>();
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore(),
        writeInterceptor: (_, key, _) async {
          if (key != 'desktop_hermes_room_seen_v1' || fail.isCompleted) {
            return null;
          }
          if (!writing.isCompleted) writing.complete();
          await fail.future;
          return false;
        },
      );
      addTearDown(PreferencesStore.debugReset);
      await rooms.rooms('w1');
      script.state = _roomJson(latest: 7);
      await rooms.rooms('w1');

      final marking = rooms.markAllSeen();
      await writing.future;
      // An older read lands meanwhile: up to 5 of the 7.
      script.state = _roomJson(latest: 5);
      await rooms.watch('w1', 'room-1');
      rooms.unwatch('w1', 'room-1');
      script.state = _roomJson(latest: 7);
      fail.complete();
      await expectLater(marking, throwsA(isA<RpcError>()));

      final list = await rooms.rooms('w1');
      expect(list.rooms.single.unread, isTrue, reason: '6 and 7 were not read');
    },
  );

  test('a read kept after Mark All as Read was refused is written, though '
      'nothing was waiting to be', () {
    fakeAsync((async) {
      final store = InMemoryKeyValueStore();
      Completer<void>? held;
      PreferencesStore.debugOverride(
        store,
        writeInterceptor: (_, key, _) async {
          final gate = held;
          if (key != 'desktop_hermes_room_seen_v1' || gate == null) {
            return null;
          }
          await gate.future;
          return false;
        },
      );
      addTearDown(PreferencesStore.debugReset);
      final service = HermesRoomsService(container, events);
      addTearDown(service.dispose);
      // Read up to 4, and written.
      service.rooms('w1');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      script.state = _roomJson(latest: 7);
      service.rooms('w1');
      async.flushMicrotasks();

      final gate = held = Completer<void>();
      Object? refused;
      service.markAllSeen().catchError((Object e) => refused = e);
      async.flushMicrotasks();
      // Read up to 5 of the 7 while the write waits.
      script.state = _roomJson(latest: 5);
      service.watch('w1', 'room-1');
      async.flushMicrotasks();
      service.unwatch('w1', 'room-1');
      held = null;
      gate.complete();
      async.flushMicrotasks();
      expect(refused, isA<RpcError>());

      async.elapse(const Duration(seconds: 1));
      expect(
        store.get('desktop_hermes_room_seen_v1'),
        '{"room-1":5}',
        reason: 'a relaunch finds the room read up to 5',
      );
    });
  });

  test("two windows' Mark All as Read: the second runs after the first, so a "
      'refused first cannot undo what the second kept', () {
    fakeAsync((async) {
      final store = InMemoryKeyValueStore();
      Completer<void>? held;
      PreferencesStore.debugOverride(
        store,
        writeInterceptor: (_, key, _) async {
          final gate = held;
          if (key != 'desktop_hermes_room_seen_v1' || gate == null) {
            return null;
          }
          held = null;
          await gate.future;
          return false;
        },
      );
      addTearDown(PreferencesStore.debugReset);
      final service = HermesRoomsService(container, events);
      addTearDown(service.dispose);
      service.rooms('w1');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      script.state = _roomJson(latest: 7);
      service.rooms('w1');
      async.flushMicrotasks();

      // The first window's write is held, then refused.
      final gate = held = Completer<void>();
      Object? first;
      service.markAllSeen().catchError((Object e) => first = e);
      async.flushMicrotasks();
      // A read to 5 meanwhile, then the second window marks all read.
      script.state = _roomJson(latest: 5);
      service.watch('w1', 'room-1');
      async.flushMicrotasks();
      service.unwatch('w1', 'room-1');
      script.state = _roomJson(latest: 7);
      var second = false;
      service.markAllSeen().then((_) => second = true);
      async.flushMicrotasks();
      gate.complete();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      expect(first, isA<RpcError>());
      expect(second, isTrue, reason: "the second window's write is kept");

      late HermesRooms list;
      service.rooms('w1').then((l) => list = l);
      async.flushMicrotasks();
      expect(list.rooms.single.unread, isFalse);
      expect(store.get('desktop_hermes_room_seen_v1'), '{"room-1":7}');
    });
  });

  /// The phone's room page reads the room itself, through the shared
  /// container, and names it in `hermesOpenRoomProvider`: no window watches it.
  test('the room the app shows is read for its row', () async {
    var list = await rooms.rooms('w1');
    script.state = _roomJson(latest: 7, working: true);
    list = await rooms.rooms('w1');
    expect(list.rooms.single.unread, isTrue);

    container.read(core.hermesOpenRoomProvider.notifier).set('room-1');
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    list = await rooms.rooms('w1');
    expect(list.rooms.single.unread, isFalse, reason: 'read where it shows');
    expect(list.rooms.single.working, isTrue);
    expect(changes(), isEmpty, reason: 'no window shows it');

    // Left while its bots work: read until they stop, as a window's room.
    container.read(core.hermesOpenRoomProvider.notifier).clear('room-1');
    script.state = _roomJson(latest: 7);
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    list = await rooms.rooms('w1');
    expect(list.rooms.single.working, isFalse);
    expect(list.rooms.single.unread, isFalse);
  });

  /// Its page hidden behind another destination, the room is no longer the
  /// app's: its bots' work is followed every five seconds until they stop.
  test('the room the app stops showing is read until its bots stop', () {
    fakeAsync((async) {
      script.state = _roomJson(working: true);
      final openRoom = container.read(core.hermesOpenRoomProvider.notifier);
      openRoom.set('room-1');
      container.read(core.hermesRoomProvider('room-1').notifier).refresh();
      async.flushMicrotasks();
      final read = script.reads;
      async.elapse(kHermesRoomLingerInterval * 2);
      expect(script.reads, read, reason: 'the page reads it, not the service');

      openRoom.clear('room-1');
      async.flushMicrotasks();
      async.elapse(kHermesRoomLingerInterval);
      async.flushMicrotasks();
      expect(script.reads, read + 1, reason: 'read while its bots work');

      script.state = _roomJson();
      async.elapse(kHermesRoomLingerInterval);
      async.flushMicrotasks();
      final stopped = script.reads;
      async.elapse(kHermesRoomLingerInterval * 3);
      async.flushMicrotasks();
      expect(script.reads, stopped, reason: 'not once they stop');
    });
  });

  /// The page stays mounted across a switch away and back (or an identity
  /// edit), and names the same room throughout.
  test('the room the app shows stays read after a new client', () async {
    container.read(core.hermesOpenRoomProvider.notifier).set('room-1');
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();

    container.read(_connection.notifier).use(null);
    await _sent();
    container
        .read(_connection.notifier)
        .use(_gateway('https://hermes.example'));
    await _sent();
    var list = await rooms.rooms('w1');
    script.state = _roomJson(latest: 7, working: true);
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    list = await rooms.rooms('w1');
    expect(list.rooms.single.unread, isFalse, reason: 'read where it shows');
    expect(list.rooms.single.working, isTrue);
  });

  test('a window that stops following the list is read for no more', () {
    fakeAsync((async) {
      var reads = 0;
      final counted = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith(
            (ref) => ref.watch(_connection),
          ),
          hermesBotsProvider.overrideWith(
            (ref) async => const <core.HermesBot>[],
          ),
          core.hermesRoomCapabilitiesProvider.overrideWith(
            (ref) async => const core.HermesRoomCapabilities(driver: true),
          ),
          core.hermesRoomsProvider.overrideWith((ref) async {
            reads++;
            return <core.HermesRoom>[
              core.HermesRoom.fromJson(script.state['room'])!,
            ];
          }),
        ],
      );
      addTearDown(counted.dispose);
      counted
          .read(_connection.notifier)
          .use(_gateway('https://hermes.example'));
      final service = HermesRoomsService(counted, events);
      addTearDown(service.dispose);

      service.rooms('w1');
      async.flushMicrotasks();
      final listed = reads;
      async.elapse(kHermesRoomListInterval);
      async.flushMicrotasks();
      expect(reads, listed + 1, reason: 'followed while listed');

      service.unlist('w1');
      async.elapse(kHermesRoomListInterval * 3);
      async.flushMicrotasks();
      expect(reads, listed + 1, reason: 'no reads once unlisted');
    });
  });

  test('a room left while its bots work stays read until they stop', () async {
    script.state = _roomJson(working: true);
    await rooms.watch('w1', 'room-1');
    final list = await rooms.rooms('w1');
    expect(list.rooms.single.working, isTrue);
    rooms.unwatch('w1', 'room-1');

    script.state = _roomJson();
    await container.read(core.hermesRoomProvider('room-1').notifier).refresh();
    await _sent();
    final updates = <HermesRooms>[
      for (final e in seen)
        if (e.event == ConduitEvents.hermesRoomsListChanged)
          HermesRooms.fromJson(e.payload),
    ];
    expect(updates.last.rooms.single.working, isFalse);
  });

  test('sending says whether Hermes has the words', () async {
    await rooms.watch('w1', 'room-1');
    var result = await rooms.send(
      const HermesRoomMessage(roomId: 'room-1', text: ' @fern hi '),
    );
    expect(result.sent, isTrue);
    expect(script.sent, ['@fern hi']);

    script.sendError = const HermesDesktopRpcException(
      'room_busy',
      code: 4111,
      data: {'admitted': false, 'detail': 'The room is closing.'},
    );
    result = await rooms.send(
      const HermesRoomMessage(roomId: 'room-1', text: 'again'),
    );
    expect(
      (result.sent, result.refused, result.detail),
      (false, true, 'The room is closing.'),
    );

    script.sendError = TimeoutException('no answer');
    result = await rooms.send(
      const HermesRoomMessage(roomId: 'room-1', text: 'again'),
    );
    expect((result.sent, result.refused), (false, false));
  });

  test('actions run on the room, open or not', () async {
    expect((await rooms.stop('room-1')).stopped, 2);
    final renamed = await rooms.rename(
      const HermesRoomRename(roomId: 'room-1', name: 'Seed swap'),
    );
    expect(renamed.name, 'Seed swap');

    script.state = _roomJson(
      pending: [
        {
          'kind': 'retry',
          'member_id': 'moss',
          'task_id': 't-3',
          'execution_generation': 2,
        },
      ],
    );
    await rooms.watch('w1', 'room-1');
    await rooms.answer(
      const HermesRoomAnswer(
        roomId: 'room-1',
        taskId: 't-3',
        executionGeneration: 2,
      ),
    );
    expect(script.answers, ['t-3:null']);
    await expectLater(
      rooms.answer(
        const HermesRoomAnswer(
          roomId: 'room-1',
          taskId: 'gone',
          executionGeneration: 1,
        ),
      ),
      throwsA(
        isA<RpcError>().having((e) => e.code, 'code', 'resource.conflict'),
      ),
    );
  });

  test('a new room needs a name and two to six bots', () async {
    for (final bad in <HermesRoomCreate>[
      const HermesRoomCreate(name: ' ', bots: ['fern', 'moss']),
      const HermesRoomCreate(name: 'Solo', bots: ['fern']),
      const HermesRoomCreate(
        name: 'Crowd',
        bots: ['a', 'b', 'c', 'd', 'e', 'f', 'g'],
      ),
    ]) {
      await expectLater(
        rooms.create(bad),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', 'rpc.invalidParams'),
        ),
      );
    }
    // A bot no longer listed: no room with fewer members than picked.
    await expectLater(
      rooms.create(
        const HermesRoomCreate(name: 'Crew', bots: ['fern', 'reed']),
      ),
      throwsA(
        isA<RpcError>().having((e) => e.code, 'code', 'resource.conflict'),
      ),
    );
  });

  test('a bot\'s chat is the bot\'s', () async {
    await rooms.bots();
    expect(rooms.botOf('bc-1')!.title, 'Fern');
    expect(rooms.botMetadataOf('bc-1')['hermesBotTitle'], 'Fern');
    expect(rooms.botOf('other'), isNull);
    expect(rooms.botMetadataOf('other'), isEmpty);
    final listed = await rooms.bots();
    expect(listed.available, isTrue);
    expect(listed.bots.map((b) => (b.name, b.sessionId)), [
      ('fern', 'bc-1'),
      ('moss', null),
    ]);
  });

  test('a canonical_session roster row matches botOf and botDto before open', () async {
    final canonicalBot = core.HermesBot.fromJson({
      'name': 'fern',
      'ui_meta': {
        'hermes-bots': {'title': 'Fern'},
      },
      'canonical_session': {
        'id': 'bc-root',
        'resolved_id': 'bc-tip-4',
        'preview': 'Latest canonical reply',
        'last_active': 1767225600,
      },
    })!;
    final canonicalContainer = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_connection)),
        hermesBotsProvider.overrideWith((ref) async => [canonicalBot]),
      ],
    );
    addTearDown(canonicalContainer.dispose);
    canonicalContainer
        .read(_connection.notifier)
        .use(_gateway('https://hermes.example'));
    final canonicalRooms = HermesRoomsService(canonicalContainer, events);
    addTearDown(canonicalRooms.dispose);

    final listed = await canonicalRooms.bots();
    expect(listed.bots.single.sessionId, 'bc-tip-4');
    // Every id the gateway names the Bot Chat by: a chat under either is
    // this bot's, as the phone's tint reads it.
    expect(listed.bots.single.sessionIds.toSet(), {'bc-root', 'bc-tip-4'});
    expect(canonicalRooms.botOf('bc-tip-4')?.title, 'Fern');
    expect(canonicalRooms.botOf('bc-root')?.title, 'Fern');
    expect(canonicalRooms.botMetadataOf('bc-tip-4')['hermesBotTitle'], 'Fern');
    expect(canonicalRooms.botMetadataOf('bc-root')['hermesBotTitle'], 'Fern');
  });

  test('a roster that could not be read is an error, not no bots, and is '
      'read anew to open one', () async {
    var reads = 0;
    final failing = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_connection)),
        hermesBotsProvider.overrideWith((ref) async {
          reads++;
          throw const HermesDesktopRpcException('gone', disconnected: true);
        }),
      ],
      retry: (_, _) => null,
    );
    addTearDown(failing.dispose);
    final gateway = _gateway('https://hermes.example');
    failing.read(_connection.notifier).use(gateway);
    final service = HermesRoomsService(failing, events);
    addTearDown(service.dispose);
    final hermes = HermesService(failing, events: events);
    addTearDown(hermes.dispose);
    final unreachable = throwsA(
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.connectionFailed,
      ),
    );

    await expectLater(service.bots(), unreachable);
    final before = reads;
    await expectLater(service.openBot('fern', hermes), unreachable);
    expect(reads, greaterThan(before));
    gateway.lacksBots = true;
    expect((await service.bots()).available, isFalse);
  });

  // Hermes names a chat during its turn: the windows read the list and the
  // chat again once the list has the new title.
  test('a title Hermes gives a session reaches its windows', () async {
    final titles = StreamController<({String sessionId, String title})>();
    addTearDown(titles.close);
    var listed = 'Is the tide out?';
    final titled = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(null),
        hermesSessionTitleChangesProvider.overrideWith((ref) => titles.stream),
        hermesSessionsProvider.overrideWith(
          () => _ListedSessions(() => listed),
        ),
      ],
    );
    addTearDown(titled.dispose);
    final hermes = HermesService(titled, events: events);
    addTearDown(hermes.dispose);
    await titled.read(hermesSessionsProvider.future);
    seen.clear();

    // The chat's notice is the last thing told.
    final told = Completer<void>();
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEvents.chatsChanged && !told.isCompleted) {
          told.complete();
        }
      }),
    );

    listed = 'Tide pool survey';
    titled.invalidate(hermesSessionsProvider);
    titles.add((sessionId: 's-1', title: 'Tide pool survey'));
    await told.future;

    expect(
      seen.map((e) => e.event),
      containsAll(<String>[
        ConduitEvents.hermesChanged,
        ConduitEvents.chatsChanged,
      ]),
    );
    final chat = seen.firstWhere((e) => e.event == ConduitEvents.chatsChanged);
    expect(ChatsChanged.fromJson(chat.payload).chatId, 'local:hermes_s-1');
    expect(await hermes.titleOf('s-1'), 'Tide pool survey');
  });

  test('openBot surfaces gateway RPC refusal detail and omits detail on disconnect', () async {
    final hermes = HermesService(container, events: events);
    addTearDown(hermes.dispose);

    final failingGateway = _scriptedBotGateway(
      resumeError: const {
        'code': 4001,
        'message': 'profile_mismatch',
        'data': {'reason': 'profile_mismatch'},
      },
    );
    container.read(_connection.notifier).use(failingGateway);

    await expectLater(
      rooms.openBot('fern', hermes),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having(
              (e) => e.args['detail'],
              'detail',
              'profile_mismatch (4001)',
            ),
      ),
    );

    final disconnectedGateway = _scriptedBotGateway(closeOnResume: true);
    container.read(_connection.notifier).use(disconnectedGateway);

    await expectLater(
      rooms.openBot('fern', hermes),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.connectionFailed)
            .having((e) => e.args['detail'], 'detail', isNull),
      ),
    );
  });

  test('a connection has its own name, and a request under the last one is '
      'refused', () {
    final key = HermesConnectionKey(container);
    addTearDown(key.dispose);
    final first = key.current;
    expect(key.current, first, reason: 'the same connection keeps its name');
    key.require(first);
    key.require(null);

    container
        .read(_connection.notifier)
        .use(_gateway('https://other-hermes.example'));
    final second = key.current;
    expect(second, isNot(first));
    for (final check in <void Function()>[
      () => key.require(first),
      () => key.stillCurrent(first),
    ]) {
      expect(
        check,
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
              .having((e) => e.args['connection'], 'connection', first),
        ),
      );
    }
    key.require(second);
    // Another daemon run never names a connection as this one did.
    expect(second.split(':').first, isNotEmpty);
  });

  group('a room request belongs to the connection it was asked under', () {
    final expired = throwsA(
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.sessionExpired,
      ),
    );
    void switchConnection() => container
        .read(_connection.notifier)
        .use(_gateway('https://hermes-b.example'));

    test('an action begun before a connection edit is not done on the next '
        'one, even when the edit lands during its first read', () async {
      final began = rooms.connection.current;
      script.duringRead = switchConnection;
      await expectLater(
        rooms.send(
          HermesRoomMessage(roomId: 'room-1', text: 'hello', connection: began),
        ),
        expired,
      );
      expect(script.sent, isEmpty);
    });

    test('a request named for the last connection is refused before it '
        'reads or sends anything', () async {
      final last = rooms.connection.current;
      switchConnection();
      final reads = script.reads;
      for (final request in <Future<Object?> Function()>[
        () => rooms.watch('w1', 'room-1', connection: last),
        () => rooms.send(
          HermesRoomMessage(roomId: 'room-1', text: 'hi', connection: last),
        ),
        () => rooms.stop('room-1', connection: last),
        () => rooms.continueDiscussion(
          HermesRoomContinue(
            roomId: 'room-1',
            discussionEventId: 'user:d1',
            connection: last,
          ),
        ),
        () => rooms.answer(
          HermesRoomAnswer(
            roomId: 'room-1',
            taskId: 't-3',
            executionGeneration: 2,
            connection: last,
          ),
        ),
        () => rooms.rename(
          HermesRoomRename(
            roomId: 'room-1',
            name: 'Seed swap',
            connection: last,
          ),
        ),
        () => rooms.saveContext(
          HermesRoomContextEdit(
            roomId: 'room-1',
            context: const HermesRoomContextDto(purpose: 'Beds'),
            connection: last,
          ),
        ),
        () => rooms.disband('room-1', connection: last),
        () => rooms.create(
          HermesRoomCreate(
            name: 'Crew',
            bots: const ['fern', 'moss'],
            connection: last,
          ),
        ),
        () => rooms.avatar('fern', connection: last),
      ]) {
        await expectLater(request(), expired);
      }
      expect(script.reads, reads);
      expect(script.sent, isEmpty);
      expect(script.stops, 0);
      expect(_reached, isEmpty);
    });

    test('a room is not made on the last gateway with bots checked on the '
        'next one', () async {
      container
          .read(_connection.notifier)
          .use(_gateway('https://hermes-a.example'));
      // The roster read made for the new room sees the edit happen.
      script.duringRoster = switchConnection;
      await expectLater(
        rooms.create(
          HermesRoomCreate(
            name: 'Crew',
            bots: const ['fern', 'moss'],
            connection: rooms.connection.current,
          ),
        ),
        expired,
      );
      expect(_reached, isNot(contains('hermes-a.example')));
    });

    test('views and lists say which connection they were read on', () async {
      final first = rooms.connection.current;
      expect((await rooms.watch('w1', 'room-1')).connection, first);
      expect((await rooms.rooms('w1')).connection, first);
      expect((await rooms.bots()).connection, first);
      switchConnection();
      final second = rooms.connection.current;
      expect(second, isNot(first));
      expect((await rooms.rooms('w1')).connection, second);
    });
  });

  group('words Hermes may have stay with their room until settled', () {
    test('after the room is left', () async {
      await rooms.watch('w1', 'room-1');
      script.sendError = TimeoutException('no answer');
      final result = await rooms.send(
        const HermesRoomMessage(roomId: 'room-1', text: 'hello'),
      );
      expect((result.sent, result.refused), (false, false));
      rooms.unwatch('w1', 'room-1');
      await container.pump();
      final view = await rooms.watch('w1', 'room-1');
      expect(view.unsentText, 'hello');
    });

    test('when the room is left while they are being sent', () async {
      await rooms.watch('w1', 'room-1');
      script.sendError = TimeoutException('no answer');
      script.sendGate = Completer<void>();
      final sending = rooms.send(
        const HermesRoomMessage(roomId: 'room-1', text: 'hello'),
      );
      rooms.unwatch('w1', 'room-1');
      await container.pump();
      script.sendGate!.complete();
      await sending;
      await container.pump();
      final view = await rooms.watch('w1', 'room-1');
      expect(view.unsentText, 'hello');
    });

    test('and go once the room settles them', () async {
      await rooms.watch('w1', 'room-1');
      script.sendError = TimeoutException('no answer');
      await rooms.send(
        const HermesRoomMessage(roomId: 'room-1', text: 'hello'),
      );
      rooms.unwatch('w1', 'room-1');
      await container.pump();
      // The log shows them: the room lets them go, and is let go itself.
      final controller = container.read(
        core.hermesRoomProvider('room-1').notifier,
      );
      controller.state = controller.state.copyWith(unsentText: null);
      await container.pump();
      expect(
        container.read(core.hermesRoomProvider('room-1').notifier),
        isNot(same(controller)),
      );
    });
  });
}
