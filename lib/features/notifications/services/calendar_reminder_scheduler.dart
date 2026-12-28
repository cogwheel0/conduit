import 'dart:async';
import 'dart:ui' as ui;

import 'package:dio/dio.dart' show DioException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../core/utils/current_localizations.dart';
import '../../../l10n/app_localizations.dart';
import 'local_notification_service.dart';

import 'package:conduit_core/auth/auth_state.dart' show AuthStatus;
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_accounts.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/providers/notification_permission.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushPlatformPortProvider;
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart'
    show notificationsEnabledForScope;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_account_client.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';

part 'calendar_reminder_scheduler.g.dart';

/// The title and text a reminder is shown with: the event's title, and when
/// it starts ("Starts at 14:30 · Room 1"), or that it lasts all day.
({String title, String body}) calendarReminderText(
  CalendarReminder reminder,
  AppLocalizations l10n, {
  bool? use24HourClock,
}) {
  final title = reminder.title.trim().isEmpty
      ? l10n.calendarUntitledEvent
      : reminder.title.trim();
  final String when;
  if (reminder.allDay) {
    when = l10n.calendarAllDay;
  } else {
    final start = instantFromNanoseconds(reminder.startAtNs).toLocal();
    final twentyFour =
        use24HourClock ?? ui.PlatformDispatcher.instance.alwaysUse24HourFormat;
    final clock = (twentyFour ? DateFormat.Hm : DateFormat.jm)(l10n.localeName)
        .format(start);
    when = l10n.calendarReminderStartsAt(clock);
  }
  final location = reminder.location?.trim() ?? '';
  return (title: title, body: location.isEmpty ? when : '$when · $location');
}

/// System Notifications is the device's own switch; each account has its own
/// notifications and Calendar Reminders switches.
bool _remindersEnabled(AppSettings app) => app.notificationSystem;

/// [calendarReminderAccounts] as the app has them now; null while the
/// accounts are not known yet.
List<CalendarReminderAccount>? _reminderAccounts(Ref ref) {
  final entries = ref.read(openWebUiAccountsProvider).value;
  if (entries == null) return null;
  final app = ref.read(appSettingsProvider);
  final activeId = ref.read(settledActiveAccountIdProvider);
  return calendarReminderAccounts(
    entries,
    activeId: activeId,
    activeUserId: ref.read(currentUserProvider2)?.id,
    enabled: (scope) =>
        notificationsEnabledForScope(
          scope,
          activeValue: app.notificationsEnabled,
        ) &&
        switch (_accountIdOf(scope)) {
          final accountId? when accountId == activeId =>
            app.notificationCalendarEnabled,
          final accountId? => openWebUiAccountCalendarRemindersEnabled(
            accountId,
          ),
          null => false,
        },
    playSound: (accountId) => accountId == activeId
        ? app.notificationSound
        : openWebUiAccountNotificationSound(accountId),
  );
}

