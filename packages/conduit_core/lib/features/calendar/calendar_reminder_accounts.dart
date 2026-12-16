import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show OpenWebUiAccountEntry;

/// Every signed-in Open WebUI account of [entries], each with its own
/// notifications switch ([enabled]) and sound ([playSound]). An account whose
/// user is not known (one saved before the app kept it, and not the active
/// one, whose user is [activeUserId]) gets no reminders until it is used.
List<CalendarReminderAccount> calendarReminderAccounts(
  List<OpenWebUiAccountEntry> entries, {
  required String? activeId,
  required String? activeUserId,
  required bool Function(String scope) enabled,
  required bool Function(String accountId) playSound,
}) => [
  for (final entry in entries)
    if (entry.hasSession)
      if ((entry.id == activeId ? activeUserId : null) ?? entry.account.userId
          case final userId? when userId.isNotEmpty)
        (
          scope: NotificationScope.openWebUi(entry.id).value,
          userId: userId,
          enabled: enabled(NotificationScope.openWebUi(entry.id).value),
          playSound: playSound(entry.id),
        ),
];
