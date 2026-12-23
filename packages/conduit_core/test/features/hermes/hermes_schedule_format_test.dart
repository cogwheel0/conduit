import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_format.dart';
import 'package:test/test.dart';

void main() {
  group('parseHermesCronSchedule', () {
    test('reads each cadence the apps word', () {
      const cases = <String, HermesCadence?>{
        '': HermesCadence(HermesCadenceKind.none),
        '* * * * *': HermesCadence(HermesCadenceKind.everyMinute),
        '*/1 * * * *': HermesCadence(HermesCadenceKind.everyMinute),
        '*/15 * * * *': HermesCadence(
          HermesCadenceKind.everyMinutes,
          every: 15,
        ),
        '0 * * * *': HermesCadence(HermesCadenceKind.everyHour, minute: 0),
        '5 */1 * * *': HermesCadence(HermesCadenceKind.everyHour, minute: 5),
        '30 */6 * * *': HermesCadence(
          HermesCadenceKind.everyHours,
          every: 6,
          minute: 30,
        ),
        '0 8 * * *': HermesCadence(HermesCadenceKind.daily, hour: 8, minute: 0),
        '15 9 * * MON-FRI': HermesCadence(
          HermesCadenceKind.weekdays,
          hour: 9,
          minute: 15,
        ),
        '0 10 * * sat,sun': HermesCadence(
          HermesCadenceKind.weekends,
          hour: 10,
          minute: 0,
        ),
        '45 17 * * 7': HermesCadence(
          HermesCadenceKind.weekly,
          hour: 17,
          minute: 45,
          weekday: 0,
        ),
        '0 6 22 * *': HermesCadence(
          HermesCadenceKind.monthly,
          hour: 6,
          minute: 0,
          day: 22,
        ),
        // An interval, which the server writes in minutes.
        'every 1m': HermesCadence(HermesCadenceKind.everyMinute),
        'every 45m': HermesCadence(HermesCadenceKind.everyMinutes, every: 45),
        'every 60m': HermesCadence(HermesCadenceKind.everyHour, minute: 0),
        'every 90m': HermesCadence(HermesCadenceKind.everyMinutes, every: 90),
        'every 120m': HermesCadence(
          HermesCadenceKind.everyHours,
          every: 2,
          minute: 0,
        ),
        'Every  2 hours': HermesCadence(
          HermesCadenceKind.everyHours,
          every: 2,
          minute: 0,
        ),
        'every 1d': HermesCadence(
          HermesCadenceKind.everyHours,
          every: 24,
          minute: 0,
        ),
        // Shown as written.
        'every 0m': null,
        'every soon': null,
        'once in 2h': null,
        'once at 2026-12-24 18:00': null,
        '0 9 1 JAN *': null,
        '0 9-17 * * *': null,
        '-1 * * * *': null,
        '0 -1 * * *': null,
        '0 6 -3 * *': null,
      };
      for (final MapEntry(:key, :value) in cases.entries) {
        check(because: key, parseHermesCronSchedule(key)).equals(value);
      }
    });

    // The Mac runs these too (`needs_raw` in `panes/hermes_jobs.rs`).
    test('the raw expression shows beside words only', () {
      const cases = <String, bool>{
        '0 9 * * 1-5': true,
        '': false,
        'every 120m': false,
        'Every  2 hours': false,
        'every\t2h': false,
        ' EVERY 1d ': false,
        'every soon': false,
        '5,35 * * * *': false,
        '  5,35   * * * *  ': false,
      };
      for (final MapEntry(:key, :value) in cases.entries) {
        check(because: key, hermesScheduleNeedsRawDisplay(key)).equals(value);
      }
    });
  });
}
