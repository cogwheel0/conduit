import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/utils/server_said_text.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/automations/automation_draft.dart';
import 'package:conduit_core/features/automations/automation_schedule.dart';
import 'package:conduit_core/features/automations/automation_format.dart';

import '../../l10n/app_localizations.dart';

export 'package:conduit_core/features/automations/automation_format.dart';

/// The clock outside any widget: [l10n]'s language and the device's style.
TaskClock taskClockFor(AppLocalizations l10n) => (
  locale: l10n.localeName,
  use24Hour: WidgetsBinding.instance.platformDispatcher.alwaysUse24HourFormat,
);

/// One line describing a schedule. A rule the controls cannot edit is shown as
/// stored, since a guess at its meaning could be wrong.
String scheduleSummary(
  TaskClock clock,
  AppLocalizations l10n,
  AutomationSchedule schedule,
) {
  return switch (schedule) {
    OnceAutomationSchedule() => l10n.scheduledTaskScheduleOnceSummary(
      formatTaskDateTime(clock, schedule.wallClock),
    ),
    DailyAutomationSchedule() => l10n.scheduledTaskScheduleDailySummary(
      formatWallClockTime(clock, schedule.hour, schedule.minute),
    ),
    WeeklyAutomationSchedule() => l10n.scheduledTaskScheduleWeeklySummary(
      [
        for (final code in AutomationSchedule.weekdayCodes)
          if (schedule.days.contains(code)) weekdayLabel(clock, code),
      ].join(', '),
      formatWallClockTime(clock, schedule.hour, schedule.minute),
    ),
    RawAutomationSchedule() =>
      schedule.summary.isEmpty
          ? l10n.scheduledTaskScheduleCustom
          : '${l10n.scheduledTaskScheduleCustom}: ${schedule.summary}',
  };
}

/// Why an operation failed, in words for the user: [fallback], with the
/// server's own explanation when it gave one.
String scheduledTaskErrorText(
  AppLocalizations l10n,
  Object error, {
  required String fallback,
}) {
  return switch (automationFailure(error)) {
    AutomationFailure.accountChanged => l10n.scheduledTasksAccountChanged,
    AutomationFailure.unavailable => l10n.scheduledTasksUnavailable,
    AutomationFailure.notFound => l10n.scheduledTasksNotFound,
    AutomationFailure.other when error is RightsUnread => failedOrNotReached(
      l10n,
      error,
      fallback,
    ),
    AutomationFailure.other => withServerSaid(
      l10n,
      fallback,
      serverSaid(error),
    ),
  };
}

String automationIssueText(AppLocalizations l10n, AutomationDraftIssue issue) =>
    switch (issue) {
      AutomationDraftIssue.nameRequired => l10n.scheduledTaskNameRequired,
      AutomationDraftIssue.promptRequired => l10n.scheduledTaskPromptRequired,
      AutomationDraftIssue.modelRequired => l10n.scheduledTaskModelRequired,
      AutomationDraftIssue.modelUnavailable =>
        l10n.scheduledTaskModelUnavailableIssue,
      AutomationDraftIssue.channelRequired => l10n.scheduledTaskChannelRequired,
      AutomationDraftIssue.channelUnavailable =>
        l10n.scheduledTaskChannelUnavailableIssue,
      AutomationDraftIssue.folderUnavailable =>
        l10n.scheduledTaskFolderUnavailableIssue,
      AutomationDraftIssue.scheduleIncomplete =>
        l10n.scheduledTaskScheduleIncomplete,
      AutomationDraftIssue.terminalRequired =>
        l10n.scheduledTaskTerminalRequired,
      AutomationDraftIssue.agentNeedsChat => l10n.scheduledTaskAgentNeedsChat,
    };
