import 'package:meta/meta.dart';

/// The kinds of date section a recency-ordered list (chats, notes) groups
/// its items into, newest first.
enum RecencySectionKind { today, yesterday, previous7Days, previous30Days, month }

/// One date section of a recency-ordered list, as Notes groups its list:
/// Today, Yesterday, Previous 7 Days, Previous 30 Days, then each earlier
/// calendar month.
///
/// Sections compare newest first, so sorting them gives list order.
@immutable
final class RecencySection implements Comparable<RecencySection> {
  const RecencySection._(this.kind, [this.year = 0, this.month = 0]);

  /// The current calendar day.
  static const today = RecencySection._(RecencySectionKind.today);

  /// The calendar day before today.
  static const yesterday = RecencySection._(RecencySectionKind.yesterday);

  /// Two to seven calendar days ago.
  static const previous7Days = RecencySection._(
    RecencySectionKind.previous7Days,
  );

  /// Eight to thirty calendar days ago.
  static const previous30Days = RecencySection._(
    RecencySectionKind.previous30Days,
  );

  /// A calendar [month] (1-12) of [year], for anything older than 30 days.
  RecencySection.month(int year, int month)
    : this._(RecencySectionKind.month, year, _checkMonth(month));

  static int _checkMonth(int month) {
    RangeError.checkValueInInterval(month, 1, 12, 'month');
    return month;
  }

  final RecencySectionKind kind;

  /// The year of a [RecencySectionKind.month] section; 0 otherwise.
  final int year;

  /// The month (1-12) of a [RecencySectionKind.month] section; 0 otherwise.
  final int month;

  bool get isMonth => kind == RecencySectionKind.month;

  @override
  int compareTo(RecencySection other) {
    final byKind = kind.index.compareTo(other.kind.index);
    if (byKind != 0) return byKind;
    // Both are months: the later month comes first.
    final byYear = other.year.compareTo(year);
    if (byYear != 0) return byYear;
    return other.month.compareTo(month);
  }

  @override
  bool operator ==(Object other) =>
      other is RecencySection &&
      other.kind == kind &&
      other.year == year &&
      other.month == month;

  @override
  int get hashCode => Object.hash(kind, year, month);

  @override
  String toString() => isMonth
      ? 'RecencySection.month($year, $month)'
      : 'RecencySection.${kind.name}';
}

/// The section [timestamp] falls in when it is [now].
///
/// Days are calendar days in the time zone of [now]: the device's local zone
/// for a local [now], UTC for a UTC one. [timestamp] is converted into that
/// zone first, so a UTC instant from a server lands on the user's local day.
/// Day counts ignore daylight-saving shifts (a 23 or 25 hour day is still one
/// day). A [timestamp] later than [now], from clock skew, counts as today.
RecencySection recencySectionFor(DateTime timestamp, {required DateTime now}) {
  final zoned = now.isUtc ? timestamp.toUtc() : timestamp.toLocal();
  final days = calendarDaysBetween(zoned, now);
  if (days <= 0) return RecencySection.today;
  if (days == 1) return RecencySection.yesterday;
  if (days <= 7) return RecencySection.previous7Days;
  if (days <= 30) return RecencySection.previous30Days;
  return RecencySection.month(zoned.year, zoned.month);
}

/// How a list row dates its item after the title, as Mail dates a message:
/// the time of day for today, "Yesterday", the weekday within the last
/// week, else the date.
enum RecencyStampKind { time, yesterday, weekday, date }

/// The stamp a row shows for [timestamp] when it is [now].
///
/// Days are calendar days in the zone of [now], as [recencySectionFor]
/// counts them. Two to six days ago is a weekday; from seven days the name
/// would repeat today's, so the date is shown instead. A [timestamp] later
/// than [now], from clock skew, counts as today.
RecencyStampKind recencyStampKindFor(
  DateTime timestamp, {
  required DateTime now,
}) {
  final zoned = now.isUtc ? timestamp.toUtc() : timestamp.toLocal();
  final days = calendarDaysBetween(zoned, now);
  if (days <= 0) return RecencyStampKind.time;
  if (days == 1) return RecencyStampKind.yesterday;
  if (days < 7) return RecencyStampKind.weekday;
  return RecencyStampKind.date;
}