/// The agenda of [accountId] between [start] and [end]: through the live
/// client for the active account, and a client of its own for any other.
/// Throws [CalendarSessionUnusable] when the account holds no session that
/// can come back, and another error for a read that may pass later. A saved
/// sign-in that could not be read asks [signInFollowUp] to read again.
Future<List<CalendarAgendaItem>> calendarAgendaOf(
  Ref ref,
  String accountId,
  DateTime start,
  DateTime end, {
  CalendarSignInFollowUp? signInFollowUp,
}) async {
  const zone = DeviceCalendarZone();
  Future<List<CalendarAgendaItem>> read(ApiService api) =>
      api.getCalendarEvents(
        startIso: isoWithOffset(
          start.microsecondsSinceEpoch * nanosPerMicrosecond,
          zone,
        ),
        endIso: isoWithOffset(
          end.microsecondsSinceEpoch * nanosPerMicrosecond,
          zone,
        ),
        authSnapshot: api.captureAuthSnapshot(),
      );
  // What the auth state says belongs to the account in use, and to its
  // session: one that changed while this read was out says nothing about
  // [accountId], so the read is tried again rather than cancel anything.
  final activeId = ref.read(settledActiveAccountIdProvider);
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  void stillOwned() {
    if (ref.read(settledActiveAccountIdProvider) != activeId ||
        !identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
      throw StateError('The account in use changed during the read');
    }
  }

  // Whether nothing is left that can bring the active account's session back:
  // the server refused its credentials, or its token ([refused], or as the
  // auth state says) and no saved sign-in can give another. Not while one is
  // under way.
  Future<bool> sessionGone({String? refused}) async {
    stillOwned();
    final status = ref.read(authStatusProvider);
    final gone = switch (status) {
      AuthStatus.credentialError => true,
      AuthStatus.loading => false,
      _ when refused != null || status == AuthStatus.tokenExpired =>
        await _signInGone(ref, signInFollowUp, refused: refused),
      _ => false,
    };
    stillOwned();
    return gone;
  }

  final live = liveOpenWebUiClient(ref, accountId);
  if (live != null) {
    if (accountId != activeId) return read(live);
    final token = live.authToken;
    try {
      final agenda = await read(live);
      // Not before: a token refused again is the same round going on.
      if (ref.read(settledActiveAccountIdProvider) == activeId) {
        signInFollowUp?.settled();
      }
      return agenda;
    } on DioException catch (error) {
      // A 401 refuses the token; the calendar itself is refused with a 403.
      if (error.response?.statusCode != 401 ||
          await sessionGone(refused: token)) {
        rethrow;
      }
      throw StateError('The session may come back');
    }
  }
  // The active account's token lives in the live client, never the vault, so
  // without one only the auth state says whether its session can come back.
  // A saved sign-in that could not be read does not, and is retried.
  final api = await openWebUiClientForAccount(ref, accountId);
  if (api == null) {
    stillOwned();
    if (accountId != activeId || await sessionGone()) {
      throw const CalendarSessionUnusable();
    }
    throw StateError('No Open WebUI session');
  }
  try {
    return await read(api);
  } finally {
    api.dispose();
  }
}

/// Whether the active account has no saved sign-in, or only the [refused]
/// token itself; throws when that could not be read.
Future<bool> _signInGone(
  Ref ref,
  CalendarSignInFollowUp? followUp, {
  String? refused,
}) async {
  try {
    final saved = await ref
        .read(optimizedStorageServiceProvider)
        .getSavedCredentialsStrict();
    followUp?.settled();
    if (saved == null) return true;
    // Kinds that keep the token and nothing to renew it with.
    const tokenOnly = {AuthTypes.token, AuthTypes.sso, AuthTypes.ldap};
    return refused != null &&
        saved['password'] == refused &&
        tokenOnly.contains(saved['authType']);
  } catch (_) {
    followUp?.failed();
    rethrow;
  }
}

/// Syncs again after the active account's saved sign-in could not be read,
/// at most once per entry of [delays], each later than the last. A sign-in
/// found gone must still cancel the account's reminders, and nothing else
/// may sync while the app stays in front (start, resume, a finished reply
/// and a reconnect each do). A sign-in that was read, a calendar that
/// answered or another account ends it ([settled]); a failure once the last
/// one has run ends it too, so the next failure, from a sync something else
/// started, begins another. Never more than one sync is waiting.
class CalendarSignInFollowUp {
  CalendarSignInFollowUp(
    this._sync, {
    this.delays = const [
      Duration(seconds: 30),
      Duration(minutes: 2),
      Duration(minutes: 10),
    ],
  });

  final Future<void> Function() _sync;
  final List<Duration> delays;
  Timer? _timer;
  int _used = 0;
  int _failures = 0;

  void failed() {
    _failures++;
    if (_timer?.isActive ?? false) return;
    if (_used == delays.length) {
      _used = 0;
      return;
    }
    _timer = Timer(delays[_used++], _followUp);
  }

  /// One that ends without a failed read (reminders off, no access) ends the
  /// run too: the next failure begins another.
  Future<void> _followUp() async {
    final failures = _failures;
    await _sync();
    if (_failures == failures) _used = 0;
  }

  void settled() {
    _timer?.cancel();
    _timer = null;
    _used = 0;
  }

  void dispose() => _timer?.cancel();
}

/// Whether the account of [scope] can use the calendar, as reminders see it:
/// another account's agenda read says so itself. The active account's is
/// known from the server's config and permissions; while those are not, a
/// session the auth state says ended lets the agenda read decide
/// ([calendarAgendaOf]: it cancels one gone for good and retries one being
/// renewed), where unknown access alone would keep the reminders unread.
bool? calendarReminderAccess(Ref ref, String scope) {
  if (_accountIdOf(scope) != ref.read(settledActiveAccountIdProvider)) {
    return true;
  }
  final access = ref.read(calendarAccessProvider);
  if (access != null) return access;
  return switch (ref.read(authStatusProvider)) {
    AuthStatus.tokenExpired || AuthStatus.credentialError => true,
    _ => null,
  };
}

