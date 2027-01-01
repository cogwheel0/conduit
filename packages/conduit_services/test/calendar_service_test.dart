@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

const _ava = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'admin',
);

/// `calendar.*` over one signed-in account whose server answers from memory.
void main() {
  late _Api api;

  setUp(() => api = _Api());
  tearDown(() => api.dispose());

  ProviderContainer container({
    User user = _ava,
    FutureOr<Map<String, dynamic>> Function()? permissions,
    bool asksServer = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => user),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        backendConfigProvider.overrideWith(_Config.new),
        if (!asksServer)
          userPermissionsProvider.overrideWith(
            (ref) async => await permissions?.call() ?? const {},
          ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test(
    'calendar.changed starts with the first agenda result and skips rereads',
    () async {
      final c = container();
      await c.read(activeServerProvider.future);
      final events = EventBus();
      final seen = <String>[];
      events.attach('window', (event) => seen.add(event.event));
      final service = CalendarService(c, events: events);
      addTearDown(service.dispose);
      await c.pump();
      expect(seen, isEmpty);
      await service.agenda(const CalendarAgendaQuery());
      expect(seen, [ConduitEvents.calendarChanged]);
      await service.agenda(const CalendarAgendaQuery());
      expect(seen, hasLength(1));
    },
  );

  for (final (name, permissions, failure) in [
    (
      'could not be read is a failed read',
      () => throw StateError('away'),
      isNot(anyOf(isNull, 'unavailable')),
    ),
    (
      'is not given is a refusal',
      () => const <String, dynamic>{},
      'unavailable',
    ),
  ]) {
    test('a right to the calendar that $name', () async {
      final c = container(
        user: _ava.copyWith(role: 'user'),
        permissions: permissions,
      );
      await c.read(activeServerProvider.future);
      final service = CalendarService(c);
      addTearDown(service.dispose);
      final agenda = await service.agenda(const CalendarAgendaQuery());
      expect(agenda.failure, failure);
    });
  }

  test(
    'an invitation answered with no, which leaves the agenda, can be answered '
    'again',
    () async {
      final c = container();
      await c.read(activeServerProvider.future);
      final service = CalendarService(c);
      addTearDown(service.dispose);
      api.invited = true;
      final key = (await service.agenda(const CalendarAgendaQuery()))
          .days
          .expand((day) => day.items)
          .first
          .key;
      for (final answer in ['declined', 'accepted']) {
        final event = await service.respond(
          CalendarRsvpEdit(key: key, answer: answer),
        );
        expect(event.item.answer, answer);
      }
      expect(api.answers, [CalendarRsvp.declined, CalendarRsvp.accepted]);
      await expectLater(
        service.respond(
          const CalendarRsvpEdit(key: 'another', answer: 'accepted'),
        ),
        throwsA(isA<RpcError>()),
      );
    },
  );

  test('rights refused with an error are no missing or refused calendar', () async {
    for (final status in [403, 404]) {
      final c = container(
        user: _ava.copyWith(role: 'user'),
        permissions: () => throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.badResponse,
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: status,
          ),
        ),
      );
      await c.read(activeServerProvider.future);
      final service = CalendarService(c);
      addTearDown(service.dispose);
      await expectLater(
        service.createCalendar(const CalendarCreate(name: 'Tides')),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.serverError)
              .having((e) => e.args, 'args', isEmpty),
        ),
      );
    }
  });

  test('a no is asked for once more when it is two minutes old', () {
    fakeAsync((async) {
      final c = container(
        user: _ava.copyWith(role: 'user'),
        asksServer: true,
      );
      final service = CalendarService(c);
      String? failure() {
        String? told;
        unawaited(
          service
              .agenda(const CalendarAgendaQuery())
              .then((agenda) => told = agenda.failure ?? 'none'),
        );
        async.elapse(const Duration(seconds: 1));
        return told;
      }

      expect(failure(), 'unavailable');
      api.rights = const {
        'features': {'calendar': true},
      };
      async.elapse(const Duration(minutes: 1));
      expect(failure(), 'unavailable');
      expect(api.rightsRead, 1);
      async.elapse(const Duration(minutes: 1));
      expect(failure(), 'none');
      expect(api.rightsRead, 2);
      service.dispose();
    });
  });

  test(
    "a saved event's editor saves later edits to it, not as another event",
    () async {
      final c = container();
      await c.read(activeServerProvider.future);
      final service = CalendarService(c);
      addTearDown(service.dispose);
      final editor = await service.editor(const CalendarEditorOpen());
      final first = editor.fields.copyWith(title: 'Seed swap');
      final saved = await service.save(
        CalendarDraftEdit(token: editor.token, fields: first),
      );
      expect(saved.saved, isTrue, reason: '${saved.issues}');
      // Words typed while that save was out go next, to the same event.
      final again = await service.save(
        CalendarDraftEdit(
          token: editor.token,
          fields: first.copyWith(location: 'The allotment shed'),
        ),
      );
      expect(again.saved, isTrue, reason: '${again.issues}');
      expect(api.created, 1, reason: 'the event was made twice');
      expect(api.updated, ['e1']);
    },
  );

  group('a new event', () {
    late CalendarService service;
    late Completer<void> creating;
    late CalendarEditor form;
    final tomorrow = DateTime.now().add(const Duration(days: 1));

    /// "Seed swap", saved and not answered yet.
    Future<Future<Object?>> saved() async {
      final c = container();
      await c.read(activeServerProvider.future);
      service = CalendarService(c);
      addTearDown(service.dispose);
      await service.agenda(const CalendarAgendaQuery());
      creating = api.holdCreates = Completer<void>();
      form = await service.editor(
        CalendarEditorOpen(
          day: CalendarWallTime(
            year: tomorrow.year,
            month: tomorrow.month,
            day: tomorrow.day,
          ),
        ),
      );
      return _save(service, form, title: 'Seed swap');
    }

    Future<List<CalendarItemDto>> listed() async => [
      for (final day
          in (await service.agenda(const CalendarAgendaQuery())).days)
        ...day.items,
    ];

    Matcher notMade(String key) => isA<RpcError>()
        .having((e) => e.args['notMade'], 'notMade', key)
        .having((e) => e.args['status'], 'status', '422');

    test('is in the agenda before the server has it, and gone once refused; '
        'saved again from its form, it is made once', () async {
      final save = await saved();
      final item = (await listed()).single;
      expect(item.title, 'Seed swap');
      expect(item.editable, isTrue);

      creating.completeError(_refused);
      expect(await save, notMade(item.key));
      expect(await listed(), isEmpty);
      await expectLater(
        service.event(CalendarItemRef(key: item.key)),
        throwsA(isA<RpcError>()),
      );

      api.holdCreates = null;
      final again = await _save(service, form, title: 'Seed fair');
      expect((again! as CalendarDraftState).saved, isTrue);
      expect(api.created, 2);
    });

    test('that was changed meanwhile is told of once, with the last change, '
        'and is made from there', () async {
      final save = await saved();
      final key = (await listed()).single.key;
      final changes = <(CalendarEditor, Future<Object?>)>[];
      for (final title in ['Seed fair', 'Plant swap']) {
        final editor = await service.editor(CalendarEditorOpen(key: key));
        changes.add((editor, _save(service, editor, title: title)));
        await pumpEventQueue();
        expect((await service.event(CalendarItemRef(key: key))).item.title, title);
      }

      creating.completeError(_refused);
      for (final silent in [save, changes.first.$2]) {
        expect((await silent)! as CalendarDraftState, isA<CalendarDraftState>());
      }
      expect(await changes.last.$2, notMade(key));
      await expectLater(
        service.event(CalendarItemRef(key: key)),
        throwsA(isA<RpcError>()),
      );

      api.holdCreates = null;
      await _save(service, changes.last.$1, title: 'Plant swap');
      expect(api.created, 2);
      expect(api.updated, isEmpty);
    });

    test('that was deleted meanwhile is not told of', () async {
      final save = await saved();
      final key = (await listed()).single.key;
      final delete = service.deleteEvent(CalendarItemRef(key: key));
      await pumpEventQueue();
      creating.completeError(_refused);
      expect((await save)! as CalendarDraftState, isA<CalendarDraftState>());
      await delete;
      expect(await listed(), isEmpty);
    });
  });

  test('an event opened in the days it was moved to is where it was once that is '
      'refused, and can be edited', () async {
    final c = container();
    await c.read(activeServerProvider.future);
    final service = CalendarService(c);
    addTearDown(service.dispose);
    final start = DateTime.now().add(const Duration(hours: 2));
    api.mine = start;
    const ref = CalendarItemRef(key: 'e1|');
    final before = (await service.event(ref)).item;
    final editor = await service.editor(const CalendarEditorOpen(key: 'e1|'));
    final days = (await service.agenda(const CalendarAgendaQuery())).dayCount;
    final there = start.add(Duration(days: days));
    final refused = api.holdUpdates = Completer<void>();
    final save = expectLater(
      service.save(
        CalendarDraftEdit(
          token: editor.token,
          fields: editor.fields.copyWith(
            start: CalendarWallTime(
              year: there.year,
              month: there.month,
              day: there.day,
              hour: there.hour,
            ),
            end: null,
          ),
        ),
      ),
      throwsA(isA<RpcError>()),
    );
    await pumpEventQueue();
    // As stored, it isn't there.
    api.mine = null;
    await service.agenda(const CalendarAgendaQuery(shift: 1));
    expect((await service.event(ref)).item.start, isNot(before.start));

    refused.completeError(StateError('no'));
    await save;
    api.mine = start;
    api.listed = false;
    for (var read = 0; read < 2; read++) {
      expect((await service.event(ref)).item.start, before.start);
    }
    final again = await service.editor(const CalendarEditorOpen(key: 'e1|'));
    expect(again.fields.start, before.start);
    // Back, its name refused, and then moved by somebody else: not there any more.
    api.listed = true;
    await service.agenda(const CalendarAgendaQuery(today: true));
    final naming = api.holdUpdates = Completer<void>();
    final name = expectLater(
      service.save(
        CalendarDraftEdit(
          token: again.token,
          fields: again.fields.copyWith(title: 'Seed fair'),
        ),
      ),
      throwsA(isA<RpcError>()),
    );
    await pumpEventQueue();
    expect((await service.event(ref)).item.title, 'Seed fair');
    naming.completeError(StateError('no'));
    await name;
    expect((await service.event(ref)).item.title, 'Seed swap');
    api.listed = false;
    await service.agenda(const CalendarAgendaQuery(refresh: true));
    await expectLater(service.event(ref), throwsA(isA<RpcError>()));
    // One that was never there isn't found either.
    await expectLater(
      service.event(const CalendarItemRef(key: 'e9|')),
      throwsA(isA<RpcError>()),
    );
  });
}

