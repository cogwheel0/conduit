import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/utility_components.dart';
import 'package:conduit/shared/widgets/sheet_column.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/features/calendar/views/calendar_event_sheet.dart';
import 'package:conduit/features/calendar/views/calendar_event_editor.dart';
import 'package:conduit/features/calendar/views/calendar_calendars_sheet.dart';

import 'dart:async';

import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'calendar_harness.dart';

const _save = Key('calendar-editor-save');

Future<void> openAdd(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('calendar-add-event')));
  await tester.pumpAndSettle();
}

Future<void> openEdit(WidgetTester tester, {String event = 'ev-mine|'}) async {
  await tester.tap(find.byKey(Key('calendar-item-$event')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('calendar-event-edit')));
  await tester.pumpAndSettle();
}

Future<void> typeInto(WidgetTester tester, String key, String text) async {
  await tester.enterText(find.byKey(Key(key)), text);
  await tester.pump();
}

bool saveEnabled(WidgetTester tester) =>
    tester.widget<ConduitButton>(find.byKey(_save)).onPressed != null;

Future<void> tapSave(WidgetTester tester) async {
  await tester.tap(find.byKey(_save));
  await tester.pumpAndSettle();
}

Future<void> chooseRepeat(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(const Key('calendar-editor-repeat')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(Key('calendar-editor-repeat-$name')));
  await tester.pumpAndSettle();
}

String repeatValue(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('calendar-editor-repeat-value')))
    .data!;

const _discardTitle = 'Discard changes?';