String? _accountIdOf(String scope) =>
    switch (NotificationScope.tryParse(scope)) {
      OpenWebUiNotificationScope(:final accountId) => accountId,
      _ => null,
    };

@Riverpod(keepAlive: true)
CalendarReminderScheduler calendarReminderScheduler(Ref ref) {
  late final CalendarSignInFollowUp signInFollowUp;
  // Set while a sync runs for the calendar on screen: only its reminders
  // explain a question about notifications.
  var calendarSeen = false;
  final scheduler = CalendarReminderScheduler(
    notifications: ref.read(localNotificationServiceProvider),
    enabled: () => _remindersEnabled(ref.read(appSettingsProvider)),
    accounts: () => _reminderAccounts(ref),
    access: (scope) => calendarReminderAccess(ref, scope),
    fetchAgenda: (scope, start, end) {
      final accountId = _accountIdOf(scope);
      if (accountId == null) throw StateError('Not an Open WebUI account');
      return calendarAgendaOf(
        ref,
        accountId,
        start,
        end,
        signInFollowUp: signInFollowUp,
      );
    },
    text: (reminder) =>
        calendarReminderText(reminder, currentAppLocalizations()),
    // The ledger pushes check: a push for an occurrence whose reminder
    // alerted is only listed, one before it alerts instead, and one that
    // came first leaves no reminder.
    claimAlert: (key, id, alertsAt) async {
      try {
        return await ref
            .read(pushPlatformPortProvider)
            .claimNotification(
              key,
              localNotificationId: '$id',
              alertsAt: alertsAt,
            );
      } catch (_) {
        // Without the ledger nothing else can have alerted it.
        return true;
      }
    },
    releaseAlert: (key, id) async {
      try {
        await ref
            .read(pushPlatformPortProvider)
            .releaseNotification(key, localNotificationId: '$id');
      } catch (_) {
        // Without the ledger there is no claim to give back.
      }
    },
    onPlanned: () {
      if (!calendarSeen) return;
      ref.read(notificationPermissionProvider.notifier).reminderPlanned();
    },
  );
  ref.onDispose(scheduler.dispose);

  void resync() => unawaited(scheduler.sync());
  signInFollowUp = CalendarSignInFollowUp(scheduler.sync);
  ref.onDispose(signInFollowUp.dispose);

  // Turning reminders on or off, or a sound change, applies right away.
  ref.listen<({bool enabled, bool accountEnabled, bool playSound})>(
    appSettingsProvider.select(
      (app) => (
        enabled: _remindersEnabled(app),
        accountEnabled:
            app.notificationsEnabled && app.notificationCalendarEnabled,
        playSound: app.notificationSound,
      ),
    ),
    (_, _) => resync(),
  );
  // An account signed in to, out of, added or removed; another one active;
  // or the calendar becoming available or going away.
  ref.listen(openWebUiAccountsProvider, (_, _) => resync());
  ref.listen<String?>(settledActiveAccountIdProvider, (_, _) {
    signInFollowUp.settled();
    resync();
  });
  ref.listen<String?>(
    currentUserProvider2.select((user) => user?.id),
    (_, _) => resync(),
  );
  ref.listen<bool?>(calendarAccessProvider, (_, _) => resync());
  // The active account's session ended for good (calendarAgendaOf).
  ref.listen<AuthStatus>(authStatusProvider, (_, next) {
    if (next == AuthStatus.tokenExpired || next == AuthStatus.credentialError) {
      resync();
    }
  });
  // A reply in the open chat finished, however it arrived (socket or the HTTP
  // completion recovery): the calendar tool may have added an event.
  ref.listen<bool>(isChatStreamingProvider, (previous, next) {
    if (previous == true && !next) resync();
  }, weak: true);
  // An event created, edited or deleted in the calendar. Weak, so the agenda
  // is not loaded just for this when the calendar was never opened.
  ref.listen(calendarAgendaProvider, (previous, next) {
    if (!next.hasValue || identical(previous?.value, next.value)) return;
    calendarSeen = true;
    unawaited(scheduler.sync().whenComplete(() => calendarSeen = false));
  }, weak: true);
  // What the phone refused meanwhile is handed over again.
  ref.listen(notificationPermissionProvider, (previous, next) {
    if (previous != null && next == NotificationPermission.allowed) resync();
  }, weak: true);

  return scheduler;
}
