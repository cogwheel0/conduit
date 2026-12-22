import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_format.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:intl/intl.dart';

import '../../../l10n/app_localizations.dart';

/// [schedule] in the app's language, or as it is written when the core
/// could not read it.
String hermesScheduleText(AppLocalizations l10n, String schedule) {
  final cadence = parseHermesCronSchedule(schedule);
  if (cadence == null) return schedule.trim().replaceAll(RegExp(r'\s+'), ' ');
  final every = cadence.every ?? 2;
  final minute = cadence.minute ?? 0;
  final past = minute.toString().padLeft(2, '0');
  final time = _withTime(
    DateFormat(null, l10n.localeName),
    DateTime(2000, 1, 1, cadence.hour ?? 0, minute),
  );
  return switch (cadence.kind) {
    HermesCadenceKind.none => l10n.hermesCadenceNone,
    HermesCadenceKind.everyMinute => l10n.hermesCadenceEveryMinute,
    HermesCadenceKind.everyMinutes => l10n.hermesCadenceEveryMinutes(every),
    HermesCadenceKind.everyHour =>
      minute == 0
          ? l10n.hermesCadenceEveryHour
          : l10n.hermesCadenceEveryHourAt(past),
    HermesCadenceKind.everyHours =>
      minute == 0
          ? l10n.hermesCadenceEveryHours(every)
          : l10n.hermesCadenceEveryHoursAt(every, past),
    HermesCadenceKind.daily => l10n.hermesCadenceDaily(time),
    HermesCadenceKind.weekdays => l10n.hermesCadenceWeekdays(time),
    HermesCadenceKind.weekends => l10n.hermesCadenceWeekends(time),
    HermesCadenceKind.weekly => l10n.hermesCadenceWeekly(
      '${cadence.weekday ?? 0}',
      time,
    ),
    HermesCadenceKind.monthly => l10n.hermesCadenceMonthly(
      '${cadence.day ?? 1}',
      time,
    ),
  };
}

/// When [job] runs next, else when it last ran.
String hermesJobTimingText(AppLocalizations l10n, HermesJob job) {
  String when(DateTime time) =>
      _withTime(DateFormat.MMMEd(l10n.localeName), time.toLocal());
  if (job.nextRun case final next?) return l10n.hermesJobNextRun(when(next));
  if (job.lastRun case final last?) return l10n.hermesJobLastRan(when(last));
  return l10n.hermesJobNextRunUnknown;
}

/// [time] in [format] with the time of day: the language's own style, or the
/// 24 hour one when the device asks for it. The narrow space some languages
/// put before AM and PM is made a plain one, as in scheduled tasks.
String _withTime(DateFormat format, DateTime time) {
  final use24Hour =
      WidgetsBinding.instance.platformDispatcher.alwaysUse24HourFormat;
  return (use24Hour ? format.add_Hm() : format.add_jm())
      .format(time)
      .replaceAll('\u202f', ' ');
}