void main() {
  testWidgets('the calendar\'s sheets close for a tapped notification, but not '
      'with something typed in them', (tester) async {
    final session = await pumpCalendar(tester);
    final owner = session.container
        .read(calendarAgendaProvider.notifier)
        .captureOwner()!;
    for (final (open, field) in [
      (
        () => showCalendarsSheet(NavigationService.context!, owner: owner),
        'calendar-new-name',
      ),
      (
        () => showCalendarEventEditor(NavigationService.context!, owner: owner),
        'calendar-editor-title',
      ),
    ]) {
      open().ignore();
      await tester.pumpAndSettle();
      final form = find.byKey(const Key('calendar-new-calendar'));
      if (form.evaluate().isNotEmpty) {
        await tester.tap(form);
        await tester.pumpAndSettle();
      }
      await typeInto(tester, field, 'Harbour');
      expect(NavigationService.closeOverChat(), isFalse, reason: field);
      await tester.pumpAndSettle();
      expect(find.text('Harbour'), findsOneWidget);
      await typeInto(tester, field, '');
      expect(NavigationService.closeOverChat(), isTrue, reason: field);
      await tester.pumpAndSettle();
      expect(find.byKey(Key(field)), findsNothing);
    }

    await tester.tap(find.byKey(const Key('calendar-item-ev-mine|')));
    await tester.pumpAndSettle();
    final event = find.byType(CalendarEventSheet);
    expect(event, findsOneWidget);
    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    expect(event, findsNothing);
  });

  group('creating', () {
    testWidgets('sends the title with the next hour in the device zone and '
        'shows the new event', (tester) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      // Nothing can be saved without a title.
      expect(saveEnabled(tester), isFalse);
      await typeInto(tester, 'calendar-editor-title', '  Standup ');
      expect(saveEnabled(tester), isTrue);
      await tapSave(tester);

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/create');
      // It is 06:00 at UTC-4, so the next hour is 07:00 to 08:00.
      expect(write.data, {
        'calendar_id': 'cal-mine',
        'title': 'Standup',
        'start_at': 1791284400000000000,
        'end_at': 1791288000000000000,
        'all_day': false,
      });
      // The sheet closed and the agenda shows what the server now holds.
      expect(find.byKey(_save), findsNothing);
      expect(find.text('Standup'), findsOneWidget);
    });

    testWidgets('a blank title is explained beside the field once it was '
        'touched, and nothing can be sent', (tester) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      // The title is focused for typing, and nothing is flagged yet.
      final title = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-title')),
          matching: find.byType(EditableText),
        ),
      );
      expect(title.focusNode.hasFocus, isTrue);
      expect(title.textInputAction, TextInputAction.next);
      expect(find.text('Enter a title.'), findsNothing);

      await typeInto(tester, 'calendar-editor-title', 'x');
      await typeInto(tester, 'calendar-editor-title', '');
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-title')),
          matching: find.text('Enter a title.'),
        ),
        findsOneWidget,
      );
      expect(saveEnabled(tester), isFalse);
      await tester.tap(find.byKey(_save), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(session.wire.writes, isEmpty);
    });

    testWidgets('the first edit keeps the field being typed in', (
      tester,
    ) async {
      await pumpCalendar(tester);
      await openEdit(tester);
      final location = find.descendant(
        of: find.byKey(const Key('calendar-editor-location')),
        matching: find.byType(EditableText),
      );
      await tester.tap(location);
      await tester.pump();

      // The edit makes the form dirty, which must not rebuild the field and
      // drop its focus mid-word.
      await tester.enterText(location, 'R');
      await tester.pump();
      expect(tester.widget<EditableText>(location).focusNode.hasFocus, isTrue);
    });

    testWidgets('moving on before typing a title flags nothing', (
      tester,
    ) async {
      await pumpCalendar(tester);
      await openAdd(tester);

      // Setting the date first is not a missing title.
      await tester.tap(find.byKey(const Key('calendar-editor-start-date')));
      await tester.pumpAndSettle();
      expect(find.text('Enter a title.'), findsNothing);
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-editor-location')));
      await tester.pumpAndSettle();
      expect(find.text('Enter a title.'), findsNothing);
      expect(saveEnabled(tester), isFalse);
    });

    testWidgets('an all-day event is written from midnight to 23:59', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Holiday');
      await tester.tap(find.byKey(const Key('calendar-editor-all-day')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-editor-start-time')), findsNothing);
      await tapSave(tester);

      expect(session.wire.writes.single.data, {
        'calendar_id': 'cal-mine',
        'title': 'Holiday',
        'start_at': 1791259200000000000,
        'end_at': 1791345540000000000,
        'all_day': true,
      });
    });

    testWidgets('an end that was removed is not sent, and adding one again '
        'ends where the event starts', (tester) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Reminder');
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-editor-end-date')), findsNothing);
      expect(find.byKey(const Key('calendar-editor-end-time')), findsNothing);
      await tapSave(tester);

      // Written as it is for a timed event with no end: the key is absent.
      expect(session.wire.writes.single.data, {
        'calendar_id': 'cal-mine',
        'title': 'Reminder',
        'start_at': 1791284400000000000,
        'all_day': false,
      });

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Again');
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-editor-add-end')));
      await tester.pumpAndSettle();
      await tapSave(tester);

      expect(
        (session.wire.writes.last.data as Map<String, dynamic>)['end_at'],
        1791284400000000000,
      );
    });

    testWidgets('an all-day event whose end was removed is sent without one', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Holiday');
      await tester.tap(find.byKey(const Key('calendar-editor-all-day')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      await tapSave(tester);

      expect(session.wire.writes.single.data, {
        'calendar_id': 'cal-mine',
        'title': 'Holiday',
        'start_at': 1791259200000000000,
        'all_day': true,
      });
    });

    testWidgets('a repeat is sent as the rule Open WebUI writes', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Weekly sync');
      expect(repeatValue(tester), 'Does Not Repeat');
      await chooseRepeat(tester, 'weekly');
      expect(repeatValue(tester), 'Weekly');
      expect(
        find.byKey(const Key('calendar-editor-recurrence-note')),
        findsOneWidget,
      );
      await tapSave(tester);

      expect(
        (session.wire.writes.single.data as Map<String, dynamic>)['rrule'],
        'FREQ=WEEKLY',
      );
    });

    testWidgets('chosen people are invited without any response set', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);

      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Review');
      await tester.tap(find.byKey(const Key('calendar-editor-add-people')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).last, 'grace');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('workspace-principal-user-user-2')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Grace Hopper'), findsOneWidget);
      await tapSave(tester);

      expect(
        (session.wire.writes.single.data as Map<String, dynamic>)['attendees'],
        [
          {'user_id': 'user-2'},
        ],
      );
    });

    testWidgets('a calendar still to be chosen is pointed out beside it', (
      tester,
    ) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.calendars = [
            calendarJson(
              'cal-ro',
              'user-9',
              name: 'Holidays',
              grants: [grant('user', 'user-1', 'read')],
            ),
          ];
          wire.events = [];
        },
      );
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Standup');
      expect(find.text('Choose a calendar.'), findsNothing);

      // A calendar shared for writing arrives while the editor is open, so
      // there is one to choose but none is chosen yet.
      session.wire.calendars = [
        ...session.wire.calendars,
        calendarJson(
          'cal-rw',
          'user-9',
          name: 'Team',
          grants: [grant('user', 'user-1', 'write')],
        ),
      ];
      final agenda = session.container.read(calendarAgendaProvider.notifier);
      unawaited(agenda.refresh(owner: agenda.captureOwner()!));
      await tester.pumpAndSettle();

      expect(saveEnabled(tester), isFalse);
      expect(
        find.byKey(const Key('calendar-editor-no-calendar')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-calendar-error')),
          matching: find.text('Choose a calendar.'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('calendar-editor-calendar')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Team').last);
      await tester.pumpAndSettle();
      expect(find.text('Choose a calendar.'), findsNothing);
      expect(saveEnabled(tester), isTrue);
    });

    testWidgets('an account with no calendar to write to creates one first', (
      tester,
    ) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.calendars = [
            calendarJson(
              'cal-ro',
              'user-9',
              name: 'Holidays',
              grants: [grant('user', 'user-1', 'read')],
            ),
          ];
          wire.events = [];
        },
      );

      await openAdd(tester);
      expect(
        find.byKey(const Key('calendar-editor-no-calendar')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('calendar-editor-calendar')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('calendar-new-name')),
        'Work',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('calendar-create-calendar')));
      await tester.pumpAndSettle();

      final create = session.wire.writes.single;
      expect(create.uri.path, '/api/v1/calendars/create');
      expect(create.data, {'name': 'Work', 'color': '#3b82f6'});
      // The new calendar was chosen for the event.
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-calendar')),
          matching: find.text('Work'),
        ),
        findsOneWidget,
      );

      await typeInto(tester, 'calendar-editor-title', 'First event');
      await tapSave(tester);
      expect(
        (session.wire.writes.last.data as Map<String, dynamic>)['calendar_id'],
        'cal-new-1',
      );
    });

    testWidgets('a calendar chosen in place of a new one asks first, and waits '
        'while that is made', (tester) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await tester.tap(find.byKey(const Key('calendar-editor-calendar')));
      await tester.pumpAndSettle();
      final other = find.byKey(const Key('calendar-pick-cal-rw'));
      final l10n = AppLocalizations.of(tester.element(other))!;
      await tester.tap(find.byKey(const Key('calendar-new-calendar')));
      await tester.pumpAndSettle();
      final name = find.byKey(const Key('calendar-new-name'));
      await tester.enterText(name, 'Gym');
      await tester.pump();
      await tester.tap(other);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.workspaceEditorKeepEditing));
      await tester.pumpAndSettle();
      expect(find.text('Gym'), findsOneWidget);

      final made = session.wire.holdWrites = Completer<void>();
      await tester.tap(find.byKey(const Key('calendar-create-calendar')));
      await tester.pump();
      await tester.tap(other, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 400));
      expect(name, findsOneWidget);
      expect(find.text(l10n.workspaceEditorDiscardTitle), findsNothing);
      made.complete();
      await tester.pumpAndSettle();
      expect(name, findsNothing);

      await tester.tap(find.byKey(const Key('calendar-editor-calendar')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-new-calendar')));
      await tester.pumpAndSettle();
      await tester.enterText(name, 'Gym again');
      await tester.pump();
      final title = tester.widget<UtilitySelectionRow>(other).title;
      await tester.tap(other);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.workspaceEditorDiscardConfirm));
      await tester.pumpAndSettle();
      expect(other, findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-calendar')),
          matching: find.text(title),
        ),
        findsOneWidget,
      );
    });
  });

  group('editing', () {
    testWidgets('a title edit sends only the title and leaves the stored '
        'nanoseconds alone', (tester) async {
      final session = await pumpCalendar(tester);

      await openEdit(tester);
      expect(saveEnabled(tester), isFalse);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      await tapSave(tester);

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/ev-mine/update');
      expect(write.data, {'title': 'Renamed'});
      final stored = session.wire.stored('ev-mine')!;
      expect(stored['title'], 'Renamed');
      expect(stored['start_at'], 1791320967123456789);
      expect(stored['end_at'], 1791324567987654321);
    });

    testWidgets('removing the end of a saved event clears it and nothing '
        'else', (tester) async {
      final session = await pumpCalendar(tester);

      await openEdit(tester);
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-editor-add-end')), findsOneWidget);
      expect(saveEnabled(tester), isTrue);
      await tapSave(tester);

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/ev-mine/update');
      expect(write.data, {'end_at': null});
      final stored = session.wire.stored('ev-mine')!;
      expect(stored['end_at'], isNull);
      expect(stored['start_at'], 1791320967123456789);
    });

    testWidgets('removing the end of an all-day or repeating event leaves '
        'its day and repeat alone', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson('ev-day', 'cal-mine', title: 'Offsite', allDay: true),
          eventJson(
            'ev-weekly',
            'cal-mine',
            title: 'Sync',
            rrule: 'FREQ=WEEKLY',
          ),
        ],
      );

      await openEdit(tester, event: 'ev-day|');
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      await tapSave(tester);
      expect(session.wire.writes.single.data, {'end_at': null});
      session.wire.requests.clear();

      await openEdit(tester, event: 'ev-weekly|');
      expect(repeatValue(tester), 'Weekly');
      await tester.tap(find.byKey(const Key('calendar-editor-remove-end')));
      await tester.pumpAndSettle();
      await tapSave(tester);

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/ev-weekly/update');
      expect(write.data, {'end_at': null});
      expect(session.wire.stored('ev-weekly')!['rrule'], 'FREQ=WEEKLY');
    });

    testWidgets('the end cannot be removed while the save is in flight', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      final gate = Completer<void>();
      session.wire.holdWrites = gate;

      await tester.tap(find.byKey(_save));
      await tester.pump(const Duration(milliseconds: 50));
      expect(session.wire.writes, hasLength(1));
      await tester.tap(
        find.byKey(const Key('calendar-editor-remove-end')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(find.byKey(const Key('calendar-editor-end-date')), findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect((session.wire.writes.single.data as Map)['end_at'], isNotNull);
    });

    testWidgets('a date picker opened and cancelled, or confirmed unchanged, '
        'is not an edit', (tester) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);

      await tester.tap(find.byKey(const Key('calendar-editor-start-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(saveEnabled(tester), isFalse);

      await tester.tap(find.byKey(const Key('calendar-editor-start-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(saveEnabled(tester), isFalse);
      expect(session.wire.writes, isEmpty);
    });

    testWidgets('moving the start moves the end with it to keep the length', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);

      await tester.tap(find.byKey(const Key('calendar-editor-start-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('8'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tapSave(tester);

      // 17:09 and 18:09 on Oct 8 at UTC-4: the minute chosen, no seconds.
      expect(session.wire.writes.single.data, {
        'start_at': 1791493740000000000,
        'end_at': 1791497340000000000,
      });
    });

    testWidgets('on iOS 26 the dates are system pills edited in place', (
      tester,
    ) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final session = await pumpCalendar(tester);
      await openEdit(tester);
      AdaptiveCompactDatePicker pill(String key) =>
          tester.widget<AdaptiveCompactDatePicker>(find.byKey(Key(key)));

      final start = pill('calendar-editor-start-date');
      expect(pill('calendar-editor-start-time').value, start.value);
      // UIKit answers in the value's zone, keeping the time of day.
      start.onChanged!(
        DateTime.utc(2026, 10, 8, start.value.hour, start.value.minute),
      );
      await tester.pumpAndSettle();
      await tapSave(tester);

      // As with the picker sheet: the end moves along to keep the length.
      expect(session.wire.writes.single.data, {
        'start_at': 1791493740000000000,
        'end_at': 1791497340000000000,
      });
    });

    testWidgets('a series is edited from its stored record, not the '
        'occurrence, and keeps a rule the editor cannot write', (tester) async {
      const rule = 'RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=TU';
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) {
          wire.events = [
            eventJson('series-1', 'cal-mine', title: 'Sync', rrule: rule),
          ];
          // The occurrence is a week after the series' own start.
          wire.agendaOverride = [
            eventJson(
              'series-1',
              'cal-mine',
              title: 'Sync',
              rrule: rule,
              instanceId: 'series-1_1',
              startAt: 1791320967123456789 + 7 * 86400000000000,
              endAt: 1791324567987654321 + 7 * 86400000000000,
            ),
          ];
        },
      );

      await openEdit(tester, event: 'series-1|series-1_1');

      // The editor shows the series' start (Oct 6), not the occurrence's.
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-start-date')),
          matching: find.text('Tue, Oct 6'),
        ),
        findsOneWidget,
      );
      // A rule the editor cannot write is named, not shown raw.
      expect(repeatValue(tester), 'Custom Repeat');
      expect(find.textContaining('INTERVAL'), findsNothing);
      expect(
        find.byKey(const Key('calendar-editor-recurrence-note')),
        findsOneWidget,
      );
      expect(find.textContaining('cannot be edited here'), findsOneWidget);
      await typeInto(tester, 'calendar-editor-title', 'Team sync');
      await tapSave(tester);

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/events/series-1/update');
      expect(write.data, {'title': 'Team sync'});
      expect(session.wire.stored('series-1')!['rrule'], rule);
      expect(session.wire.stored('series-1')!['start_at'], 1791320967123456789);
    });

    testWidgets('moving to a calendar offers only ones the account can write '
        'to', (tester) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);

      await tester.tap(find.byKey(const Key('calendar-editor-calendar')));
      await tester.pumpAndSettle();
      // Holidays is read-only, so the server would refuse it as a destination.
      expect(find.byKey(const Key('calendar-pick-cal-ro')), findsNothing);
      expect(find.byKey(const Key('calendar-pick-cal-mine')), findsOneWidget);
      await tester.tap(find.byKey(const Key('calendar-pick-cal-rw')));
      await tester.pumpAndSettle();
      await tapSave(tester);

      expect(session.wire.writes.single.data, {'calendar_id': 'cal-rw'});
    });

    testWidgets('an unchanged attendee list is not replaced, and a changed '
        'one keeps what is known about the people', (tester) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.events = [
          eventJson(
            'ev-mine',
            'cal-mine',
            attendees: [
              attendeeJson(
                'ev-mine',
                'user-3',
                status: 'accepted',
                meta: {'role': 'optional'},
              ),
            ],
          ),
        ],
      );

      await openEdit(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      await tapSave(tester);
      expect(session.wire.writes.single.data, {'title': 'Renamed'});
      session.wire.requests.clear();

      await openEdit(tester);
      await tester.tap(find.byKey(const Key('calendar-editor-add-people')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).last, 'grace');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('workspace-principal-user-user-2')),
      );
      await tester.pumpAndSettle();
      await tapSave(tester);

      expect(session.wire.writes.single.data, {
        'attendees': [
          {
            'user_id': 'user-3',
            'meta': {'role': 'optional'},
          },
          {'user_id': 'user-2'},
        ],
      });
      // The invited person's own answer survives the replacement.
      final attendees = session.wire.stored('ev-mine')!['attendees'] as List;
      expect(
        attendees.firstWhere((a) => a['user_id'] == 'user-3')['status'],
        'accepted',
      );
    });
  });

  group('a save that does not go through', () {
    testWidgets('has closed the form, explains in the server\'s words and '
        'leads back to every field as typed', (tester) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      session.wire.rejectWrites = (
        status: 422,
        detail: 'Recurrence is too frequent',
      );

      await tapSave(tester);

      expect(session.wire.writes, hasLength(1));
      expect(
        find.textContaining('says: "Recurrence is too frequent"'),
        findsOneWidget,
      );
      expect(find.byKey(_save), findsNothing);
      expect(find.text('Planning'), findsWidgets);
      expect(find.text('Renamed'), findsNothing);
      await tester.tap(find.text('Edit Event'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const Key('calendar-editor-title')),
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text,
        'Renamed',
      );
      // Still editable, and nothing was changed on the server.
      expect(saveEnabled(tester), isTrue);
      expect(session.wire.stored('ev-mine')!['title'], 'Planning');
    });

    testWidgets(
      'of a new event closes its page, and leads back to the form with '
      'what was typed in it since',
      (tester) async {
        final session = await pumpCalendar(tester);
        await openAdd(tester);
        await typeInto(tester, 'calendar-editor-title', 'Seed swap');
        final gate = session.wire.holdWrites = Completer<void>();
        await tester.tap(find.byKey(_save));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Seed swap'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await typeInto(tester, 'calendar-editor-title', 'Seed fair');
        await tester.tap(find.byKey(_save));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Seed fair'));
        await tester.pumpAndSettle();
        expect(find.text('Edit'), findsOneWidget);

        session.wire.rejectWrites = (status: 422, detail: 'No room');
        gate.complete();
        await tester.pumpAndSettle();
        expect(session.wire.writes, hasLength(1));
        expect(find.text('Edit'), findsNothing);
        expect(find.text('Seed fair'), findsNothing);
        expect(find.textContaining('says: "No room"'), findsOneWidget);

        session.wire.rejectWrites = null;
        await tester.tap(find.text('New Event'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(_save));
        await tester.pumpAndSettle();
        expect((session.wire.writes.last.data as Map)['title'], 'Seed fair');
        expect(session.wire.writes.last.uri.path, endsWith('/events/create'));
        expect(find.text('Seed fair'), findsOneWidget);
      },
    );

    testWidgets('after the account changed is refused and keeps the form', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Standup');

      session.switchAccount();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_save));
      await tester.pumpAndSettle();

      expect(session.wire.writes, isEmpty);
      expect(
        find.text(
          'The account changed while this was open. Close it and try again.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(_save), findsOneWidget);
    });

    testWidgets('after the account changed is refused and keeps the form', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Standup');

      session.switchAccount();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_save));
      await tester.pumpAndSettle();

      expect(session.wire.writes, isEmpty);
      expect(
        find.text(
          'The account changed while this was open. Close it and try again.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(_save), findsOneWidget);
    });

    testWidgets('a write refused by the server for lack of access says so', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      session.wire.rejectWrites = (status: 403, detail: 'Access denied');

      await tapSave(tester);

      expect(
        find.text("Your account can't change this in that calendar."),
        findsOneWidget,
      );
    });
  });

  group('unsaved changes', () {
    Future<void> confirmDiscard(WidgetTester tester) async {
      expect(find.text(_discardTitle), findsOneWidget);
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
    }

    Future<void> keepEditing(WidgetTester tester) async {
      expect(find.text(_discardTitle), findsOneWidget);
      await tester.tap(find.text('Keep Editing'));
      await tester.pumpAndSettle();
    }

    testWidgets('an untouched editor closes without asking', (tester) async {
      await pumpCalendar(tester);

      await openAdd(tester);
      await tester.tap(find.byKey(const Key('calendar-editor-cancel')));
      await tester.pumpAndSettle();
      expect(find.text(_discardTitle), findsNothing);
      expect(find.byKey(_save), findsNothing);

      await openEdit(tester);
      await tester.tap(find.byTooltip('Close').last);
      await tester.pumpAndSettle();
      expect(find.text(_discardTitle), findsNothing);
      expect(find.byKey(_save), findsNothing);
    });

    testWidgets('Cancel and Close ask before throwing edits away', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');

      await tester.tap(find.byKey(const Key('calendar-editor-cancel')));
      await tester.pumpAndSettle();
      await keepEditing(tester);
      expect(find.byKey(_save), findsOneWidget);
      expect(find.text('Renamed'), findsOneWidget);

      await tester.tap(find.byTooltip('Close').last);
      await tester.pumpAndSettle();
      await confirmDiscard(tester);
      expect(find.byKey(_save), findsNothing);
      expect(session.wire.writes, isEmpty);
    });

    testWidgets('a new event with any field changed counts as an edit', (
      tester,
    ) async {
      await pumpCalendar(tester);
      await openAdd(tester);
      await tester.tap(find.byKey(const Key('calendar-editor-all-day')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('calendar-editor-cancel')));
      await tester.pumpAndSettle();
      await confirmDiscard(tester);
      expect(find.byKey(_save), findsNothing);
    });

    testWidgets('tapping outside or going back asks too', (tester) async {
      await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Standup');

      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      await keepEditing(tester);
      expect(find.byKey(_save), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await confirmDiscard(tester);
      expect(find.byKey(_save), findsNothing);
    });

    testWidgets('a swipe down asks instead of dismissing', (tester) async {
      await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Standup');

      await tester.drag(find.text('New Event').last, const Offset(0, 400));
      await tester.pumpAndSettle();
      await keepEditing(tester);
      expect(find.byKey(_save), findsOneWidget);
      expect(find.text('Standup'), findsOneWidget);

      await tester.drag(find.text('New Event').last, const Offset(0, 400));
      await tester.pumpAndSettle();
      await confirmDiscard(tester);
      expect(find.byKey(_save), findsNothing);
    });

    testWidgets('a new event closes the form with Save, and the agenda has it '
        'before the server', (tester) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Seed swap');
      final gate = session.wire.holdWrites = Completer<void>();
      await tester.tap(find.byKey(_save));
      await tester.pumpAndSettle();
      expect(find.byKey(_save), findsNothing);
      expect(find.text('Seed swap'), findsOneWidget);

      // Opened meanwhile, it is there, and stays as the server takes it.
      await tester.tap(find.text('Seed swap'));
      await tester.pumpAndSettle();
      expect(find.text('Edit'), findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('Edit'), findsOneWidget);
      expect(session.wire.writes, hasLength(1));
    });

    testWidgets('a new event deleted before the server has it stays gone', (
      tester,
    ) async {
      final session = await pumpCalendar(tester);
      await openAdd(tester);
      await typeInto(tester, 'calendar-editor-title', 'Seed swap');
      final making = session.wire.holdWrites = Completer<void>();
      await tester.tap(find.byKey(_save));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Seed swap'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-event-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete').last);
      await tester.pumpAndSettle();
      expect(find.text('Seed swap'), findsNothing);

      final deleting = session.wire.holdWrites = Completer<void>();
      making.complete();
      await tester.pumpAndSettle();
      expect(session.wire.writes, hasLength(2));
      expect(find.text('Seed swap'), findsNothing);
      deleting.complete();
      await tester.pumpAndSettle();
      expect(find.text('Seed swap'), findsNothing);
    });

    testWidgets('a change closes the form with Save, and the agenda has it '
        'before the server', (tester) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);
      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      final gate = Completer<void>();
      session.wire.holdWrites = gate;

      await tapSave(tester);
      expect(find.byKey(_save), findsNothing);
      expect(find.text('Renamed'), findsOneWidget);
      expect(session.wire.stored('ev-mine')!['title'], 'Planning');

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
      expect(session.wire.stored('ev-mine')!['title'], 'Renamed');
    });

    for (final again in ['', 'cannot be', 'is not yet']) {
      testWidgets(
        'an event opened while its change is on its way shows it, and is '
        'as it was once that is refused'
        '${again.isEmpty ? '' : ', also where it $again read again'}',
        (tester) async {
          final session = await pumpCalendar(tester);
          await openEdit(tester);
          await typeInto(tester, 'calendar-editor-title', 'Renamed');
          final gate = Completer<void>();
          session.wire
            ..holdWrites = gate
            ..rejectWrites = (status: 500, detail: 'No');
          await tapSave(tester);
          await tester.tap(find.byKey(const Key('calendar-item-ev-mine|')));
          await tester.pumpAndSettle();
          final event = find.byType(CalendarEventSheet);
          Finder said(String title) =>
              find.descendant(of: event, matching: find.text(title));
          expect(said('Renamed'), findsOneWidget);

          session.wire.denyDetail = again == 'cannot be';
          final read = Completer<void>();
          if (again == 'is not yet') session.wire.holdEventReads = read;
          gate.complete();
          await tester.pumpAndSettle();
          expect(said('Renamed'), findsNothing);
          expect(said('Planning'), findsOneWidget);
          read.complete();
          await tester.pumpAndSettle();
          expect(said('Planning'), findsOneWidget);
        },
      );
    }

    // Opened while a change is on its way, it is read then and once that is over.
    for (final olderIsLast in [true, false]) {
      for (final mayEdit in [true, false]) {
        testWidgets(
          'of two reads of an open event the later one counts, answered '
          '${olderIsLast ? 'first' : 'last'} and '
          '${mayEdit ? 'not refused' : 'refused'}',
          (tester) async {
            // It never settles while a read is out.
            Future<void> frames() async {
              for (var frame = 0; frame < 30; frame++) {
                await tester.pump(const Duration(milliseconds: 50));
              }
            }

            final session = await pumpCalendar(tester);
            await openEdit(tester);
            await typeInto(tester, 'calendar-editor-title', 'Renamed');
            final gate = session.wire.holdWrites = Completer<void>();
            await tapSave(tester);
            final reads = session.wire.eventReads('ev-mine').length;
            final older = session.wire.holdEventReads = Completer<void>();
            await tester.tap(find.byKey(const Key('calendar-item-ev-mine|')));
            await frames();
            expect(session.wire.eventReads('ev-mine'), hasLength(reads + 1));
            final later = session.wire.holdEventReads = Completer<void>();
            gate.complete();
            await frames();
            expect(session.wire.eventReads('ev-mine'), hasLength(reads + 2));

            Future<void> answer(Completer<void> read, {required bool ok}) async {
              session.wire.denyDetail = !ok;
              read.complete();
              await frames();
            }

            if (!olderIsLast) await answer(older, ok: !mayEdit);
            await answer(later, ok: mayEdit);
            if (olderIsLast) await answer(older, ok: !mayEdit);
            await tester.pumpAndSettle();
            expect(
              find.byKey(const Key('calendar-event-edit')),
              mayEdit ? findsOneWidget : findsNothing,
            );
          },
        );
      }
    }

    for (final (later, fails) in [
      ('refused', false),
      ('answered', false),
      ('answered', true),
      ('still out', false),
    ]) {
      testWidgets('an event read for its form before its change was over, which '
          '${fails ? 'fails' : 'is answered'} late, is not taken for the later '
          'read, which was $later', (tester) async {
        // It never settles while a read is out.
        Future<void> frames() async {
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        }

        final session = await pumpCalendar(tester);
        await openEdit(tester);
        await typeInto(tester, 'calendar-editor-title', 'Renamed');
        final gate = session.wire.holdWrites = Completer<void>();
        session.wire.rejectWrites = (status: 500, detail: 'No');
        await tapSave(tester);
        await tester.tap(find.byKey(const Key('calendar-item-ev-mine|')));
        await tester.pumpAndSettle();
        final reads = session.wire.eventReads('ev-mine').length;
        final forForm = session.wire.holdEventReads = Completer<void>();
        final edit = find.byKey(const Key('calendar-event-edit'));
        await tester.tap(edit);
        await frames();
        final slow = Completer<void>();
        session.wire
          ..holdEventReads = later == 'still out' ? slow : null
          ..denyDetail = later == 'refused';
        // Changed elsewhere since, for the slow read only after it began.
        void elsewhere() => session.wire.events = [
          eventJson('ev-mine', 'cal-mine', title: 'Elsewhere'),
        ];
        if (later != 'still out') elsewhere();
        gate.complete();
        await frames();
        expect(session.wire.eventReads('ev-mine'), hasLength(reads + 2));
        final opens = later != 'refused';
        expect(edit, opens ? findsOneWidget : findsNothing);

        elsewhere();
        session.wire
          ..holdEventReads = null
          ..denyDetail = false;
        fails ? forForm.completeError(StateError('away')) : forForm.complete();
        await tester.pumpAndSettle();
        slow.complete();
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('calendar-event-error'), skipOffstage: false),
          findsNothing,
        );
        expect(find.byKey(_save), opens ? findsOneWidget : findsNothing);
        expect(
          find.widgetWithText(ConduitInput, 'Elsewhere'),
          opens ? findsOneWidget : findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(CalendarEventSheet, skipOffstage: false),
            matching: find.text(
              opens ? 'Elsewhere' : 'Planning',
              skipOffstage: false,
            ),
            skipOffstage: false,
          ),
          findsOneWidget,
        );
      });
    }

    testWidgets('an event opened in the days it was moved to is where it was once '
        'that is refused, also where it cannot be read again', (tester) async {
      final session = await pumpCalendar(tester);
      final agenda = session.container.read(calendarAgendaProvider.notifier);
      final owner = agenda.captureOwner()!;
      final data = session.container.read(calendarAgendaProvider).value!;
      final there = data.range.shifted(
        data.range.dayCount,
        zone: session.container.read(calendarZoneProvider),
      );
      final event = data.items.whereType<CalendarEventModel>().single;
      final gate = session.wire.holdWrites = Completer<void>();
      session.wire
        ..rejectWrites = (status: 500, detail: 'No')
        // As stored, it is not there.
        ..agendaOverride = [];
      unawaited(
        agenda
            .updateEvent(
              event,
              CalendarEventUpdate({
                'title': 'Renamed',
                'start_at': there.startNs,
                'end_at': there.startNs + 3600000000000,
              }),
              owner: owner,
            )
            .then((_) {}, onError: (_) {}),
      );
      unawaited(agenda.refresh(owner: owner, range: there));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-item-ev-mine|')));
      await tester.pumpAndSettle();
      Finder said(String words) => find.descendant(
        of: find.byType(CalendarEventSheet),
        matching: find.textContaining(words),
      );
      expect(said('Oct 20'), findsOneWidget);

      session.wire.denyDetail = true;
      gate.complete();
      await tester.pumpAndSettle();
      expect(said('Planning'), findsOneWidget);
      expect(said('Oct 20'), findsNothing);
      expect(said('Oct 6'), findsOneWidget);
    });

    testWidgets('an untouched editor still swipes away', (tester) async {
      await pumpCalendar(tester);
      await openAdd(tester);

      await tester.drag(find.text('New Event').last, const Offset(0, 600));
      await tester.pumpAndSettle();

      expect(find.text(_discardTitle), findsNothing);
      expect(find.byKey(_save), findsNothing);
    });
  });

  group('the form', () {
    testWidgets('an end before the start is pointed out under the dates and '
        'blocks the save', (tester) async {
      final session = await pumpCalendar(tester);
      await openEdit(tester);

      // The event is on Oct 6; ending it on Oct 5 is impossible.
      await tester.tap(find.byKey(const Key('calendar-editor-end-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('5'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('calendar-editor-end-error')),
        findsOneWidget,
      );
      expect(find.text("The end can't be before the start."), findsOneWidget);
      final context = tester.element(find.byKey(_save));
      final endDay = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-end-date')),
          matching: find.byType(Text),
        ),
      );
      expect(endDay.style?.color, context.conduitTheme.error);
      expect(saveEnabled(tester), isFalse);
      expect(session.wire.writes, isEmpty);
    });

    testWidgets('lays out like a calendar: title and place, then when, then '
        'calendar, people and notes', (tester) async {
      await pumpCalendar(tester);
      await openAdd(tester);

      double top(String key) => tester.getTopLeft(find.byKey(Key(key))).dy;
      final order = [
        'calendar-editor-title',
        'calendar-editor-location',
        'calendar-editor-all-day',
        'calendar-editor-start-date',
        'calendar-editor-end-date',
        'calendar-editor-repeat',
        'calendar-editor-calendar',
        'calendar-editor-add-people',
        'calendar-editor-description',
      ];
      for (var i = 1; i < order.length; i++) {
        expect(
          top(order[i]),
          greaterThan(top(order[i - 1])),
          reason: '${order[i]} after ${order[i - 1]}',
        );
      }
      // The start is one row: its day and its time.
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-start-date')),
          matching: find.text('Tue, Oct 6'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-start-time')),
          matching: find.text('7:00 AM'),
        ),
        findsOneWidget,
      );
      expect(find.text('Remove End Time'), findsOneWidget);
      // The day and time are buttons a finger can hit.
      expect(
        tester
            .getSize(find.byKey(const Key('calendar-editor-start-time')))
            .height,
        greaterThanOrEqualTo(44),
      );
      expect(
        tester.getSemantics(
          find.byKey(const Key('calendar-editor-start-time')),
        ),
        isSemantics(label: 'Start Time, 7:00 AM', isButton: true),
      );
    });

    testWidgets('Save and Cancel stay in reach below the scrolling form', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 900);
      addTearDown(tester.view.reset);
      await pumpCalendar(tester);
      tester.view.physicalSize = const Size(800, 900);
      await tester.pumpAndSettle();
      await openAdd(tester);

      // The form's own list, the nearest scrollable around its fields.
      final list = find.ancestor(
        of: find.byKey(const Key('calendar-editor-title')),
        matching: find.byType(Scrollable),
      );
      final save = tester.getRect(find.byKey(_save));
      expect(save.top, greaterThanOrEqualTo(tester.getRect(list.first).bottom));
      // Scrolling the form leaves the actions where they are.
      await tester.drag(list.first, const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byKey(_save)), save);
    });

    testWidgets('in landscape with the keyboard up the form and Save scroll as '
        'one and nothing overflows', (tester) async {
      final session = await pumpCalendar(tester);
      // A phone on its side with the keyboard up leaves a strip of screen.
      tester.view.physicalSize = const Size(844, 390);
      await tester.pumpAndSettle();
      await openAdd(tester);
      await tester.showKeyboard(find.byKey(const Key('calendar-editor-title')));
      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // The sheet scrolls as a whole rather than pinning the footer.
      final sheetScroll = tester.widget<SingleChildScrollView>(
        find.ancestor(
          of: find.byKey(_save),
          matching: find.byKey(SheetColumn.scrollKey),
        ),
      );
      expect(sheetScroll.physics, isNot(isA<NeverScrollableScrollPhysics>()));
      // The title field kept its focus through the change of layout.
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const Key('calendar-editor-title')),
                matching: find.byType(EditableText),
              ),
            )
            .focusNode
            .hasFocus,
        isTrue,
      );

      await typeInto(tester, 'calendar-editor-title', 'Renamed');
      // Save is reached by scrolling the sheet, and works from there.
      await tester.ensureVisible(find.byKey(_save));
      await tester.pumpAndSettle();
      final keyboardTop = 390 - 160;
      expect(
        tester.getRect(find.byKey(_save)).bottom,
        lessThanOrEqualTo(keyboardTop),
      );
      await tester.tap(find.byKey(_save));
      await tester.pumpAndSettle();
      expect((session.wire.writes.last.data as Map)['title'], 'Renamed');
      expect(find.byKey(_save), findsNothing);
    });

    testWidgets('times follow the device\'s 24-hour setting', (tester) async {
      await pumpCalendar(tester, alwaysUse24HourFormat: true);
      await openAdd(tester);

      expect(
        find.descendant(
          of: find.byKey(const Key('calendar-editor-start-time')),
          matching: find.text('07:00'),
        ),
        findsOneWidget,
      );
    });
  });
}
