import 'dart:convert';

import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:meta/meta.dart';

/// How many minutes before an event Open WebUI alerts when the event carries
/// no `meta.alert_minutes`: the default of the server's
/// `CALENDAR_ALERT_LOOKAHEAD_MINUTES`.
const int calendarDefaultAlertMinutes = 10;

/// How many reminders are kept scheduled on the device at once, soonest first.
///
/// iOS keeps at most 64 pending local notifications per app and drops the rest
/// silently, so this stays well below that.
const int calendarReminderLimit = 48;

/// One reminder the device should post for a calendar event.
@immutable
final class CalendarReminder {
  const CalendarReminder({
    required this.key,
    required this.eventId,
    required this.title,
    required this.startAtNs,
    required this.fireAt,
    this.allDay = false,
    this.location,
  });

  /// The agenda key of the event or occurrence ([CalendarAgendaItem.key]), so
  /// each occurrence of a recurring event has its own reminder.
  final String key;

  /// The stored event's id.
  final String eventId;
  final String title;
  final int startAtNs;
  final bool allDay;
  final String? location;

  /// When the reminder is due, in UTC. Earlier than the moment the plan was
  /// made when the alert time already passed while the event has not started
  /// yet; such a reminder is due right away.
  final DateTime fireAt;

  /// The key its alert is known by, however it reaches the device
  /// ([calendarAlertDedupKey]).
  String get dedupKey => calendarAlertDedupKey(eventId, startAtNs);

  @override
  bool operator ==(Object other) =>
      other is CalendarReminder &&
      other.key == key &&
      other.eventId == eventId &&
      other.title == title &&
      other.startAtNs == startAtNs &&
      other.allDay == allDay &&
      other.location == location &&
      other.fireAt == fireAt;

  @override
  int get hashCode =>
      Object.hash(key, eventId, title, startAtNs, allDay, location, fireAt);

  @override
  String toString() => 'CalendarReminder($key at $fireAt)';
}

/// The key an alert for event [eventId] starting at [startAtNs] is known by,
/// whether a local reminder or a push brings it: the id Open WebUI gives the
/// alert of that start (`calendar:<eventId>:<startAtNs>`), so one alert per
/// start reaches the person.
String calendarAlertDedupKey(String eventId, int startAtNs) =>
    'calendar:$eventId:$startAtNs';

/// The notification id a calendar alert posts under, from its app dedup key
/// (`<scope>|<calendarAlertDedupKey>`): FNV-1a 32-bit over its UTF-8 bytes,
/// the low 30 bits with bit 30 set. This device's reminder and a push for the
/// same occurrence share it (and, on Android, the tag), so whichever comes
/// second replaces the first. Native receivers compute the same
/// (push/test-vectors/calendar_notification_ids.json).
int calendarAlertNotificationId(String appDedupKey) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(appDedupKey)) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return 0x40000000 | (hash & 0x3fffffff);
}

/// The event and start a [calendarAlertDedupKey] names; null for any other
/// text. A tap on an alert carries this key, so it opens that occurrence.
({String eventId, int startAtNs})? calendarAlertOf(String key) {
  const prefix = 'calendar:';
  if (!key.startsWith(prefix)) return null;
  final split = key.lastIndexOf(':');
  if (split < prefix.length) return null;
  final eventId = key.substring(prefix.length, split);
  final startAtNs = int.tryParse(key.substring(split + 1));
  if (eventId.isEmpty || startAtNs == null) return null;
  return (eventId: eventId, startAtNs: startAtNs);
}

/// What a device does with a pushed calendar alert.
enum CalendarPushAlert {
  /// Nothing of this device's has alerted it: shown.
  show,

  /// This device's own reminder for it is still waiting: the push is shown,
  /// and the reminder taken back.
  showAndCancelReminder,

  /// This device's own reminder already alerted it: not shown again (posted
  /// quietly where a push cannot be dropped).
  quiet,
}

/// What to do with a pushed alert known by [dedupKey], given the reminders
/// this device handed over for the same account, by dedup key with when each
/// fires ([handedOver]).
CalendarPushAlert calendarPushAlert(
  String dedupKey, {
  required Map<String, DateTime> handedOver,
  required DateTime now,
}) => switch (handedOver[dedupKey]) {
  null => CalendarPushAlert.show,
  final fireAt when fireAt.isAfter(now) =>
    CalendarPushAlert.showAndCancelReminder,
  _ => CalendarPushAlert.quiet,
};

/// How many minutes before [event] it should be alerted, or null for no alert.
///
/// Read the way Open WebUI's scheduler reads it: a numeric
/// `meta.alert_minutes`, where a negative value means no alert and anything
/// else (missing, or not a number) falls back to
/// [calendarDefaultAlertMinutes].
int? calendarAlertMinutes(CalendarEventModel event) {
  final value = event.meta?['alert_minutes'];
  if (value is! num) return calendarDefaultAlertMinutes;
  if (value < 0) return null;
  return value.floor();
}

/// The reminders [items] call for, soonest first.
///
/// Mirrors when Open WebUI's server raises `calendar:alert`: only for the
/// account's own events ([userId] is the organizer), never for a cancelled
/// one, and only while the event has not started. Unlike the server, which
/// looks only at a series' stored start, every occurrence of a recurring event
/// the agenda returned gets its own reminder.
///
/// Not cut to [calendarReminderLimit]: a reminder that already went off, or
/// is posted at once, takes no pending place, so only the scheduler can tell
/// which ones the limit applies to.
List<CalendarReminder> planCalendarReminders({
  required Iterable<CalendarAgendaItem> items,
  required String userId,
  required DateTime now,
}) {
  final nowNs = now.toUtc().microsecondsSinceEpoch * nanosPerMicrosecond;
  final reminders = <String, CalendarReminder>{};
  for (final item in items) {
    if (item is! CalendarEventModel) continue;
    if (item.isCancelled || item.userId != userId) continue;
    if (item.startAtNs < nowNs) continue;
    final minutes = calendarAlertMinutes(item);
    if (minutes == null) continue;
    final alertAt = instantFromNanoseconds(
      item.startAtNs,
    ).subtract(Duration(minutes: minutes));
    reminders[item.key] = CalendarReminder(
      key: item.key,
      eventId: item.id,
      title: item.title,
      startAtNs: item.startAtNs,
      allDay: item.allDay,
      location: item.location,
      fireAt: alertAt,
    );
  }
  final sorted = reminders.values.toList()
    ..sort((a, b) {
      final byTime = a.fireAt.compareTo(b.fireAt);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });
  return List<CalendarReminder>.unmodifiable(sorted);
}
