import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/services/hermes_schedule_text.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_de.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

void main() {
  final en = AppLocalizationsEn();
  final de = AppLocalizationsDe();
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initializeDateFormatting);

  void use24HourClock() {
    binding.platformDispatcher.alwaysUse24HourFormatTestValue = true;
    addTearDown(binding.platformDispatcher.clearAlwaysUse24HourTestValue);
  }

  test('a schedule reads in the language of the app', () {
    const cases = <String, (String, String)>{
      '': ('No schedule', 'Kein Zeitplan'),
      '* * * * *': ('Every minute', 'Jede Minute'),
      '*/15 * * * *': ('Every 15 minutes', 'Alle 15 Minuten'),
      '0 * * * *': ('Every hour', 'Stündlich'),
      '5 * * * *': ('Every hour at :05', 'Stündlich um :05'),
      '0 */2 * * *': ('Every 2 hours', 'Alle 2 Stunden'),
      '30 */6 * * *': ('Every 6 hours at :30', 'Alle 6 Stunden um :30'),
      '0 0 * * *': ('Every day at 12:00 AM', 'Täglich um 00:00'),
      '15 21 * * 1-5': ('Weekdays at 9:15 PM', 'Montag bis Freitag um 21:15'),
      '0 12 * * 0,6': ('Weekends at 12:00 PM', 'Am Wochenende um 12:00'),
      '45 17 * * THU': (
        'Every Thursday at 5:45 PM',
        'Jeden Donnerstag um 17:45',
      ),
      '0 8 1 * *': (
        'Monthly on the 1st at 8:00 AM',
        'Monatlich am 1. um 08:00',
      ),
      '0 6 13 * *': (
        'Monthly on the 13th at 6:00 AM',
        'Monatlich am 13. um 06:00',
      ),
      '0 6 22 * *': (
        'Monthly on the 22nd at 6:00 AM',
        'Monatlich am 22. um 06:00',
      ),
      'every 120m': ('Every 2 hours', 'Alle 2 Stunden'),
      'every 45m': ('Every 45 minutes', 'Alle 45 Minuten'),
      // Not read: shown as written.
      '5,35 * * * *': ('5,35 * * * *', '5,35 * * * *'),
      'once  in 1h': ('once in 1h', 'once in 1h'),
    };
    for (final MapEntry(:key, value: (english, _)) in cases.entries) {
      check(because: key, hermesScheduleText(en, key)).equals(english);
    }
    use24HourClock();
    for (final MapEntry(:key, value: (_, german)) in cases.entries) {
      check(because: key, hermesScheduleText(de, key)).equals(german);
    }
  });

  test('the device picks the clock, whatever the language', () {
    check(hermesScheduleText(de, '15 21 * * *')).equals('Täglich um 9:15 PM');
    use24HourClock();
    check(hermesScheduleText(en, '15 21 * * *')).equals('Every day at 21:15');
  });

  test('a job says when it runs next, else when it last ran', () {
    HermesJob job({DateTime? next, DateTime? last}) => HermesJob(
      id: 'job-1',
      prompt: 'Summarize updates',
      schedule: '0 9 * * *',
      nextRun: next,
      lastRun: last,
    );
    final next = DateTime(2026, 12, 28, 9);
    final last = DateTime(2026, 12, 24, 18, 5);
    final cases = <(HermesJob, AppLocalizations, String)>[
      (job(next: next, last: last), en, 'Next Mon, Dec 28 9:00 AM'),
      (job(last: last), en, 'Last ran Thu, Dec 24 6:05 PM'),
      (job(), en, 'Next run not reported'),
      (job(next: next), de, 'Nächste Ausführung: Mo., 28. Dez. 9:00 AM'),
      (job(last: last), de, 'Letzte Ausführung: Do., 24. Dez. 6:05 PM'),
      (job(), de, 'Nächste Ausführung nicht gemeldet'),
    ];
    for (final (job, l10n, text) in cases) {
      check(hermesJobTimingText(l10n, job)).equals(text);
    }
  });
}
