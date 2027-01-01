part of 'calendar_mutation_owner_test.dart';

void _newEvent() {
  group('a new event', () {
    late _Session session;
    late CalendarAgenda calendar;
    late CalendarOwner owner;
    late List<Completer<({int status, bool made})>> words;
    const made = (status: 200, made: true);
    const refused = (status: 422, made: false);

    setUp(() async {
      session = await _Session.start();
      addTearDown(session.dispose);
      await session.container.read(calendarAgendaProvider.future);
      calendar = session.container.read(calendarAgendaProvider.notifier);
      owner = calendar.captureOwner()!;
      words = [];
      session.server
        ..now = session.container.read(calendarClockProvider)()
        ..requests.clear()
        ..answersCreate = () {
          words.add(Completer());
          return words.last.future;
        };
    });

    CalendarAgendaData shown() =>
        session.container.read(calendarAgendaProvider).value!;
    List<CalendarEventModel> titled(String title) => [
      for (final item in shown().items)
        if (item is CalendarEventModel && item.title == title) item,
    ];
    CalendarEventForm form({String? rrule, int? start}) => CalendarEventForm(
      calendarId: 'cal-mine',
      title: 'Seed swap',
      startAtNs: start ?? _own().startAtNs,
      endAtNs: (start ?? _own().startAtNs) + 3600000000000,
      rrule: rrule,
    );
    List<String> asked() => [
      for (final write in session.server.writes)
        '${write.method} ${write.uri.path.split('/calendars/events/').last}',
    ];

    for (final rrule in [null, 'FREQ=DAILY']) {
      test('is in the agenda at once, and stays the one it is, '
          '${rrule == null ? 'alone' : 'as a series'}', () async {
        final (:event, made: saved) = calendar.makeEvent(
          form(rrule: rrule),
          owner: owner,
        );
        final key = titled('Seed swap').single.key;
        check(calendar.isChanging(event.id)).isTrue();
        check((await calendar.fetchEvent(event.id, owner: owner)).title)
            .equals('Seed swap');
        final edited = calendar.updateEvent(
          event,
          CalendarEventUpdate({'title': 'Seed fair'}),
          owner: owner,
        );
        check(titled('Seed fair').single.key).equals(key);

        // Read with it before the answer is here.
        session.server.events = [
          ...session.server.events,
          {
            ..._event('srv-1', 'cal-mine', title: 'Seed swap', rrule: rrule),
            'user_id': 'user-1',
            if (rrule != null) 'instance_id': 'srv-1_${event.startAtNs}',
          },
        ];
        await calendar.refresh(owner: owner);
        check(titled('Seed fair').single.key).equals(key);
        check(titled('Seed swap')).isEmpty();
        session.server.events = [
          for (final event in session.server.events)
            if (event['id'] != 'srv-1') event,
        ];

        await pumpEventQueue();
        check(asked()).deepEquals(['POST create']);
        words.single.complete(made);
        final stored = await saved;
        await edited;
        check(stored.id).equals(event.id);
        check(asked()).deepEquals(['POST create', 'POST srv-1/update']);
        check(titled('Seed swap').single.id).equals(event.id);

        await calendar.deleteEvent(event, owner: owner);
        check(asked().last).equals('DELETE srv-1/delete');
        check(titled('Seed swap')).isEmpty();
      });
    }

    test(
      'that is refused is gone with what was asked of it, which is not asked '
      'for, and has it in its words',
      () async {
        for (final deleted in [false, true]) {
          session.server.requests.clear();
          final (:event, made: saved) = calendar.makeEvent(
            form(),
            owner: owner,
          );
          final edited = calendar.updateEvent(
            event,
            CalendarEventUpdate({
            'location': 'Pier',
            'start_at': event.startAtNs + 1000,
          }),
            owner: owner,
          );
          final gone = deleted
              ? calendar.deleteEvent(event, owner: owner)
              : null;
        final seen = <int>[];
        final listening = session.container.listen(
          calendarAgendaProvider,
          (_, _) => seen.add(titled('Seed swap').length),
        );
          final notMade = check(edited).throws<CalendarEventNotMadeException>();
          await pumpEventQueue();
          words.last.complete(refused);
          await check(saved).throws<DioException>();
          await notMade;
          await gone;
          check(asked()).deepEquals(['POST create']);
          listening.close();
        check(seen).isNotEmpty();
        check(seen).every((it) => it.equals(0));
        check(titled('Seed swap')).isEmpty();
          check(calendar.isUnmade(event.id)).isTrue();
          final unmade = calendar.unmade(event.id);
          check((unmade?.title, unmade?.location))
              .equals(deleted ? (null, null) : ('Seed swap', 'Pier'));

          final (event: _, made: again) = calendar.makeEvent(
            form(),
            owner: owner,
            inPlaceOf: event.id,
          );
          check(calendar.unmade(event.id)).isNull();
          await pumpEventQueue();
          words.last.complete(refused);
          await check(again).throws<DioException>();
        }
      },
    );

    for (final status in [200, 500]) {
      test('deleted before the server has it stays gone over every list, and is '
          '${status == 200 ? 'gone' : 'back where that is refused'}', () async {
        final deletes = <Completer<int>>[];
        session.server.answersWrite = () {
          deletes.add(Completer());
          return deletes.last.future;
        };
        final seen = <int>[];
        session.container.listen(
          calendarAgendaProvider,
          (_, _) => seen.add(titled('Seed swap').length),
        );
        final (:event, made: saved) = calendar.makeEvent(form(), owner: owner);
        await pumpEventQueue();
        final gone = calendar.deleteEvent(event, owner: owner);
        seen.clear();
        words.single.complete(made);
        await saved;
        await pumpEventQueue();
        check(asked()).deepEquals(['POST create', 'DELETE srv-1/delete']);
        await calendar.refresh(owner: owner);
        check(seen).every((it) => it.equals(0));
        final slow = session.server.slowAgenda = Completer<void>();
        final reading = calendar.refresh(owner: owner);
        await pumpEventQueue();
        final over = status == 200
            ? gone
            : check(gone).throws<DioException>();
        deletes.single.complete(status);
        await pumpEventQueue();
        if (status == 200) check(seen).every((it) => it.equals(0));
        session.server.slowAgenda = null;
        slow.complete();
        await (reading, over).wait;
        check(titled('Seed swap').map((event) => event.id))
            .deepEquals([if (status != 200) event.id]);
        if (status == 200) {
          // A list that still has it, for whatever reason, doesn't bring it back.
          session.server.events = [
            ...session.server.events,
            _event('srv-1', 'cal-mine', title: 'Seed swap'),
          ];
          await calendar.refresh(owner: owner);
          check(seen).every((it) => it.equals(0));
        }
      });
    }

    for (final taken in [true, false]) {
      test('changed before the server has it stays changed over every list, and '
          '${taken ? 'after' : 'not once that is refused'}', () async {
        final changes = <Completer<int>>[];
        session.server.answersWrite = () {
          changes.add(Completer());
          return changes.last.future;
        };
        final (:event, made: saved) = calendar.makeEvent(form(), owner: owner);
        await pumpEventQueue();
        final changed = calendar
            .updateEvent(
              event,
              CalendarEventUpdate({'title': 'Seed fair'}),
              owner: owner,
            )
            .then<Object?>((_) => null, onError: (Object error) => error);
        final seen = <int>[];
        session.container.listen(
          calendarAgendaProvider,
          (_, _) => seen.add(titled('Seed swap').length),
        );
        words.single.complete(made);
        await saved;
        await calendar.refresh(owner: owner);
        check(seen).isNotEmpty();
        check(seen).every((it) => it.equals(0));
        check(titled('Seed fair').single.id).equals(event.id);
        check(changes).length.equals(1);
        if (taken) {
          session.server.events = [
            for (final event in session.server.events)
              {...event, if (event['id'] == 'srv-1') 'title': 'Seed fair'},
          ];
        }
        changes.single.complete(taken ? 200 : 500);
        check(await changed == null).equals(taken);
        check(titled(taken ? 'Seed fair' : 'Seed swap').single.id)
            .equals(event.id);
        if (taken) check(seen).every((it) => it.equals(0));
      });
    }

    test('without an answer is looked for, and of two alike each is taken '
        'once', () async {
      for (final both in [true, false]) {
        session.server.events = [_event('ev-mine', 'cal-mine')];
        await calendar.refresh(owner: owner);
        words.clear();
        final first = calendar.makeEvent(form(), owner: owner);
        final second = calendar.makeEvent(form(), owner: owner);
        check(titled('Seed swap')).length.equals(2);
        await pumpEventQueue();
        // The second waits until it is known what came of the first.
        check(words).length.equals(1);
        final missing = both ? null : check(second.made).throws<DioException>();
        words[0].complete((status: 0, made: true));
        await first.made;
        await pumpEventQueue();
        words[1].complete((status: 0, made: both));
        await (missing ?? second.made);
        check({for (final event in titled('Seed swap')) event.id})
            .deepEquals({first.event.id, if (both) second.event.id});
      }
    });

    test('without an answer is not one that was there before, nor one that is '
        'not like it', () async {
      // In days the agenda does not show.
      final start = shown().range.endNs + 3600000000000;
      final now = session.server.now!;
      Map<String, dynamic> there(String id, DateTime createdAt, int startAt) =>
          {
            ..._event(id, 'cal-mine', title: 'Seed swap', startAt: startAt),
            'user_id': 'user-1',
            'created_at': createdAt.microsecondsSinceEpoch * 1000,
          };
      session.server.events = [
        there('srv-old', now.subtract(const Duration(minutes: 1)), start),
        there('srv-later', now, start + 1000000000),
      ];
      final saved = check(
        calendar.makeEvent(form(start: start), owner: owner).made,
      ).throws<DioException>();
      await pumpEventQueue();
      words.single.complete((status: 504, made: false));
      await saved;
    });

    test('is not in the next account\'s agenda', () async {
      final saved = calendar.makeEvent(form(), owner: owner).made;
      await pumpEventQueue();
      session.switchAccount();
      await session.container.read(calendarAgendaProvider.future);
      check(titled('Seed swap')).isEmpty();
      words.single.complete(made);
      await saved;
      check(titled('Seed swap'))
          .every((it) => it.has((e) => e.id, 'id').startsWith('srv-'));
    });
  });
}
