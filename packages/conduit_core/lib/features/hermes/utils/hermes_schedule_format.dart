import 'package:meta/meta.dart';

/// The cadences [parseHermesCronSchedule] reads, for each app to word in its
/// own language.
enum HermesCadenceKind {
  /// No expression at all.
  none,
  everyMinute,

  /// Every [HermesCadence.every] minutes (2 or more).
  everyMinutes,

  /// Every hour, at [HermesCadence.minute] past (0 for on the hour).
  everyHour,

  /// Every [HermesCadence.every] hours (2 or more), at
  /// [HermesCadence.minute] past.
  everyHours,

  /// Every day at [HermesCadence.hour]:[HermesCadence.minute].
  daily,

  /// Monday to Friday at the time.
  weekdays,

  /// Saturday and Sunday at the time.
  weekends,

  /// On [HermesCadence.weekday] at the time.
  weekly,

  /// On day [HermesCadence.day] of each month at the time.
  monthly,
}

/// A five-field cron expression Hermes uses, read.
@immutable
class HermesCadence {
  const HermesCadence(
    this.kind, {
    this.every,
    this.hour,
    this.minute,
    this.weekday,
    this.day,
  });

  final HermesCadenceKind kind;

  /// The step of [HermesCadenceKind.everyMinutes] and
  /// [HermesCadenceKind.everyHours].
  final int? every;

  /// The time's hour, 0–23.
  final int? hour;

  /// The time's minute, 0–59; for the hourly kinds, the minute past the
  /// hour.
  final int? minute;

  /// [HermesCadenceKind.weekly]'s day: 0 is Sunday, 6 Saturday.
  final int? weekday;

  /// [HermesCadenceKind.monthly]'s day of the month, 1–31.
  final int? day;

  @override
  bool operator ==(Object other) =>
      other is HermesCadence &&
      other.kind == kind &&
      other.every == every &&
      other.hour == hour &&
      other.minute == minute &&
      other.weekday == weekday &&
      other.day == day;

  @override
  int get hashCode => Object.hash(kind, every, hour, minute, weekday, day);

  @override
  String toString() =>
      'HermesCadence($kind, every: $every, hour: $hour, minute: $minute, '
      'weekday: $weekday, day: $day)';
}

/// Reads the common five-field cron forms Hermes uses; null for anything
/// else, which is shown as it is written rather than guessed at.
HermesCadence? parseHermesCronSchedule(String expression) {
  final normalized = expression.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (normalized.isEmpty) return const HermesCadence(HermesCadenceKind.none);
  final fields = normalized.split(' ');
  if (fields.length != 5) return null;

  final minute = fields[0].toUpperCase();
  final hour = fields[1].toUpperCase();
  final dayOfMonth = fields[2].toUpperCase();
  final month = fields[3].toUpperCase();
  final dayOfWeek = fields[4].toUpperCase();

  if (minute == '*' &&
      hour == '*' &&
      dayOfMonth == '*' &&
      month == '*' &&
      dayOfWeek == '*') {
    return const HermesCadence(HermesCadenceKind.everyMinute);
  }

  final minuteStep = _stepValue(minute, max: 59);
  if (minuteStep != null &&
      hour == '*' &&
      dayOfMonth == '*' &&
      month == '*' &&
      dayOfWeek == '*') {
    return minuteStep == 1
        ? const HermesCadence(HermesCadenceKind.everyMinute)
        : HermesCadence(HermesCadenceKind.everyMinutes, every: minuteStep);
  }

  final numericMinute = int.tryParse(minute);
  if (numericMinute != null &&
      numericMinute >= 0 &&
      numericMinute <= 59 &&
      dayOfMonth == '*' &&
      month == '*' &&
      dayOfWeek == '*') {
    if (hour == '*') {
      return HermesCadence(HermesCadenceKind.everyHour, minute: numericMinute);
    }
    final hourStep = _stepValue(hour, max: 23);
    if (hourStep != null) {
      return hourStep == 1
          ? HermesCadence(HermesCadenceKind.everyHour, minute: numericMinute)
          : HermesCadence(
              HermesCadenceKind.everyHours,
              every: hourStep,
              minute: numericMinute,
            );
    }
  }

  final numericHour = int.tryParse(hour);
  if (numericMinute == null ||
      numericHour == null ||
      numericMinute < 0 ||
      numericMinute > 59 ||
      numericHour < 0 ||
      numericHour > 23) {
    return null;
  }

  HermesCadence at(HermesCadenceKind kind, {int? weekday, int? day}) =>
      HermesCadence(
        kind,
        hour: numericHour,
        minute: numericMinute,
        weekday: weekday,
        day: day,
      );
  if (dayOfMonth == '*' && month == '*') {
    if (dayOfWeek == '*') return at(HermesCadenceKind.daily);
    if (dayOfWeek == '1-5' || dayOfWeek == 'MON-FRI') {
      return at(HermesCadenceKind.weekdays);
    }
    if (dayOfWeek == '0,6' ||
        dayOfWeek == '6,0' ||
        dayOfWeek == 'SUN,SAT' ||
        dayOfWeek == 'SAT,SUN') {
      return at(HermesCadenceKind.weekends);
    }
    final weekday = _weekdays[dayOfWeek];
    if (weekday != null) return at(HermesCadenceKind.weekly, weekday: weekday);
  }

  final numericDay = int.tryParse(dayOfMonth);
  if (numericDay != null &&
      numericDay >= 1 &&
      numericDay <= 31 &&
      month == '*' &&
      dayOfWeek == '*') {
    return at(HermesCadenceKind.monthly, day: numericDay);
  }

  return null;
}

/// Whether [schedule] benefits from showing its raw cron expression alongside
/// the cadence in words.
bool hermesScheduleNeedsRawDisplay(String schedule) =>
    schedule.trim().isNotEmpty && parseHermesCronSchedule(schedule) != null;

int? _stepValue(String field, {required int max}) {
  if (!field.startsWith('*/')) return null;
  final value = int.tryParse(field.substring(2));
  return value != null && value > 0 && value <= max ? value : null;
}

/// A cron day-of-week field naming one day, by its number (0 is Sunday).
const Map<String, int> _weekdays = <String, int>{
  '0': 0,
  '7': 0,
  'SUN': 0,
  '1': 1,
  'MON': 1,
  '2': 2,
  'TUE': 2,
  '3': 3,
  'WED': 3,
  '4': 4,
  'THU': 4,
  '5': 5,
  'FRI': 5,
  '6': 6,
  'SAT': 6,
};
