part of 'calendar_mutation_owner_test.dart';

void _shownAtOnce() {
  group('shows at once', () {
    late _Session session;
    late CalendarAgenda calendar;
    late CalendarOwner owner;
    late List<Completer<int>> words;

    setUp(() async {
      session = await _Session.start(configure: (s) => s.server.ownsMore = true);
      addTearDown(session.dispose);
      await session.container.read(calendarAgendaProvider.future);
      calendar = session.container.read(calendarAgendaProvider.notifier);
      owner = calendar.captureOwner()!;
      words = [];
      session.server
        ..requests.clear()
        ..answersWrite = () {
          final word = Completer<int>();
          words.add(word);
          return word.future;
        };
    });

    CalendarAgendaData shown() =>
        session.container.read(calendarAgendaProvider).value!;
    bool listed() => shown().items.any((item) => item.key.startsWith('ev-mine'));
    String? chosen() => shown().access!.defaultCalendar(shown().calendars)?.id;
    /// What it was refused with; null where there is nothing to tell.
    Future<Object?> choose(String id) => calendar
        .makeDefault(
          shown().calendars.firstWhere((c) => c.id == id),
          owner: owner,
        )
        .then<Object?>((_) => null, onError: (Object error) => error);

    test('a deleted event is gone, also over a read of the agenda, and stays '
        'gone', () async {
      final deleted = calendar.deleteEvent(_own(), owner: owner);
      check(listed()).isFalse();
      await calendar.refresh(owner: owner);
      check(listed()).isFalse();
      words.single.complete(200);
      await deleted;
      check(listed()).isFalse();
      // Another device made one of that id since: nothing hides it.
      session.server.events = [_event('ev-mine', 'cal-mine')];
      await calendar.refresh(owner: owner);
      check(listed()).isTrue();
    });

    test('a deleted event stays gone where the agenda was built anew before that '
        'and is read late, after one asked for since', () async {
      final built = session.server.slowAgenda = Completer<void>();
      session.container.listen(calendarAgendaProvider, (_, _) {});
      session.container.invalidate(backendConfigProvider);
      await pumpEventQueue();
      final reading = calendar.refresh(owner: owner);
      await pumpEventQueue();
      session.server.slowAgenda = null;
      final deleted = calendar.deleteEvent(_own(), owner: owner);
      await pumpEventQueue();
      for (final word in words) {
        word.complete(200);
      }
      await deleted;
      check(listed()).isFalse();
      built.complete();
      await reading;
      await pumpEventQueue();
      check(listed()).isFalse();
    });

    test('one the server keeps is back, with what was read meanwhile', () async {
      final deleted = check(
        calendar.deleteEvent(_own(), owner: owner),
      ).throws<DioException>();
      check(listed()).isFalse();
      session.server.events = [
        _event('ev-mine', 'cal-mine'),
        _event('ev-new', 'cal-mine'),
      ];
      await calendar.refresh(owner: owner);
      words.single.complete(500);
      await deleted;
      check(shown().items.map((item) => item.key.split('|').first))
          .unorderedEquals(['ev-mine', 'ev-new']);
    });

    test('a changed event is as it was saved, also over a read from before, and '
        'as it was where that is refused', () async {
      CalendarEventModel mine() => shown().items
          .whereType<CalendarEventModel>()
          .singleWhere((event) => event.id == 'ev-mine');
      final before = mine();
      final update = CalendarEventUpdate({
        'title': 'Renamed',
        'start_at': before.startAtNs + 3600000000000,
      });
      final refused = check(
        calendar.updateEvent(before, update, owner: owner),
      ).throws<DioException>();
      check((mine().title, mine().startAtNs)).equals((
        'Renamed',
        before.startAtNs + 3600000000000,
      ));
      await calendar.refresh(owner: owner);
      check(mine().title).equals('Renamed');
      words.single.complete(500);
      await refused;
      check(mine()).equals(before);

      final saved = calendar.updateEvent(before, update, owner: owner);
      await pumpEventQueue();
      session.server.events = [
        {..._event('ev-mine', 'cal-mine'), 'title': 'Renamed'},
      ];
      words.last.complete(200);
      await saved;
      check(mine().title).equals('Renamed');
    });

    test('an event moved to other days is there at once, and no more where it '
        'was', () async {
      CalendarEventModel? mine() => shown().items
          .whereType<CalendarEventModel>()
          .where((event) => event.id == 'ev-mine')
          .firstOrNull;
      final before = mine()!;
      final here = shown().range;
      final there = here.shifted(
        here.dayCount,
        zone: session.container.read(calendarZoneProvider),
      );
      final moved = before.startAtNs + there.startNs - here.startNs;
      final saved = calendar.updateEvent(
        before,
        CalendarEventUpdate({
          'start_at': moved,
          if (before.endAtNs case final end?)
            'end_at': end + there.startNs - here.startNs,
        }),
        owner: owner,
      );
      check(mine()).isNull();
      session.server.events = [];
      await calendar.refresh(owner: owner, range: there);
      check(mine()?.startAtNs).equals(moved);
      await calendar.refresh(owner: owner, filter: {'cal-home'});
      check(mine()).isNull();
      await calendar.refresh(owner: owner, filter: {before.calendarId});
      check(mine()).isNotNull();
      words.single.complete(500);
      await check(saved).throws<DioException>();
      check(mine()).isNull();

      // An invitation is listed whichever calendars are shown.
      session.server.events = [
        _event('ev-mine', 'cal-mine', attendees: ['user-1']),
      ];
      await calendar.refresh(owner: owner, range: here, filter: {'cal-home'});
      final later = calendar.updateEvent(
        mine()!,
        CalendarEventUpdate({'start_at': before.startAtNs + 1000}),
        owner: owner,
      );
      check(mine()?.startAtNs).equals(before.startAtNs + 1000);
      await pumpEventQueue();
      words.last.complete(200);
      await later;
    });

    for (final taken in [false, true]) {
      test('an event opened in the days a change moved it to is where it was once '
          'that is refused, ${taken ? 'with' : 'without'} the change before it, which '
          'was ${taken ? 'taken' : 'refused'}', () async {
        Future<Object?> change(
          CalendarEventModel event,
          Map<String, dynamic> fields,
        ) => calendar
            .updateEvent(event, CalendarEventUpdate(fields), owner: owner)
            .then<Object?>((_) => null, onError: (Object error) => error);
        final there = shown().range.shifted(
          shown().range.dayCount,
          zone: session.container.read(calendarZoneProvider),
        );
        final before = _own();

        final first = change(before, {'title': 'Renamed'});
        final read = await calendar.fetchEvent('ev-mine', owner: owner);
        final second = change(read, {
          'start_at': there.startNs,
          'end_at': there.startNs + 1000,
        });
        await pumpEventQueue();
        words[0].complete(taken ? 200 : 500);
        check(await first == null).equals(taken);
        session.server.events = [];
        await calendar.refresh(owner: owner, range: there);
        final opened = shown().items.whereType<CalendarEventModel>().single;
        check((opened.title, opened.startAtNs))
            .equals(('Renamed', there.startNs));
        words[1].complete(500);
        check(await second).isNotNull();

        check(shown().items).isEmpty();
        final now = calendar.afterChange(opened, owner: owner);
        check((now.title, now.startAtNs)).equals((
          taken ? 'Renamed' : before.title,
          before.startAtNs,
        ));
      });
    }

    test('an open event is as it was before its last change, whatever was refused '
        'before that', () async {
      Future<Object?> change(
        CalendarEventModel event,
        Map<String, dynamic> fields,
        int status,
      ) async {
        final saved = calendar
            .updateEvent(event, CalendarEventUpdate(fields), owner: owner)
            .then<Object?>((_) => null, onError: (Object error) => error);
        await pumpEventQueue();
        words.last.complete(status);
        return saved;
      }

      check(await change(_own(), {'title': 'Refused'}, 500)).isNotNull();
      // Renamed elsewhere since.
      session.server.events = [
        {..._event('ev-mine', 'cal-mine'), 'title': 'Elsewhere'},
      ];
      final read = await calendar.fetchEvent('ev-mine', owner: owner);
      final there = shown().range.endNs;
      final moves = {'start_at': there, 'end_at': there + 1000};
      check(await change(read, moves, 500)).isNotNull();
      final opened = read.changedBy(CalendarEventUpdate(moves), series: false);
      session.server.events = [];
      await calendar.refresh(owner: owner);
      check(calendar.afterChange(opened, owner: owner).title)
          .equals('Elsewhere');

      session.server.events = [_event('ev-mine', 'cal-mine')];
      check(await change(read, moves, 200)).isNull();
      session.server.events = [];
      await calendar.refresh(owner: owner);
      check(calendar.afterChange(opened, owner: owner).startAtNs).equals(there);
    });

    test('where an event was before a refused move is not lost to, nor taken '
        'from, a change of the last account', () async {
      for (final late in [200, 500]) {
        words.clear();
        Future<Object?> change(CalendarOwner by, Map<String, dynamic> fields) =>
            calendar
                .updateEvent(_own(), CalendarEventUpdate(fields), owner: by)
                .then<Object?>((_) => null, onError: (Object error) => error);
        final last = change(owner, {'title': 'Of the last account'});
        await pumpEventQueue();
        check(words).length.equals(1);
        session.switchAccount();
        await session.container.read(calendarAgendaProvider.future);
        owner = calendar.captureOwner()!;

        final there = shown().range.endNs;
        final moves = {'start_at': there, 'end_at': there + 1000};
        final moved = change(owner, moves);
        await pumpEventQueue();
        if (late == 200) {
          words[1].complete(500);
          check(await moved).isA<DioException>();
          words[0].complete(late);
          await last;
        } else {
          words[0].complete(late);
          await last;
        }
        final own = session.server.events;
        session.server.events = [];
        await calendar.refresh(owner: owner);
        final opened = _own().changedBy(
          CalendarEventUpdate(moves),
          series: false,
        );
        check(calendar.afterChange(opened, owner: owner).startAtNs)
            .equals(late == 200 ? _own().startAtNs : there);
        session.server.events = own;
        if (late == 500) {
          words[1].complete(500);
          await moved;
        }
      }
    });

    test('an event read by itself has the change on its way, and not one that '
        'was refused', () async {
      final saved = calendar.updateEvent(
        _own(),
        CalendarEventUpdate({'title': 'Renamed'}),
        owner: owner,
      );
      check(calendar.isChanging('ev-mine')).isTrue();
      check((await calendar.fetchEvent('ev-mine', owner: owner)).title)
          .equals('Renamed');
      session.server.requests.clear();
      final held = session.server.holdReads = Completer<void>();
      final read = calendar.fetchEvent('ev-mine', owner: owner);
      await pumpEventQueue();
      check(session.server.requests).isNotEmpty();
      words.single.complete(500);
      await check(saved).throws<DioException>();
      check(calendar.isChanging('ev-mine')).isFalse();
      session.server.holdReads = null;
      held.complete();
      check((await read).title).not((it) => it.equals('Renamed'));
    });

    test('a series whose repeat was taken away stays as it is until the server '
        'has settled that, also through a second change', () async {
      const day = 86400000000000;
      Map<String, dynamic> occurrence(int index) => _event(
        'ev-mine',
        'cal-mine',
        rrule: 'FREQ=DAILY',
        instanceId: 'ev-mine_$index',
        startAt: 1791320967123456789 + index * day,
      );
      session.server.events = [for (var i = 0; i < 3; i++) occurrence(i)];
      await calendar.refresh(owner: owner);
      List<int> starts() => [
        for (final item in shown().items.whereType<CalendarEventModel>())
          if (item.id == 'ev-mine') item.startAtNs,
      ];
      final before = starts();
      check(before).length.equals(3);
      Future<void> change(
        CalendarEventModel event,
        Map<String, dynamic> fields,
      ) => calendar
          .updateEvent(event, CalendarEventUpdate(fields), owner: owner)
          .then((_) {}, onError: (_) {});

      final series = shown().items.whereType<CalendarEventModel>().firstWhere(
        (event) => event.id == 'ev-mine',
      );
      final first = change(series, {'rrule': null});
      final read = await calendar.fetchEvent('ev-mine', owner: owner);
      final second = change(
        read,
        {'start_at': series.startAtNs + day ~/ 2, 'title': 'Once'},
      );
      check(starts()).deepEquals(before);
      check(
        shown().items.whereType<CalendarEventModel>().first.title,
      ).equals('Once');
      words[0].complete(500);
      await first;
      check(starts()).deepEquals(before);
      await pumpEventQueue();
      words[1].complete(500);
      await second;

      // Moved to a calendar that is not shown, it leaves the agenda whole.
      await calendar.refresh(owner: owner, filter: {'cal-mine'});
      final third = change(series, {'calendar_id': 'cal-rw'});
      check(starts()).isEmpty();
      await pumpEventQueue();
      words[2].complete(500);
      await third;
      check(starts()).deepEquals(before);
    });

    test('a change of an event read with one on its way goes out after that, with '
        'it where it was refused', () async {
      Map<String, dynamic> sent() =>
          session.server.writes.last.data as Map<String, dynamic>;
      String title() => shown().items
          .whereType<CalendarEventModel>()
          .singleWhere((event) => event.id == 'ev-mine')
          .title;
      Future<Object?> change(
        CalendarEventModel event,
        Map<String, dynamic> fields,
      ) => calendar
          .updateEvent(event, CalendarEventUpdate(fields), owner: owner)
          .then<Object?>((_) => null, onError: (Object error) => error);

      final first = change(_own(), {'title': 'Renamed', 'location': 'Pier'});
      final read = await calendar.fetchEvent('ev-mine', owner: owner);
      check((read.title, read.location)).equals(('Renamed', 'Pier'));
      final second = change(read, {'description': 'Bring a rope'});
      await pumpEventQueue();
      check(words).length.equals(1);
      words[0].complete(500);
      check(await first).isNotNull();
      check(title()).equals('Renamed');
      await pumpEventQueue();
      check(sent()).deepEquals({
        'title': 'Renamed',
        'location': 'Pier',
        'description': 'Bring a rope',
      });

      // One more, which changes the title again, and a last one over both.
      final again = await calendar.fetchEvent('ev-mine', owner: owner);
      final third = change(again, {'title': 'Once more'});
      words[1].complete(500);
      check(await second).isNotNull();
      await pumpEventQueue();
      check(sent()).deepEquals({
        'title': 'Once more',
        'location': 'Pier',
        'description': 'Bring a rope',
      });
      final last = await calendar.fetchEvent('ev-mine', owner: owner);
      final fourth = change(last, {'color': '#112233'});
      words[2].complete(200);
      check(await third).isNull();
      await pumpEventQueue();
      check(sent()).deepEquals({'color': '#112233'});
      words[3].complete(200);
      check(await fourth).isNull();
    });

    test('of two default calendars the last counts, one request at a time',
        () async {
      final first = choose('cal-home');
      check(chosen()).equals('cal-home');
      final second = choose('cal-club');
      check(chosen()).equals('cal-club');
      await pumpEventQueue();
      check(words).length.equals(1);
      words[0].complete(200);
      check(await first).isNull();
      check(chosen()).equals('cal-club');
      await pumpEventQueue();
      words[1].complete(500);
      check(await second).isA<DioException>();
      check(chosen()).equals('cal-home');
      // Another owner's default is not this account's to change.
      check(shown().calendars.firstWhere((c) => c.id == 'cal-ro').isDefault)
          .isTrue();
    });

    test('a refused default calendar is not told once another was chosen',
        () async {
      final first = choose('cal-home');
      final second = choose('cal-club');
      await pumpEventQueue();
      words[0].complete(500);
      check(await first).isNull();
      check(chosen()).equals('cal-club');
      await pumpEventQueue();
      words[1].complete(200);
      check(await second).isNull();
      check(chosen()).equals('cal-club');
    });

    test('the next account\'s default calendar does not wait for the last '
        'account\'s', () async {
      final first = choose('cal-home');
      await pumpEventQueue();
      check(words).length.equals(1);
      session.switchAccount();
      await session.container.read(calendarAgendaProvider.future);
      owner = calendar.captureOwner()!;
      final next = choose('cal-club');
      await pumpEventQueue();
      check(words).length.equals(2);
      words[1].complete(200);
      check(await next).isNull();
      words[0].complete(500);
      check(await first).isNotNull();
    });

    test('a late choice of the last account leaves this one\'s refusal to be '
        'told', () async {
      final last = owner;
      session.switchAccount();
      await session.container.read(calendarAgendaProvider.future);
      owner = calendar.captureOwner()!;
      final mine = choose('cal-home');
      await pumpEventQueue();
      owner = last;
      final late = choose('cal-club');
      await pumpEventQueue();
      check(words).length.equals(1);
      check(chosen()).equals('cal-home');
      words.single.complete(500);
      check(await mine).isA<DioException>();
      check(await late).isA<CalendarOwnerChangedException>();
      check(chosen()).equals('cal-mine');
    });

    test('nothing of it is in the next account\'s agenda', () async {
      final deleted = check(
        calendar.deleteEvent(_own(), owner: owner),
      ).throws<Object>();
      session.switchAccount();
      await session.container.read(calendarAgendaProvider.future);
      check(listed()).isTrue();
      await pumpEventQueue();
      for (final word in words) {
        word.complete(500);
      }
      await deleted;
      check(listed()).isTrue();
    });

    test('a refusal while the agenda is built anew has it read again, though an '
        'older read ends meanwhile', () async {
      session.container.listen(calendarAgendaProvider, (_, _) {});
      final old = session.server.slowAgenda = Completer<void>();
      Future<void> agendaReads(int count) async {
        while (session.server.requests
                .where((r) => r.uri.path == '/api/v1/calendars/events')
                .length <
            count) {
          await pumpEventQueue(times: 1);
        }
      }

      final reading = calendar.refresh(owner: owner);
      await agendaReads(1);
      final built = session.server.slowAgenda = Completer<void>();
      session.container.invalidate(backendConfigProvider);
      await agendaReads(2);
      final deleted = check(
        calendar.deleteEvent(_own(), owner: owner),
      ).throws<DioException>();
      await pumpEventQueue();
      old.complete();
      await reading;
      session.server
        ..slowAgenda = null
        ..events = [
          _event('ev-mine', 'cal-mine'),
          _event('ev-new', 'cal-mine'),
        ];
      words.single.complete(500);
      await deleted;
      built.complete();
      await pumpEventQueue(times: 200);
      check(shown().items.map((item) => item.key.split('|').first))
          .unorderedEquals(['ev-mine', 'ev-new']);
    });
  });
}
