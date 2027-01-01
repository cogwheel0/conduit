import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/utils/server_said_text.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:dio/dio.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/calendar/calendar_agenda_layout.dart';
import 'package:conduit_core/features/calendar/calendar_draft.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';

import '../../../l10n/app_localizations.dart';

String _locale(BuildContext context) =>
    Localizations.localeOf(context).toString();

/// A calendar day, such as "Tue, Oct 6".
String formatCalendarDay(BuildContext context, CalendarWallTime day) =>
    DateFormat.MMMEd(_locale(context)).format(day.fields);

/// A wall clock time, in the 12 or 24 hour style the device uses.
String formatCalendarClock(BuildContext context, CalendarWallTime wall) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay(hour: wall.hour, minute: wall.minute),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

/// The heading of an agenda day: "Today · Tue, Oct 6" and "Tomorrow · …" for
/// the next two days, otherwise just the day.
String formatCalendarDayHeading(
  BuildContext context,
  AppLocalizations l10n, {
  required CalendarWallTime day,
  required CalendarWallTime today,
}) {
  final date = formatCalendarDay(context, day);
  if (day.sameDate(today)) return l10n.calendarDayToday(date);
  if (day.sameDate(today.addDays(1))) return l10n.calendarDayTomorrow(date);
  return date;
}

/// The first and last day of the agenda, with the year when either is not in
/// [today]'s year.
String formatCalendarRange(
  BuildContext context,
  AppLocalizations l10n, {
  required CalendarRange range,
  required CalendarWallTime today,
}) {
  final last = range.endDay.addDays(-1);
  final withYear = range.firstDay.year != today.year || last.year != today.year;
  final locale = _locale(context);
  final format = withYear ? DateFormat.yMMMd(locale) : DateFormat.MMMd(locale);
  return l10n.calendarRangeLabel(
    format.format(range.firstDay.fields),
    format.format(last.fields),
  );
}

/// When an item happens, in [zone]: its days for an all-day event, otherwise
/// its start and end.
String formatCalendarWhen(
  BuildContext context,
  AppLocalizations l10n, {
  required int startNs,
  required int? endNs,
  required bool allDay,
  required CalendarZone zone,
}) {
  final span = daySpan(startNs: startNs, endNs: endNs, zone: zone);
  final firstDay = formatCalendarDay(context, span.first);
  if (allDay) {
    return span.first.sameDate(span.last)
        ? '$firstDay · ${l10n.calendarAllDay}'
        : '$firstDay – ${formatCalendarDay(context, span.last)}';
  }
  final start = wallTimeAt(startNs, zone);
  final startClock = formatCalendarClock(context, start);
  if (endNs == null || endNs <= startNs) return '$firstDay · $startClock';
  final end = wallTimeAt(endNs, zone);
  final endClock = formatCalendarClock(context, end);
  if (start.sameDate(end)) return '$firstDay · $startClock – $endClock';
  return '$firstDay $startClock – ${formatCalendarDay(context, end)} $endClock';
}

/// The time line of an agenda row on [day], which sits under that day's
/// heading and so omits the day.
///
/// A timed event that runs over several days starts on its first day ("Starts
/// 10:00 PM"), fills the days between ("All day") and ends on its last day
/// ("Ends 2:00 AM"); an end at midnight leaves its last day whole.
String formatCalendarRowTime(
  BuildContext context,
  AppLocalizations l10n, {
  required int startNs,
  required int? endNs,
  required bool allDay,
  required CalendarZone zone,
  required CalendarWallTime day,
}) {
  return switch (calendarRowTime(
    startNs: startNs,
    endNs: endNs,
    allDay: allDay,
    zone: zone,
    day: day,
  )) {
    CalendarRowAllDay() => l10n.calendarAllDay,
    CalendarRowAt(:final start) => formatCalendarClock(context, start),
    CalendarRowRange(:final start, :final end) =>
      '${formatCalendarClock(context, start)} – '
          '${formatCalendarClock(context, end)}',
    CalendarRowStartsAt(:final start) => l10n.calendarStartsAt(
      formatCalendarClock(context, start),
    ),
    CalendarRowEndsAt(:final end) => l10n.calendarEndsAt(
      formatCalendarClock(context, end),
    ),
  };
}

/// `#rrggbb` as a colour, or null when the server stored none or something
/// else.
Color? parseCalendarColor(String? value) {
  final argb = calendarColorArgb(value);
  return argb == null ? null : Color(argb);
}

String repeatLabel(AppLocalizations l10n, CalendarRepeat repeat) =>
    switch (repeat) {
      CalendarRepeat.none => l10n.calendarRepeatNone,
      CalendarRepeat.daily => l10n.calendarRepeatDaily,
      CalendarRepeat.weekdays => l10n.calendarRepeatWeekdays,
      CalendarRepeat.weekly => l10n.calendarRepeatWeekly,
      CalendarRepeat.monthly => l10n.calendarRepeatMonthly,
      CalendarRepeat.yearly => l10n.calendarRepeatYearly,
      CalendarRepeat.custom => l10n.calendarRepeatCustom,
    };

String rsvpLabel(AppLocalizations l10n, CalendarRsvp? status) =>
    switch (status) {
      CalendarRsvp.accepted => l10n.calendarRsvpAccepted,
      CalendarRsvp.tentative => l10n.calendarRsvpTentative,
      CalendarRsvp.declined => l10n.calendarRsvpDeclined,
      CalendarRsvp.pending || null => l10n.calendarRsvpPending,
    };

String draftIssueText(AppLocalizations l10n, CalendarDraftIssue issue) =>
    switch (issue) {
      CalendarDraftIssue.titleRequired => l10n.calendarTitleRequired,
      CalendarDraftIssue.calendarRequired => l10n.calendarCalendarRequired,
      CalendarDraftIssue.endBeforeStart => l10n.calendarEndBeforeStart,
    };

/// What was refused with [error], once nothing of [event] is on screen any more:
/// [sentence] with its name, and the server's own words, if it gave any.
String calendarRefusedText(
  AppLocalizations l10n,
  String Function(String name) sentence,
  CalendarEventModel event,
  Object error,
) => withServerSaid(
  l10n,
  sentence(event.title.isEmpty ? l10n.calendarUntitledEvent : event.title),
  serverSaid(error),
);

/// Why an operation failed, in words for the user: the server's own
/// explanation when it gave one, otherwise [fallback].
String calendarErrorText(
  AppLocalizations l10n,
  Object error, {
  required String fallback,
}) {
  if (error is CalendarOwnerChangedException) {
    return l10n.calendarAccountChanged;
  }
  if (error is CalendarUnavailableException) return l10n.calendarUnavailable;
  if (error is CalendarPermissionException) {
    return switch (error.denial) {
      CalendarDenial.notWritable ||
      CalendarDenial.destinationNotWritable => l10n.calendarWriteDenied,
      CalendarDenial.notInvited => l10n.calendarNotInvited,
      CalendarDenial.notOwnCalendar => l10n.calendarMakeDefaultFailed,
      CalendarDenial.scheduledTaskEntry => l10n.calendarScheduledEntryReadOnly,
      CalendarDenial.notLoaded => fallback,
    };
  }
  if (error is RightsUnread) return failedOrNotReached(l10n, error, fallback);
  if (error is DioException) {
    switch (error.response?.statusCode) {
      case 403:
        return l10n.calendarWriteDenied;
      case 404:
        return l10n.calendarNotFound;
    }
  }
  return withServerSaid(l10n, fallback, serverSaid(error));
}
