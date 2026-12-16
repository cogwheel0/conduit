import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/services/calendar_reminder_scheduler.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

final _now = DateTime.utc(2026, 11, 13, 12);

void main() {
  group('calendarReminderText', () {
    setUpAll(() => initializeDateFormatting('en'));

    final l10n = lookupAppLocalizations(const Locale('en'));
    final start = DateTime(2026, 11, 13, 14, 30);
    final startNs = start.toUtc().microsecondsSinceEpoch * 1000;

    CalendarReminder reminder({
      String title = 'Standup',
      bool allDay = false,
      String? location,
    }) => CalendarReminder(
      key: 'a|',
      eventId: 'a',
      title: title,
      startAtNs: startNs,
      fireAt: _now,
      allDay: allDay,
      location: location,
    );

    test('says when the event starts, in the device\'s clock style', () {
      check(
        calendarReminderText(reminder(), l10n, use24HourClock: true),
      ).equals((title: 'Standup', body: 'Starts at 14:30'));
      check(
        calendarReminderText(reminder(), l10n, use24HourClock: false).body,
      )
        ..startsWith('Starts at 2:30')
        ..endsWith('PM');
    });

    test('adds the location', () {
      check(
        calendarReminderText(
          reminder(location: ' Room 1 '),
          l10n,
          use24HourClock: true,
        ).body,
      ).equals('Starts at 14:30 · Room 1');
    });

    test('an all-day event says so, an untitled one gets a title', () {
      check(
        calendarReminderText(reminder(title: ' ', allDay: true), l10n),
      ).equals((title: l10n.calendarUntitledEvent, body: l10n.calendarAllDay));
    });
  });

  test('every signed-in account gets reminders, with its own switch and '
      'sound', () {
    final server = OpenWebUiServer(
      id: 'server-1',
      name: 'Garden',
      endpoints: [OpenWebUiEndpoint(id: 'e1', url: 'https://garden.invalid')],
    );
    OpenWebUiAccountEntry entry(String id, {String? userId, bool? session}) =>
        OpenWebUiAccountEntry(
          account: OpenWebUiAccount(
            id: id,
            serverId: server.id,
            userId: userId,
          ),
          server: server,
          summary: const OpenWebUiAccountSummary(),
          isActive: id == 'active',
          hasSession: session ?? true,
        );

    final accounts = calendarReminderAccounts(
      [
        entry('active'),
        entry('other', userId: 'user-other'),
        entry('signed-out', userId: 'user-out', session: false),
        entry('never-used'),
      ],
      activeId: 'active',
      activeUserId: 'user-active',
      enabled: (scope) => scope != 'owui:other',
      playSound: (accountId) => accountId == 'active',
    );

    check(accounts).deepEquals([
      (
        scope: 'owui:active',
        userId: 'user-active',
        enabled: true,
        playSound: true,
      ),
      (
        scope: 'owui:other',
        userId: 'user-other',
        enabled: false,
        playSound: false,
      ),
    ]);
  });

  test('a reminder\'s payload opens the app without deep-linking', () {
    final payload = ScheduledCalendarReminder.encode(
      key: 'a|',
      scope: 'owui:acct-1',
      eventId: 'a',
      startAtNs: 1,
      fireAt: _now,
      fingerprint: 'f',
    );

    check(NotificationTap.tryDecode(payload)).isNull();
  });
}
