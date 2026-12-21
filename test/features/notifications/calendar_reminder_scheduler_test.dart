import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/services/calendar_reminder_scheduler.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/auth/auth_state.dart' show AuthStatus;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider;
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mocktail/mocktail.dart';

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
      check(calendarReminderText(reminder(), l10n, use24HourClock: true))
          .equals((title: 'Standup', body: 'Starts at 14:30'));
      check(calendarReminderText(reminder(), l10n, use24HourClock: false).body)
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

  group('calendarAgendaOf, for the active account with no live client', () {
    const signIn = {'username': 'sam@example.test', 'password': 'pw'};

    /// Storage whose saved sign-in reads give [reads] in turn: a sign-in,
    /// none, or a failed read. A failed read is absence to the lenient read,
    /// as on the device, and an error to the strict one.
    _Storage storageReading(List<Map<String, String>? Function()> reads) {
      final storage = _Storage();
      when(() => storage.vaultedSessions(accountIds: any(named: 'accountIds')))
          .thenAnswer((_) async => const []);
      var lenient = 0;
      var strict = 0;
      when(storage.getSavedCredentials).thenAnswer((_) async {
        try {
          return reads[lenient++]();
        } catch (_) {
          return null;
        }
      });
      when(storage.getSavedCredentialsStrict)
          .thenAnswer((_) async => reads[strict++]());
      return storage;
    }

    Future<Object?> readFailure(
      AuthStatus status,
      OptimizedStorageService storage,
    ) async {
      final read = FutureProvider(
        (ref) => calendarAgendaOf(ref, 'acct-a', _now, _now),
        retry: (_, _) => null,
      );
      final container = ProviderContainer(
        overrides: [
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          apiServiceProvider.overrideWithValue(null),
          authStatusProvider.overrideWithValue(status),
          optimizedStorageServiceProvider.overrideWithValue(storage),
        ],
      );
      addTearDown(container.dispose);
      try {
        await container.read(read.future);
        return null;
      } catch (error) {
        return error;
      }
    }

    Map<String, String>? saved() => signIn;
    Map<String, String>? none() => null;
    Map<String, String>? fails() => throw StateError('keychain locked');

    // Refused for good: its reminders are cancelled. May come back, or not
    // known (the saved sign-in could not be read): kept, and read again.
    for (final (status, read, label, gone) in [
      (AuthStatus.credentialError, none, 'none saved', true),
      (AuthStatus.tokenExpired, none, 'none saved', true),
      (AuthStatus.tokenExpired, saved, 'saved', false),
      (AuthStatus.tokenExpired, fails, 'read failed', false),
      (AuthStatus.loading, saved, 'saved', false),
      (AuthStatus.error, saved, 'saved', false),
    ]) {
      test('${status.name}, sign-in $label: '
          '${gone ? 'unusable' : 'retried'}', () async {
        final failure = await readFailure(status, storageReading([read]));
        check(failure).isNotNull();
        check(calendarReadRefused(failure!)).equals(gone);
      });
    }

    test('a sign-in read that fails and then succeeds keeps the reminders; '
        'one then found gone cancels them', () async {
      final storage = storageReading([fails, saved, none]);
      for (final gone in [false, false, true]) {
        final failure = await readFailure(AuthStatus.tokenExpired, storage);
        check(calendarReadRefused(failure!)).equals(gone);
      }
    });

    // With nothing else syncing, a sign-in that could not be read is read
    // again a few times, later each time, and then left until the next
    // sync. Each entry: whether that read cancelled the reminders.
    for (final (label, reads, refused) in [
      ('then found gone: cancelled', [fails, none], [false, true]),
      ('then found: kept', [fails, saved], [false, false]),
      (
        'every time: kept, read again three times only',
        [fails, fails, fails, fails, fails],
        [false, false, false, false],
      ),
    ]) {
      test('a sign-in that could not be read, $label', () {
        fakeAsync((async) {
          final container = ProviderContainer(
            overrides: [
              settledActiveAccountIdProvider.overrideWith(_Account.new),
              apiServiceProvider.overrideWithValue(null),
              authStatusProvider.overrideWithValue(AuthStatus.tokenExpired),
              optimizedStorageServiceProvider.overrideWithValue(
                storageReading(reads),
              ),
            ],
          );
          addTearDown(container.dispose);
          final outcomes = <bool>[];
          late final CalendarSignInFollowUp followUp;
          final sync = Provider<void Function()>(
            (ref) =>
                () => unawaited(
                  calendarAgendaOf(
                    ref,
                    'acct-a',
                    _now,
                    _now,
                    signInFollowUp: followUp,
                  ).then<void>(
                    (_) {},
                    onError: (Object e) => outcomes.add(calendarReadRefused(e)),
                  ),
                ),
          );
          followUp = CalendarSignInFollowUp(() => container.read(sync)());
          container.read(sync)();

          async.elapse(const Duration(hours: 1));
          check(outcomes).deepEquals(refused);
          check(async.pendingTimers).isEmpty();
        });
      });
    }
  });
}

final class _Storage extends Mock implements OptimizedStorageService {}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';
}
