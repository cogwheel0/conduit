import 'package:conduit/features/settings/pages/calendar_settings_page_builders.dart';
import 'package:conduit/features/settings/pages/scheduled_task_settings_pages.dart'
    show scheduledTaskPageId;
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../calendar/views/calendar_harness.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

void main() {
  setUpAll(initializeDateFormatting);

  test(
    'a scheduled entry with a padded task id leads to the page it opens',
    () {
      const zone = FixedCalendarZone();
      const day = CalendarWallTime(2026, 10, 6);
      const month = CalendarWallTime(2026, 10, 1);
      final noon = DateTime.utc(2026, 10, 6, 16).microsecondsSinceEpoch * 1000;
      final built = buildCalendarMonthPage(
        _l10n,
        (locale: 'en', use24Hour: false),
        zone,
        CalendarMonthState(
          available: true,
          month: month,
          selectedDay: day,
          today: day,
          scheduledTasksOpen: true,
          data: CalendarAgendaData(
            range: CalendarRange.days(month, 31, zone: zone),
            items: [
              ScheduledTaskCalendarEntry(
                id: 'auto_ferns',
                title: 'Water the ferns',
                startAtNs: noon,
                automationId: ' task-1 ',
              ),
            ],
          ),
        ),
      );
      expect(
        built.leadsTo.map((page) => page.id),
        contains(scheduledTaskPageId('task-1')),
      );
    },
  );

  test('an event with no calendar read says that it could not be loaded, and '
      'nothing of that while the event is read', () {
    Iterable<String> titles(CalendarEventDetail detail) {
      final built = buildCalendarEventPage(
        _l10n,
        (locale: 'en', use24Hour: false),
        const FixedCalendarZone(),
        CalendarEventState(
          event: CalendarEventModel.tryFromJson(
            eventJson('ev-mine', 'cal-mine'),
          )!,
          data: null,
          detail: detail,
        ),
      );
      return built.page.sections
          .expand((section) => section.items)
          .map((row) => row.title);
    }

    expect(
      titles(CalendarEventDetail.fresh),
      allOf(
        contains('Could not load the calendar.'),
        isNot(contains(_l10n.calendarEventReadOnlyNotInvited)),
      ),
    );
    expect(
      titles(CalendarEventDetail.loading),
      isNot(contains('Could not load the calendar.')),
    );
  });

  test('a month calendar sends days as yyyy-MM-dd', () {
    expect(calendarDayFromKey('2026-02-30'), isNull);
    expect(calendarDayFromKey('2026-10-06')?.day, 6);
  });
}