/// What comes of a save: its state, or what it was refused with.
Future<Object?> _save(
  CalendarService service,
  CalendarEditor editor, {
  required String title,
}) => service
    .save(
      CalendarDraftEdit(
        token: editor.token,
        fields: editor.fields.copyWith(title: title),
      ),
    )
    .then<Object?>((state) => state, onError: (Object error) => error);

final _refused = DioException.badResponse(
  statusCode: 422,
  requestOptions: RequestOptions(),
  response: Response<Object?>(
    requestOptions: RequestOptions(),
    statusCode: 422,
  ),
);

/// The account's server, answered from memory.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  var rights = const <String, dynamic>{};
  var rightsRead = 0;

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    rightsRead++;
    return rights;
  }

  var created = 0;
  Completer<void>? holdCreates;

  /// Whether the agenda has an event of somebody else's, until it is declined.
  bool invited = false;
  final answers = <CalendarRsvp>[];

  @override
  Future<CalendarRsvp> rsvpCalendarEvent(
    String eventId,
    CalendarRsvp status, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    answers.add(status);
    invited = status != CalendarRsvp.declined;
    return status;
  }
  final updated = <String>[];

  static final _garden = CalendarModel.tryFromJson(const {
    'id': 'garden',
    'user_id': 'user-1',
    'name': 'Garden',
    'color': '#3366ff',
    'is_default': true,
    'is_system': false,
    'access_grants': <Object?>[],
    'created_at': 1790000000000000000,
    'updated_at': 1790000000000000000,
  })!;

  /// When the account's own event starts, and whether the agenda has it.
  DateTime? mine;
  bool listed = true;
  Completer<void>? holdUpdates;

  @override
  Future<CalendarEventModel> getCalendarEvent(
    String eventId, {
    required ApiAuthSnapshot authSnapshot,
  }) async => _event('Seed swap', start: mine);

  static CalendarEventModel _event(String title, {DateTime? start}) =>
      CalendarEventModel.tryFromJson({
        'id': 'e1',
        'calendar_id': 'garden',
        'user_id': 'user-1',
        'title': title,
        'start_at': start == null
            ? 1791320967123456789
            : start.microsecondsSinceEpoch * 1000,
        'end_at': start == null ? 1791320967123456789 + 3600000000000 : null,
        'all_day': false,
        'rrule': null,
        'instance_id': null,
        'attendees': <Object?>[],
        'created_at': 1,
        'updated_at': 1,
      })!;

  @override
  Future<List<CalendarModel>> getCalendars({
    required ApiAuthSnapshot authSnapshot,
  }) async => [_garden];

  @override
  Future<Set<String>> getCalendarMemberGroupIds({
    required ApiAuthSnapshot authSnapshot,
  }) async => const <String>{};

  @override
  Future<List<CalendarAgendaItem>> getCalendarEvents({
    required String startIso,
    required String endIso,
    Iterable<String>? calendarIds,
    required ApiAuthSnapshot authSnapshot,
  }) async => [
    if (mine case final start? when listed) _event('Seed swap', start: start),
    if (invited)
      CalendarEventModel.tryFromJson({
        'id': 'e2',
        'calendar_id': 'theirs',
        'user_id': 'user-2',
        'title': 'Seed swap',
        'start_at':
            DateTime.now()
                .add(const Duration(hours: 2))
                .microsecondsSinceEpoch *
            1000,
        'end_at': null,
        'all_day': false,
        'rrule': null,
        'instance_id': null,
        'attendees': [
          {
            'id': 'x',
            'event_id': 'e2',
            'user_id': 'user-1',
            'status': 'pending',
            'created_at': 1,
            'updated_at': 1,
          },
        ],
        'created_at': 1,
        'updated_at': 1,
      })!,
  ];

  @override
  Future<CalendarEventModel> createCalendarEvent(
    CalendarEventForm form, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    created++;
    await holdCreates?.future;
    return _event(form.title);
  }

  @override
  Future<CalendarEventModel> updateCalendarEvent(
    String eventId,
    CalendarEventUpdate update, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    updated.add(eventId);
    await holdUpdates?.future;
    return _event('Seed swap');
  }
}

final class _Config extends BackendConfigNotifier {
  @override
  Future<void> refresh({bool firstWillDo = false}) async {}

  @override
  Future<BackendConfig?> build() async =>
      const BackendConfig(serverId: 'server', enableCalendar: true);
}
