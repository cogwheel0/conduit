import 'dart:async';

import 'package:conduit/features/calendar/views/calendar_event_sheet.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/features/profile/widgets/adaptive_segmented_selector.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/widgets.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'calendar_harness.dart';

Finder item(String key) => find.byKey(Key('calendar-item-$key'));

/// [utc] as the server's epoch nanoseconds.
int ns(DateTime utc) => utc.microsecondsSinceEpoch * 1000;

/// The RSVP segment labelled [label] in the event sheet.
Finder rsvp(String label) => find.descendant(
  of: find.byKey(const Key('calendar-rsvp')),
  matching: find.text(label),
);

/// The notice over the app that [sentence] is in.
Finder notice(String sentence) =>
    find.textContaining(sentence);

void main() {
  group('the agenda', () {
    testWidgets('groups events by their day in the device zone', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.events = [
            // 2026-10-06 17:09 to 18:09 at UTC-4.
            eventJson('ev-mine', 'cal-mine', title: 'Planning'),
            // 2026-10-12 00:00 to 2026-10-14 23:59 at UTC-4.
            eventJson(
              'ev-trip',
              'cal-ro',
              title: 'Offsite',
              allDay: true,
              startAt: 1791777600000000000,
              endAt: 1792036740000000000,
            ),
          ];
        },
      );

      expect(find.byKey(const Key('calendar-range')), findsOneWidget);
      expect(find.text('Oct 6 – Oct 19'), findsOneWidget);
      expect(find.text('Today · Tue, Oct 6'), findsOneWidget);
      expect(find.text('5:09 PM – 6:09 PM'), findsOneWidget);
      // A span of days is listed on each of them.
      for (final day in ['Mon, Oct 12', 'Tue, Oct 13', 'Wed, Oct 14']) {
        expect(find.text(day), findsOneWidget);
      }
      expect(find.text('Offsite'), findsNWidgets(3));
      expect(find.text('All Day'), findsNWidgets(3));
      expect(
        find.text("Times are shown in this device's time zone."),
        findsOneWidget,
      );
    });

    testWidgets('a timed event over several days starts, fills and ends its '
        'days', (tester) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          // 22:00 on Wed Oct 7 to 02:00 on Fri Oct 9 at UTC-4.
          eventJson(
            'ev-night',
            'cal-mine',
            title: 'Night shift',
            startAt: ns(DateTime.utc(2026, 10, 8, 2)),
            endAt: ns(DateTime.utc(2026, 10, 9, 6)),
          ),
          // 22:00 on Sat Oct 10 to midnight at the end of Sun Oct 11.
          eventJson(
            'ev-weekend',
            'cal-mine',
            title: 'Weekend',
            startAt: ns(DateTime.utc(2026, 10, 11, 2)),
            endAt: ns(DateTime.utc(2026, 10, 12, 4)),
          ),
        ],
      );

      // The event is listed under each of its days, in order.
      String label(String key, int day) =>
          tester.getSemantics(item(key).at(day)).label;

      expect(item('ev-night|'), findsNWidgets(3));
      expect(label('ev-night|', 0), 'Night shift. Starts 10:00 PM. Personal');
      expect(label('ev-night|', 1), 'Night shift. All Day. Personal');
      expect(label('ev-night|', 2), 'Night shift. Ends 2:00 AM. Personal');
      // The first day's time was once its whole span.
      expect(find.text('10:00 PM – 2:00 AM'), findsNothing);
      expect(item('ev-weekend|'), findsNWidgets(2));
      expect(label('ev-weekend|', 0), 'Weekend. Starts 10:00 PM. Personal');
      expect(label('ev-weekend|', 1), 'Weekend. All Day. Personal');
      // Ending at midnight leaves no row on the next day.
      expect(
        find.byKey(const Key('calendar-day-2026-10-12T00:00')),
        findsNothing,
      );
    });

    testWidgets('times follow the device\'s 24-hour setting', (tester) async {
      await pumpCalendar(tester, alwaysUse24HourFormat: true);

      expect(find.text('17:09 – 18:09'), findsOneWidget);
      expect(find.textContaining('PM'), findsNothing);
    });

    testWidgets('day headings are headers that name today and tomorrow', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson('ev-mine', 'cal-mine', title: 'Planning'),
          eventJson(
            'ev-next',
            'cal-mine',
            title: 'Review',
            startAt: ns(DateTime.utc(2026, 10, 7, 14)),
            endAt: ns(DateTime.utc(2026, 10, 7, 15)),
          ),
          eventJson(
            'ev-later',
            'cal-mine',
            title: 'Retro',
            startAt: ns(DateTime.utc(2026, 10, 9, 14)),
            endAt: ns(DateTime.utc(2026, 10, 9, 15)),
          ),
        ],
      );

      expect(find.text('Today · Tue, Oct 6'), findsOneWidget);
      expect(find.text('Tomorrow · Wed, Oct 7'), findsOneWidget);
      expect(find.text('Fri, Oct 9'), findsOneWidget);
      expect(
        tester.getSemantics(
          find.byKey(const Key('calendar-day-2026-10-06T00:00')),
        ),
        isSemantics(isHeader: true),
      );
    });

    testWidgets('a row reads its title, time, calendar and answer', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson('ev-mine', 'cal-mine', title: ''),
          eventJson(
            'ev-invite',
            'cal-ro',
            title: 'Open house',
            owner: 'user-9',
            attendees: [attendeeJson('ev-invite', 'user-1')],
          ),
        ],
      );

      expect(
        tester.getSemantics(item('ev-mine|')).label,
        'Untitled Event. 5:09 PM – 6:09 PM. Personal',
      );
      expect(
        tester.getSemantics(item('ev-invite|')).label,
        'Open house. 5:09 PM – 6:09 PM. Holidays. No response yet',
      );
    });

    testWidgets('lists every occurrence of a recurring event', (tester) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.agendaOverride = [
            for (final day in [0, 7])
              eventJson(
                'series-1',
                'cal-mine',
                title: 'Weekly sync',
                rrule: 'FREQ=WEEKLY',
                instanceId: 'series-1_$day',
                startAt: 1791320967123456789 + day * 86400000000000,
              ),
          ];
        },
      );

      expect(find.text('Weekly sync'), findsNWidgets(2));
      expect(item('series-1|series-1_0'), findsOneWidget);
      expect(item('series-1|series-1_7'), findsOneWidget);
      expect(find.text('Tue, Oct 13'), findsOneWidget);
    });

    testWidgets('asks for the range and calendars the user chose', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      expect(session.wire.agendaRequests.last.uri.queryParameters, {
        'start': '2026-10-06T00:00:00-04:00',
        'end': '2026-10-20T00:00:00-04:00',
      });

      await tester.tap(find.byKey(const Key('calendar-later')));
      await tester.pumpAndSettle();
      expect(session.wire.agendaRequests.last.uri.queryParameters, {
        'start': '2026-10-20T00:00:00-04:00',
        'end': '2026-11-03T00:00:00-04:00',
      });
      expect(find.text('Oct 20 – Nov 2'), findsOneWidget);

      await tester.tap(find.byKey(const Key('calendar-today')));
      await tester.pumpAndSettle();
      expect(find.text('Oct 6 – Oct 19'), findsOneWidget);

      // Calendars are shown or hidden from the Calendars sheet.
      await openCalendars(tester);
      await tester.tap(find.byKey(const Key('calendar-row-cal-ro')));
      await tester.pumpAndSettle();
      expect(
        session.wire.agendaRequests.last.uri.queryParameters['calendar_ids']!
            .split(',')
            .toSet(),
        {'cal-mine', 'cal-rw'},
      );
      expect(
        tester.getSemantics(find.byKey(const Key('calendar-row-cal-ro'))),
        isSemantics(isSelected: false, hasSelectedState: true),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('calendar-row-cal-mine'))),
        isSemantics(isSelected: true, hasSelectedState: true),
      );

      // Showing every calendar again asks for all of them.
      await tester.tap(find.byKey(const Key('calendar-row-cal-ro')));
      await tester.pumpAndSettle();
      expect(
        session.wire.agendaRequests.last.uri.queryParameters.containsKey(
          'calendar_ids',
        ),
        isFalse,
      );
    });

    testWidgets('the last shown calendar cannot be hidden', (tester) async {
      final session = await pumpCalendar(tester);
      await openCalendars(tester);

      await tester.tap(find.byKey(const Key('calendar-row-cal-ro')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-row-cal-rw')));
      await tester.pumpAndSettle();
      final before = session.wire.agendaRequests.length;
      await tester.tap(find.byKey(const Key('calendar-row-cal-mine')));
      await tester.pumpAndSettle();

      expect(session.wire.agendaRequests.length, before);
      expect(
        session.wire.agendaRequests.last.uri.queryParameters['calendar_ids'],
        'cal-mine',
      );
    });

    testWidgets('the range bar pages with labelled chevrons, shows progress, '
        'and returns to today', (tester) async {
      final session = await pumpCalendar(tester);
      ConduitTextButton today() => tester.widget<ConduitTextButton>(
        find.byKey(const Key('calendar-today')),
      );

      // Already at today, so there is nowhere to return to.
      expect(today().onPressed, isNull);
      expect(find.bySemanticsLabel('Previous 14 Days'), findsOneWidget);
      expect(find.bySemanticsLabel('Next 14 Days'), findsOneWidget);

      final gate = Completer<void>();
      session.wire.holdAgenda = gate;
      await tester.tap(find.byKey(const Key('calendar-later')));
      await tester.pump();
      expect(find.byKey(const Key('calendar-paging')), findsOneWidget);
      gate.complete();
      session.wire.holdAgenda = null;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-paging')), findsNothing);
      expect(find.text('Oct 20 – Nov 2'), findsOneWidget);
      expect(today().onPressed, isNotNull);

      // A range outside this year carries the year.
      for (var page = 0; page < 5; page++) {
        await tester.tap(find.byKey(const Key('calendar-later')));
        await tester.pumpAndSettle();
      }
      expect(find.text('Dec 29, 2026 – Jan 11, 2027'), findsOneWidget);

      await tester.tap(find.byKey(const Key('calendar-earlier')));
      await tester.pumpAndSettle();
      expect(find.text('Dec 15 – Dec 28'), findsOneWidget);
    });

    testWidgets('a quick second page keeps its progress until it loads', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      int agendaReads() => session.wire.requests
          .where((r) => r.uri.path == '/api/v1/calendars/events')
          .length;
      // Taps the chevron and waits until its read reached the server and is
      // held there by [gate].
      Future<void> page(String key, Completer<void> gate) async {
        final reads = agendaReads();
        session.wire.holdAgenda = gate;
        await tester.tap(find.byKey(Key(key)));
        for (var i = 0; i < 20 && agendaReads() == reads; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(agendaReads(), reads + 1);
      }

      final first = Completer<void>();
      await page('calendar-later', first);
      final second = Completer<void>();
      await page('calendar-earlier', second);

      // The first page lands while the second is still loading.
      first.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byKey(const Key('calendar-paging')), findsOneWidget);

      second.complete();
      session.wire.holdAgenda = null;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-paging')), findsNothing);
    });

    testWidgets('a page that fails to load keeps the range bar and offers to '
        'retry', (tester) async {
      final session = await pumpCalendar(tester);
      session.wire.failAgenda = true;

      await tester.tap(find.byKey(const Key('calendar-later')));
      await tester.pumpAndSettle();

      expect(find.text('Oct 20 – Nov 2'), findsOneWidget);
      expect(find.byKey(const Key('calendar-retry')), findsOneWidget);
      expect(find.byKey(const Key('calendar-earlier')), findsOneWidget);

      session.wire.failAgenda = false;
      await tester.tap(find.byKey(const Key('calendar-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-retry')), findsNothing);
      expect(
        session.wire.agendaRequests.last.uri.queryParameters['start'],
        '2026-10-20T00:00:00-04:00',
      );
    });

    testWidgets('that the agenda may be out of date comes and goes over it: the '
        'days stay, and Retry can be pressed', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          for (var i = 0; i < 30; i++)
            eventJson(
              'ev-$i',
              'cal-mine',
              title: 'Watering round $i',
              startAt: ns(DateTime.utc(2026, 10, 7 + i ~/ 5, 13 + i % 5)),
              endAt: ns(DateTime.utc(2026, 10, 7 + i ~/ 5, 14 + i % 5)),
            ),
        ],
      );
      tester.view.physicalSize = const Size(800, 900);
      await tester.pumpAndSettle();
      Map<String, Offset> places() => {
        for (final title in find.textContaining('Watering round').evaluate())
          (title.widget as Text).data!: tester.getTopLeft(
            find.byWidget(title.widget),
          ),
      };
      final before = places();
      expect(before.length, greaterThan(5));
      final stale = find.byKey(const Key('calendar-stale'));

      session.wire.failAgenda = true;
      final agenda = session.container.read(calendarAgendaProvider.notifier);
      unawaited(agenda.refresh(owner: agenda.captureOwner()!));
      await tester.pumpAndSettle();
      expect(stale.hitTestable(), findsOneWidget);
      expect(places(), before);

      // The page's last row comes clear of it.
      final last = find.byKey(const Key('calendar-manage-calendars'));
      await tester.dragFrom(const Offset(400, 300), const Offset(0, -9000));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(last).bottom,
        lessThanOrEqualTo(tester.getRect(stale).top),
      );

      session.wire.failAgenda = false;
      final end = tester.getRect(last);
      await tester.tap(stale);
      await tester.pumpAndSettle();
      expect(stale, findsNothing);
      expect(tester.getRect(last), end);
    });

    testWidgets('that the agenda may be out of date is a row of the page where '
        'the text is too large for it to lie over the days', (tester) async {
      final session = await pumpCalendar(tester);
      tester.view.physicalSize = const Size(568, 320);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final stale = find.byKey(const Key('calendar-stale'));
      final asRow = find.descendant(
        of: find.byType(Scrollable).first,
        matching: stale,
      );
      final agenda = session.container.read(calendarAgendaProvider.notifier);
      Future<void> read({required bool fails, required double scale}) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        session.wire.failAgenda = fails;
        unawaited(agenda.refresh(owner: agenda.captureOwner()!));
        await tester.pumpAndSettle();
      }

      await read(fails: true, scale: 3);
      // Its beginning and its end can both be brought into sight.
      final list = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(asRow, 40, scrollable: list);
      final position = tester.state<ScrollableState>(list).position;
      for (final edge in <double Function(Rect)>[
        (row) => row.top,
        (row) => row.bottom,
      ]) {
        // The list knows its rows' heights only after the first jump.
        for (var i = 0; i < 2; i++) {
          position.jumpTo(position.pixels + edge(tester.getRect(stale)) - 160);
          await tester.pumpAndSettle();
        }
        expect(edge(tester.getRect(stale)), closeTo(160, 1));
      }

      await read(fails: false, scale: 1);
      expect(stale, findsNothing);
      await read(fails: true, scale: 1);
      expect(stale.hitTestable(), findsOneWidget);
      expect(asRow, findsNothing);
    });

    testWidgets('says so when there is nothing in the period, and offers a '
        'new event', (tester) async {
      await pumpCalendar(tester, configureWire: (wire) => wire.events = []);

      expect(find.byKey(const Key('calendar-empty')), findsOneWidget);
      await tester.tap(find.byKey(const Key('calendar-empty-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-editor-save')), findsOneWidget);
    });

    testWidgets('a new event starts from the navigation bar', (tester) async {
      await pumpCalendar(tester);

      expect(
        find.byWidgetPredicate(
          (widget) => widget is AdaptiveTooltip && widget.message == 'New Event',
        ),
        findsOneWidget,
      );
      // One stop for a screen reader, though the tooltip has the same words.
      expect(
        find.semantics.byPredicate((node) {
          final data = node.getSemanticsData();
          return !node.isMergedIntoParent &&
              (data.label == 'New Event' || data.tooltip == 'New Event');
        }),
        findsOne,
      );
      await tester.tap(find.byKey(const Key('calendar-add-event')));
      await tester.pumpAndSettle();
      expect(find.text('New Event'), findsWidgets);
      expect(find.byKey(const Key('calendar-editor-save')), findsOneWidget);
    });

    testWidgets('a tapped alert whose event could not be read opens it once '
        'the connection is back', (tester) async {
      final online = NotifierProvider<_Online, bool>(_Online.new);
      final session = await pumpCalendar(
        tester,
        openEvent: (
          eventId: 'ev-mine',
          startAtNs: 1791320967123456789,
          accountId: calendarTestServer.id,
        ),
        configureWire: (wire) => wire.failLookups = true,
        overrides: [isOnlineProvider.overrideWith((ref) => ref.watch(online))],
      );
      expect(find.byKey(const Key('calendar-event-title')), findsNothing);

      final failed = session.wire.lookupsAnswered;
      session.wire.failLookups = false;
      session.container.read(online.notifier).set(true);
      await session.wire.answerLookups(tester, failed + 1);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-title')), findsOneWidget);
    });

    testWidgets('the connection dropping and coming back while a tapped '
        'alert\'s event is read, a read that then fails is tried again', (
      tester,
    ) async {
      final online = NotifierProvider<_Online, bool>(_Online.new);
      final session = await pumpCalendar(
        tester,
        openEvent: (
          eventId: 'ev-mine',
          startAtNs: 1791320967123456789,
          accountId: calendarTestServer.id,
        ),
        configureWire: (wire) => wire.failLookups = true,
        overrides: [isOnlineProvider.overrideWith((ref) => ref.watch(online))],
      );
      // The agenda is in and the first reads failed: nothing is out.
      final failed = session.wire.lookupsAnswered;
      final hold = Completer<void>();
      session.wire
        ..failLookups = false
        ..holdLookups = hold;
      session.container.read(online.notifier).set(true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(session.wire.lookupsAsked, failed + 1, reason: 'held at the wire');

      // While that read is out, the connection drops and comes back.
      for (final value in [false, true]) {
        session.container.read(online.notifier).set(value);
        await tester.pump();
      }
      session.wire.holdLookups = null;
      hold.completeError(StateError('the connection dropped'));
      await session.wire.answerLookups(tester, failed + 2);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-title')), findsOneWidget);
    });

    testWidgets('a tapped alert\'s event is read when the agenda could not '
        'be, and says that the calendar could not be loaded, and nothing while '
        'it still loads', (tester) async {
      final session = await pumpCalendar(
        tester,
        openEvent: (
          eventId: 'ev-mine',
          startAtNs: 1791320967123456789,
          accountId: calendarTestServer.id,
        ),
        configureWire: (wire) => wire.failAgenda = true,
        overrides: [isOnlineProvider.overrideWithValue(true)],
      );
      await session.wire.answerLookups(tester, 1);
      await tester.pumpAndSettle();
      final sheet = find.ancestor(
        of: find.byKey(const Key('calendar-event-title')),
        matching: find.byType(CalendarEventSheet),
      );
      final unsure = find.descendant(
        of: sheet,
        matching: find.text('Could not load the calendar.'),
      );
      expect(unsure, findsOneWidget);
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);

      final held = session.wire.holdAgenda = Completer<void>();
      session.wire.failAgenda = false;
      final agenda = session.container.read(calendarAgendaProvider.notifier);
      unawaited(agenda.refresh(owner: agenda.captureOwner()!));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(sheet, findsOneWidget);
      expect(unsure, findsNothing);
      expect(find.text("You can't change this event."), findsNothing);

      held.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-event-edit')), findsOneWidget);
    });

    testWidgets('a tapped alert\'s event read after another page covered it '
        'does not open over that page', (tester) async {
      final hold = Completer<void>();
      final session = await pumpCalendar(
        tester,
        openEvent: (
          eventId: 'ev-mine',
          startAtNs: 1791320967123456789,
          accountId: calendarTestServer.id,
        ),
        configureWire: (wire) => wire.holdLookups = hold,
        overrides: [isOnlineProvider.overrideWithValue(true)],
      );
      unawaited(
        session.router.pushNamed<void>(
          RouteNames.scheduledTaskDetail,
          pathParameters: {'id': 'task-1'},
        ),
      );
      await tester.pumpAndSettle();

      hold.complete();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-title')), findsNothing);
      expect(find.byKey(calendarScheduledTaskKey('task-1')), findsOneWidget);
    });
  });

  group('who may open it', () {
    testWidgets('anyone the server allows, with Advanced off', (tester) async {
      final session = await pumpCalendar(tester);

      expect(
        session.container.read(appSettingsProvider).advancedFeaturesEnabled,
        isFalse,
      );
      expect(find.byKey(const Key('calendar-range')), findsOneWidget);
    });

    testWidgets('a server or account without the calendar sees why', (
      tester,
    ) async {
      final off = await pumpCalendar(tester, serverEnabled: false);
      expect(find.byKey(const Key('calendar-unavailable')), findsOneWidget);
      expect(off.wire.requests, isEmpty);
    });

    testWidgets('an account without the permission sees why', (tester) async {
      final session = await pumpCalendar(
        tester,
        permissions: const {
          'features': {'calendar': false},
        },
      );

      expect(find.byKey(const Key('calendar-unavailable')), findsOneWidget);
      expect(session.wire.requests, isEmpty);
    });
  });

  group('scheduled tasks', () {
    void withScheduled(CalendarWire wire) {
      wire.virtualCalendar = true;
      wire.events = [];
      wire.scheduled = [
        scheduledEntryJson('auto_a1'),
        scheduledEntryJson(
          'run_chan',
          runId: 'r1',
          chatId: 'channel:chan-1',
          status: 'success',
          startAt: 1791300000000000000,
        ),
        scheduledEntryJson(
          'run_chat',
          runId: 'r2',
          chatId: 'chat-9',
          status: 'success',
          startAt: 1791290000000000000,
        ),
        scheduledEntryJson(
          'run_bad',
          runId: 'r3',
          status: 'error',
          startAt: 1791280000000000000,
        ),
      ];
    }

    testWidgets('are listed apart from events, with their state', (
      tester,
    ) async {
      await pumpCalendar(tester, configureWire: withScheduled);

      expect(find.text('Scheduled task'), findsNothing);
      expect(find.textContaining('Scheduled task'), findsOneWidget);
      expect(find.textContaining('Task run finished'), findsNWidgets(2));
      expect(find.textContaining('Task run failed'), findsOneWidget);
    });

    testWidgets('a future entry opens its task and nothing is mutated', (
      tester,
    ) async {
      final session = await pumpCalendar(tester, configureWire: withScheduled);

      await tester.tap(item('auto_a1|'));
      await tester.pumpAndSettle();

      expect(find.byKey(calendarScheduledTaskKey('a1')), findsOneWidget);
      expect(session.wire.writes, isEmpty);
      // Neither the entry nor its id ever reached an event route.
      expect(
        session.wire.requests.where(
          (r) => r.uri.path.contains('auto_') || r.uri.path.contains('run_'),
        ),
        isEmpty,
      );
    });

    // The shell is already mounted under the calendar whatever the user came
    // from. A flat test router would not notice a page pushed into it twice.
    for (final (underneath, shellLocation) in [
      ('chat', Routes.chat),
      ('another channel', '/channel/other'),
    ]) {
      testWidgets('a channel result opens the channel over $underneath', (
        tester,
      ) async {
        final session = await pumpCalendar(
          tester,
          configureWire: withScheduled,
          shellLocation: shellLocation,
        );

        await tester.tap(item('run_chan|'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(calendarShellKey), findsOneWidget);
        expect(find.byKey(calendarChannelKey('chan-1')), findsOneWidget);
        expect(session.container.read(sidebarOverlayDismissRequestProvider), 1);
        expect(session.wire.writes, isEmpty);
      });
    }

    testWidgets('a chat result opens that chat in the shell', (tester) async {
      final session = await pumpCalendar(tester, configureWire: withScheduled);

      await tester.tap(item('run_chat|'));
      await tester.pumpAndSettle();

      expect(FakeSelection.selected.single.id, 'chat-9');
      expect(find.byKey(calendarShellKey), findsOneWidget);
      expect(find.byKey(calendarChatKey), findsOneWidget);
      // Settings opened over a phone's open sidebar, which closes too.
      expect(session.container.read(sidebarOverlayDismissRequestProvider), 1);
    });

    testWidgets('a run with no result opens its task', (tester) async {
      await pumpCalendar(tester, configureWire: withScheduled);

      await tester.tap(item('run_bad|'));
      await tester.pumpAndSettle();

      expect(find.byKey(calendarScheduledTaskKey('a1')), findsOneWidget);
    });

    testWidgets('are not offered to an account without scheduled tasks', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: withScheduled,
        permissions: const {
          'features': {'calendar': true, 'automations': false},
        },
      );

      expect(item('auto_a1|'), findsNothing);
      expect(find.textContaining('Task run'), findsNothing);
    });
  });

  group('an invitation', () {
    // The agenda lists an event the account only attends even when it has no
    // grant on its calendar; the detail route would refuse it.
    void withInvitation(CalendarWire wire) {
      wire.events = [
        eventJson(
          'ev-invite',
          'cal-hidden',
          title: 'Board meeting',
          owner: 'user-9',
          attendees: [attendeeJson('ev-invite', 'user-1')],
        ),
      ];
    }

    testWidgets('is answered from the agenda copy without a detail read', (
      tester,
    ) async {
      final session = await pumpCalendar(tester, configureWire: withInvitation);
      expect(find.text('No response yet'), findsOneWidget);

      await tester.tap(item('ev-invite|'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-title')), findsOneWidget);
      // It cannot be edited or deleted, only answered.
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
      expect(find.byKey(const Key('calendar-event-delete')), findsNothing);
      expect(find.byKey(const Key('calendar-event-read-only')), findsOneWidget);
      expect(
        find.text(
          "You can't change this event. You can still answer an invitation.",
        ),
        findsOneWidget,
      );
      expect(
        session.wire.requests.where(
          (r) => r.uri.path == '/api/v1/calendars/events/ev-invite',
        ),
        isEmpty,
      );

      await tester.tap(rsvp('Maybe'));
      await tester.pumpAndSettle();

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/ev-invite/rsvp');
      expect(write.data, {'status': 'tentative'});
      expect(
        session.wire.stored('ev-invite')!['attendees'][0]['status'],
        'tentative',
      );
      expect(find.text('Maybe'), findsWidgets);
    });

    testWidgets('at a large text size is answered from a row, which says so '
        'before there is an answer', (tester) async {
      final session = await pumpCalendar(tester, configureWire: withInvitation);
      tester.view.physicalSize = const Size(402, 3200);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      await tester.tap(item('ev-invite|'));
      await tester.pumpAndSettle();
      //PIC rsvp-none

      await tester.tap(rsvp('No response yet'));
      await tester.pumpAndSettle();
      //PIC rsvp-menu
      await tester.tap(find.text('Maybe'));
      await tester.pumpAndSettle();
      //PIC rsvp-maybe
      expect(session.wire.writes.single.data, {'status': 'tentative'});
      expect(rsvp('Maybe'), findsOneWidget);
      expect(rsvp('No response yet'), findsNothing);
    });

    testWidgets('an answer shows with the tap, and the newest of two counts', (
      tester,
    ) async {
      final session = await pumpCalendar(tester, configureWire: withInvitation);
      CalendarRsvp shown() => tester
          .widget<AdaptiveSegmentedSelector<CalendarRsvp>>(
            find.byKey(const Key('calendar-rsvp')),
          )
          .value;

      await tester.tap(item('ev-invite|'));
      await tester.pumpAndSettle();
      final gate = Completer<void>();
      session.wire.holdWrites = gate;
      await tester.tap(rsvp('Going'));
      await tester.pump();
      expect(shown(), CalendarRsvp.accepted);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(session.wire.writes, hasLength(1));

      await tester.tap(rsvp('Maybe'));
      await tester.pump();
      expect(shown(), CalendarRsvp.tentative);

      gate.complete();
      await tester.pumpAndSettle();
      expect(session.wire.writes.map((write) => write.data), [
        {'status': 'accepted'},
        {'status': 'tentative'},
      ]);
      expect(shown(), CalendarRsvp.tentative);
      expect(find.byKey(const Key('calendar-event-error')), findsNothing);
    });

    testWidgets('an earlier answer that ends last does not take its place', (
      tester,
    ) async {
      final session = await pumpCalendar(tester, configureWire: withInvitation);
      await tester.tap(item('ev-invite|'));
      await tester.pumpAndSettle();

      // Going is taken; the agenda is slow to be read after it.
      final slow = session.wire.holdAgenda = Completer<void>();
      await tester.tap(rsvp('Going'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      session.wire.holdAgenda = null;
      await tester.tap(rsvp('Maybe'));
      await tester.pumpAndSettle();
      slow.complete();
      await tester.pumpAndSettle();

      expect(session.wire.writes, hasLength(2));
      expect(
        tester
            .widget<AdaptiveSegmentedSelector<CalendarRsvp>>(
              find.byKey(const Key('calendar-rsvp')),
            )
            .value,
        CalendarRsvp.tentative,
      );
    });

    testWidgets(
      'an RSVP refused once the sheet is closed, or closes, is told over the '
      'app, by name, until a newer answer was taken',
      (tester) async {
        final refusal = notice('your answer to “Board meeting”');
        for (final (switched, closing, answersAgain) in [
          (false, false, false),
          (false, true, false),
          (true, false, false),
          (false, false, true),
        ]) {
          final session = await pumpCalendar(
            tester,
            configureWire: withInvitation,
          );
          await tester.tap(item('ev-invite|'));
          await tester.pumpAndSettle();
          final hold = session.wire.holdWrites = Completer<void>();
          await tester.tap(rsvp('Going'));
          await tester.pump();
          await tester.tap(find.byTooltip('Close').last);
          closing ? await tester.pump() : await tester.pumpAndSettle();
          expect(
            find.byType(CalendarEventSheet),
            closing ? findsOneWidget : findsNothing,
          );
          if (switched) session.switchAccount();
          // The refusal waits behind another notice.
          final earlier = answersAgain
              ? AdaptiveSnackBar.show(
                  NavigationService.context!,
                  message: 'Earlier',
                  duration: const Duration(minutes: 1),
                )
              : null;
          session.wire.rejectWrites = (status: 403, detail: 'Access denied');
          hold.complete();
          await tester.pumpAndSettle();
          if (answersAgain) {
            session.wire.rejectWrites = null;
            await tester.tap(item('ev-invite|'));
            await tester.pumpAndSettle();
            await tester.tap(rsvp('Maybe'));
            await tester.pumpAndSettle();
            await tester.tap(find.byTooltip('Close').last);
            await tester.pumpAndSettle();
            earlier!();
            await tester.pumpAndSettle();
          }

          expect(
            refusal,
            switched || answersAgain ? findsNothing : findsOneWidget,
          );
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          expect(refusal, findsNothing);
        }
      },
    );

    for (final open in [true, false]) {
      testWidgets(
        'an RSVP replaced by one from a sheet opened since leaves its refusal to '
        'that, which is ${open ? 'open' : 'closed by then, too'}',
        (tester) async {
          final session = await pumpCalendar(
            tester,
            configureWire: withInvitation,
          );
          final hold = session.wire.holdWrites = Completer<void>();
          for (final (answer, closes) in [('Going', true), ('Maybe', !open)]) {
            await tester.tap(item('ev-invite|'));
            await tester.pumpAndSettle();
            await tester.tap(rsvp(answer));
            await tester.pump();
            if (!closes) continue;
            await tester.tap(find.byTooltip('Close').last);
            await tester.pumpAndSettle();
          }
          session.wire.rejectWrites = (status: 403, detail: 'Access denied');
          hold.complete();
          await tester.pumpAndSettle();

          final refusal = notice('your answer to “Board meeting”');
          expect(refusal, open ? findsNothing : findsOneWidget);
          expect(
            find.byKey(const Key('calendar-event-error')),
            open ? findsOneWidget : findsNothing,
          );
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          expect(refusal, findsNothing);
        },
      );
    }

    testWidgets('a refused RSVP says so and changes nothing', (tester) async {
      final session = await pumpCalendar(tester, configureWire: withInvitation);
      session.wire.rejectWrites = (status: 404, detail: 'Not an attendee');

      await tester.tap(item('ev-invite|'));
      await tester.pumpAndSettle();
      await tester.tap(rsvp('Going'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-error')), findsOneWidget);
      // The refused answer is not left looking chosen.
      expect(
        tester
            .widget<AdaptiveSegmentedSelector<CalendarRsvp>>(
              find.byKey(const Key('calendar-rsvp')),
            )
            .value,
        CalendarRsvp.pending,
      );
      expect(
        session.wire.stored('ev-invite')!['attendees'][0]['status'],
        'pending',
      );
    });

    testWidgets('a newly invited person answers from the refreshed event', (
      tester,
    ) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson(
            'ev-orbit',
            'cal-ro',
            title: 'Orbit review',
            owner: 'user-9',
          ),
        ],
      );
      session.wire.events = [
        eventJson(
          'ev-orbit',
          'cal-ro',
          title: 'Orbit review',
          owner: 'user-9',
          attendees: [attendeeJson('ev-orbit', 'user-1')],
        ),
      ];
      await tester.tap(item('ev-orbit|'));
      await tester.pumpAndSettle();
      await tester.tap(rsvp('Going'));
      await tester.pumpAndSettle();
      expect(session.wire.writes.single.data, {'status': 'accepted'});
    });

    testWidgets('an invited person with read-only access can still answer', (
      tester,
    ) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson(
            'ev-ro',
            'cal-ro',
            title: 'Open house',
            owner: 'user-9',
            attendees: [attendeeJson('ev-ro', 'user-1')],
          ),
        ],
      );

      await tester.tap(item('ev-ro|'));
      await tester.pumpAndSettle();
      await tester.tap(rsvp("Can't Go"));
      await tester.pumpAndSettle();

      expect(session.wire.writes.single.uri.path, endsWith('/ev-ro/rsvp'));
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
    });
  });

  group('an event the account may change', () {
    for (final stale in [false, true]) {
      testWidgets('can be edited and deleted'
          '${stale ? ' from a calendar that is out of date' : ''}', (
        tester,
      ) async {
        final session = await pumpCalendar(tester);
        if (stale) {
          session.wire.failAgenda = true;
          final agenda = session.container.read(
            calendarAgendaProvider.notifier,
          );
          unawaited(agenda.refresh(owner: agenda.captureOwner()!));
          await tester.pumpAndSettle();
        }
        expect(
          find.byKey(const Key('calendar-stale')),
          stale ? findsOneWidget : findsNothing,
        );

        await tester.tap(item('ev-mine|'));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('calendar-event-edit')), findsOneWidget);
        expect(find.byKey(const Key('calendar-event-delete')), findsOneWidget);
      });
    }

    testWidgets('an answer on its way holds Edit without showing it as '
        'loading', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson(
            'ev-mine',
            'cal-mine',
            attendees: [attendeeJson('ev-mine', 'user-1')],
          ),
        ],
      );
      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();
      ConduitButton edit() => tester.widget<ConduitButton>(
        find.byKey(const Key('calendar-event-edit')),
      );
      expect(edit().isLoading, isFalse);

      final gate = Completer<void>();
      session.wire.holdWrites = gate;
      await tester.tap(rsvp('Going'));
      await tester.pump();
      expect(edit().onPressed, isNull);
      expect(edit().isLoading, isFalse);

      gate.complete();
      await tester.pumpAndSettle();
      expect(edit().onPressed, isNotNull);

      // Fetching the event to edit is what shows on Edit.
      final read = Completer<void>();
      session.wire.holdEventReads = read;
      await tester.tap(find.byKey(const Key('calendar-event-edit')));
      await tester.pump();
      expect(edit().isLoading, isTrue);
      read.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-editor-save')), findsOneWidget);
    });

    testWidgets('an event in a read-only calendar can be neither', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) =>
            wire.events = [eventJson('ev-ro', 'cal-ro', title: 'Holiday')],
      );

      await tester.tap(item('ev-ro|'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
      expect(find.byKey(const Key('calendar-event-delete')), findsNothing);
      expect(find.text("You can't change this event."), findsOneWidget);
    });

    testWidgets('shows its details as rows and its actions stacked, after a '
        'loading indicator', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson(
            'ev-mine',
            'cal-mine',
            title: 'Planning',
            attendees: [attendeeJson('ev-mine', 'user-3')],
          ),
        ],
      );
      final gate = Completer<void>();
      session.wire.holdEventReads = gate;

      await tester.tap(item('ev-mine|'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const Key('calendar-event-loading')), findsOneWidget);
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
      gate.complete();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-loading')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-event-calendar')),
          matching: find.text('Personal'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-event-invited')),
          matching: find.text('1'),
        ),
        findsOneWidget,
      );
      final edit = tester.getRect(find.byKey(const Key('calendar-event-edit')));
      final delete = tester.getRect(
        find.byKey(const Key('calendar-event-delete')),
      );
      expect(delete.top, greaterThan(edit.bottom));
      expect(delete.width, edit.width);
    });

    testWidgets('an untitled event is named in the delete question', (
      tester,
    ) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) =>
            wire.events = [eventJson('ev-mine', 'cal-mine', title: '')],
      );

      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();

      expect(
        find.text('Delete Untitled Event? This cannot be undone.'),
        findsOneWidget,
      );
    });

    testWidgets('a refused detail read keeps the agenda copy, turns editing '
        'off and refreshes the agenda', (tester) async {
      final session = await pumpCalendar(tester);
      final before = session.wire.agendaRequests.length;
      session.wire.denyDetail = true;

      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-title')), findsOneWidget);
      expect(find.text('Planning'), findsWidgets);
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
      expect(find.byKey(const Key('calendar-event-delete')), findsNothing);
      expect(session.wire.agendaRequests.length, greaterThan(before));
    });

    testWidgets('an event deleted elsewhere says so and refreshes', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      session.wire.events.clear();
      final before = session.wire.agendaRequests.length;

      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('calendar-event-gone')), findsOneWidget);
      expect(find.byKey(const Key('calendar-event-edit')), findsNothing);
      expect(session.wire.agendaRequests.length, greaterThan(before));
    });

    testWidgets('deleting asks first and then removes the event', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();
      // Declining deletes nothing.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(session.wire.writes, isEmpty);

      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ConduitTextButton, 'Delete'));
      await tester.pumpAndSettle();

      final write = session.wire.writes.single;
      expect(write.method, 'DELETE');
      expect(write.uri.path, '/api/v1/calendars/events/ev-mine/delete');
      expect(session.wire.events, isEmpty);
      expect(item('ev-mine|'), findsNothing);
    });

    testWidgets('a deleted event goes with its sheet at once, and one the '
        'server keeps is back and told of', (tester) async {
      final session = await pumpCalendar(tester);
      final refusal = notice('Could not delete this event.');
      final gate = session.wire.holdWrites = Completer<void>();
      await tester.tap(item('ev-mine|'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ConduitTextButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(item('ev-mine|'), findsNothing);
      expect(find.byKey(const Key('calendar-event-delete')), findsNothing);
      expect(refusal, findsNothing);

      gate.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(item('ev-mine|'), findsOneWidget);
      expect(refusal, findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('a series is edited and deleted as a whole', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.events = [
            eventJson(
              'series-1',
              'cal-mine',
              title: 'Weekly sync',
              rrule: 'FREQ=WEEKLY',
            ),
          ];
          wire.agendaOverride = [
            eventJson(
              'series-1',
              'cal-mine',
              title: 'Weekly sync',
              rrule: 'FREQ=WEEKLY',
              instanceId: 'series-1_1',
            ),
          ];
        },
      );

      await tester.tap(item('series-1|series-1_1'));
      await tester.pumpAndSettle();

      expect(find.text('Edit Series'), findsOneWidget);
      expect(find.text('Delete Series'), findsOneWidget);
      expect(find.byKey(const Key('calendar-event-repeat')), findsOneWidget);

      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ConduitTextButton, 'Delete Series'));
      await tester.pumpAndSettle();

      expect(
        session.wire.writes.single.uri.path,
        '/api/v1/calendars/events/series-1/delete',
      );
    });
  });
}

/// Whether the device is online, offline until the test says otherwise.
class _Online extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}