/// Whole calendar days from [from]'s date to [to]'s date, each read in its
/// own zone; negative when [from] is later.
@visibleForTesting
int calendarDaysBetween(DateTime from, DateTime to) => DateTime.utc(
  to.year,
  to.month,
  to.day,
).difference(DateTime.utc(from.year, from.month, from.day)).inDays;

/// A date section and the items in it.
typedef RecencyGroup<T> = ({RecencySection section, List<T> items});

/// [items] grouped by [recencySectionFor] their [timestampOf], newest section
/// first. Each section keeps the items in their given order, and sections
/// without items are left out.
List<RecencyGroup<T>> groupByRecency<T>(
  Iterable<T> items, {
  required DateTime Function(T item) timestampOf,
  required DateTime now,
}) {
  final grouped = <RecencySection, List<T>>{};
  for (final item in items) {
    final section = recencySectionFor(timestampOf(item), now: now);
    grouped.putIfAbsent(section, () => <T>[]).add(item);
  }
  final sections = grouped.keys.toList()..sort();
  return [
    for (final section in sections)
      (section: section, items: List<T>.unmodifiable(grouped[section]!)),
  ];
}

/// How a message timeline names a day in its separators: "Today",
/// "Yesterday", else the date.
enum TimelineDayKind { today, yesterday, date }

/// A calendar day of a message timeline.
@immutable
final class TimelineDay {
  const TimelineDay(this.date, this.kind);

  /// Midnight of the day, in the zone the timeline was read in.
  final DateTime date;

  final TimelineDayKind kind;

  @override
  bool operator ==(Object other) =>
      other is TimelineDay && other.date == date && other.kind == kind;

  @override
  int get hashCode => Object.hash(date, kind);

  @override
  String toString() => 'TimelineDay(${date.toIso8601String()}, ${kind.name})';
}

/// Where a timeline row sits among the days: its [day], and whether a day
/// separator goes above it ([startsDay]).
typedef TimelineDayPlace = ({TimelineDay day, bool startsDay});

/// The day of each row of a message timeline, given each row's [timestamps]
/// oldest first, when it is [now].
///
/// Days are calendar days in the zone of [now], as [recencySectionFor] counts
/// them, and a timestamp later than [now] counts as today. A row without a
/// timestamp is in the day of the row before it, and rows before the first
/// timestamp are in that first timestamp's day; with no timestamp at all
/// every row is null. Days never go back down the list: a row stamped earlier
/// than the row before it, from clock skew or a late delivery, stays in the
/// day of the row before, so one day is never split into two separators. A
/// separator starts the first row and each row whose day is later than the
/// day of the row before it.
List<TimelineDayPlace?> timelineDays(
  List<DateTime?> timestamps, {
  required DateTime now,
}) {
  DateTime midnightOf(DateTime timestamp) {
    final zoned = now.isUtc ? timestamp.toUtc() : timestamp.toLocal();
    return now.isUtc
        ? DateTime.utc(zoned.year, zoned.month, zoned.day)
        : DateTime(zoned.year, zoned.month, zoned.day);
  }

  final firstTimed = timestamps.indexWhere((t) => t != null);
  if (firstTimed < 0) return List.filled(timestamps.length, null);
  final today = midnightOf(now);
  DateTime dateOf(DateTime timestamp) {
    final date = midnightOf(timestamp);
    return date.isAfter(today) ? today : date;
  }

  TimelineDay dayOf(DateTime date) {
    final days = calendarDaysBetween(date, today);
    return TimelineDay(
      date,
      days <= 0
          ? TimelineDayKind.today
          : days == 1
          ? TimelineDayKind.yesterday
          : TimelineDayKind.date,
    );
  }

  var current = dateOf(timestamps[firstTimed]!);
  final places = <TimelineDayPlace?>[];
  for (var index = 0; index < timestamps.length; index++) {
    final timestamp = timestamps[index];
    final date = timestamp == null ? current : dateOf(timestamp);
    final startsDay = index == 0 || date.isAfter(current);
    if (date.isAfter(current)) current = date;
    places.add((day: dayOf(current), startsDay: startsDay));
  }
  return places;
}

/// When the day [now] is in ends: the next midnight in [now]'s zone, the
/// local one for a local [now]. Found by calendar date, as a day that
/// daylight saving shortens or lengthens is not 24 hours long.
DateTime nextDayStart(DateTime now) => now.isUtc
    ? DateTime.utc(now.year, now.month, now.day + 1)
    : DateTime(now.year, now.month, now.day + 1);
