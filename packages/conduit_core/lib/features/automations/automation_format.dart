import 'package:conduit_core/features/automations/automation_schedule.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:dio/dio.dart';
import 'package:intl/intl.dart';

/// How a scheduled task's times read: in the app's language, and in the 12
/// or 24 hour style the device uses.
typedef TaskClock = ({String locale, bool use24Hour});

/// A time of day on the device's clock. The device says whether that is the
/// 24 hour one; when it is not, it is the 12 hour one, whatever the
/// language's own habit.
DateFormat _timeOfDay(TaskClock clock) => clock.use24Hour
    ? DateFormat.Hm(clock.locale)
    : DateFormat('h:mm a', clock.locale);

/// A date with its time of day.
DateFormat _dateAndTime(TaskClock clock) =>
    DateFormat.yMMMd(clock.locale).addPattern(_timeOfDay(clock).pattern);

/// A server nanosecond timestamp as a local date and time, or null when the
/// server sent none.
String? formatServerTime(TaskClock clock, int? nanoseconds) {
  final time = dateTimeFromEpochNanoseconds(nanoseconds);
  if (time == null) return null;
  return formatTaskDateTime(clock, time);
}

/// [text] with the narrow spaces some locales put before AM and PM made
/// plain, as the rest of the app writes times.
String _plain(String text) => text.replaceAll('\u202f', ' ');

/// A wall clock time.
String formatWallClockTime(TaskClock clock, int hour, int minute) =>
    _plain(_timeOfDay(clock).format(DateTime(2000, 1, 1, hour, minute)));

/// Short weekday name for a rule code such as `MO`, in the app's language.
String weekdayLabel(TaskClock clock, String code) {
  final index = AutomationSchedule.weekdayCodes.indexOf(code);
  // 1 January 2024 was a Monday.
  return DateFormat.E(clock.locale).format(DateTime(2024, 1, 1 + index));
}

/// Full weekday name for a rule code such as `MO`, in the app's language.
String weekdayName(TaskClock clock, String code) {
  final index = AutomationSchedule.weekdayCodes.indexOf(code);
  return DateFormat.EEEE(clock.locale).format(DateTime(2024, 1, 1 + index));
}

String formatTaskDateTime(TaskClock clock, DateTime time) =>
    _plain(_dateAndTime(clock).format(time));

enum AutomationFailure { accountChanged, unavailable, notFound, other }

AutomationFailure automationFailure(Object error) => switch (error) {
  AutomationsOwnerChangedException() => AutomationFailure.accountChanged,
  AutomationsUnavailableException() => AutomationFailure.unavailable,
  DioException() when error.response?.statusCode == 404 =>
    AutomationFailure.notFound,
  _ => AutomationFailure.other,
};
