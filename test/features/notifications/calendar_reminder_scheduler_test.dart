import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/services/calendar_reminder_scheduler.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/auth/auth_state.dart' show AuthStatus;
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mocktail/mocktail.dart';

final _now = DateTime.utc(2026, 11, 13, 12);

void main() {
  // Throttled, a log line starts a timer of its own once enough was logged,
  // which the cases below would count as a retry.
  final throttled = debugPrint;
  setUp(() => debugPrint = debugPrintSynchronously);
  tearDown(() => debugPrint = throttled);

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
    // [later]: syncs something else starts once a run of follow-ups is
    // over; each failure there begins another run of at most three.
    for (final (label, reads, refused, later) in [
      ('then found gone: cancelled', [fails, none], [false, true], 0),
      ('then found: kept', [fails, saved], [false, false], 0),
      (
        'every time: kept, read again three times only',
        [fails, fails, fails, fails, fails],
        [false, false, false, false],
        0,
      ),
      (
        'every time, and again at a later sync: another three, then found '
            'gone: cancelled',
        [fails, fails, fails, fails, fails, fails, fails, none],
        [false, false, false, false, false, false, false, true],
        1,
      ),
    ]) {
      for (final refusing in [false, true]) {
        test('a sign-in that could not be read, '
            '${refusing ? 'the calendar refusing the token, ' : ''}$label', () {
          fakeAsync((async) {
            final container = ProviderContainer(
              overrides: [
                settledActiveAccountIdProvider.overrideWith(_Account.new),
                apiServiceProvider.overrideWithValue(
                  refusing ? _LiveApi(refuses: true) : null,
                ),
                authStatusProvider.overrideWithValue(
                  refusing
                      ? AuthStatus.authenticated
                      : AuthStatus.tokenExpired,
                ),
                optimizedStorageServiceProvider.overrideWithValue(
                  storageReading(reads),
                ),
              ],
            );
            addTearDown(container.dispose);
            final outcomes = <bool>[];
            late final CalendarSignInFollowUp followUp;
            final sync = Provider<Future<void> Function()>(
              (ref) =>
                  () =>
                      calendarAgendaOf(
                        ref,
                        'acct-a',
                        _now,
                        _now,
                        signInFollowUp: followUp,
                      ).then<void>(
                        (_) {},
                        onError: (Object e) =>
                            outcomes.add(calendarReadRefused(e)),
                      ),
            );
            followUp = CalendarSignInFollowUp(() => container.read(sync)());
            unawaited(container.read(sync)());

            async.elapse(const Duration(hours: 1));
            for (var i = 0; i < later; i++) {
              check(async.pendingTimers).isEmpty();
              unawaited(container.read(sync)());
              async.elapse(const Duration(hours: 1));
            }
            check(outcomes).deepEquals(refused);
            check(async.pendingTimers).isEmpty();
          });
        });
      }
    }

    test('a calendar that answers ends the round', () {
      fakeAsync((async) {
        final live = _LiveApi(refuses: true);
        final container = ProviderContainer(
          overrides: [
            settledActiveAccountIdProvider.overrideWith(_Account.new),
            apiServiceProvider.overrideWithValue(live),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            optimizedStorageServiceProvider.overrideWithValue(
              storageReading([fails]),
            ),
          ],
        );
        addTearDown(container.dispose);
        final followUp = CalendarSignInFollowUp(() async {});
        final sync = Provider<Future<void> Function()>(
          (ref) =>
              () => calendarAgendaOf(
                ref,
                'acct-a',
                _now,
                _now,
                signInFollowUp: followUp,
              ).then<void>((_) {}, onError: (Object _) {}),
        );
        unawaited(container.read(sync)());
        async.flushMicrotasks();
        check(async.pendingTimers).length.equals(1);

        live.refuses = false;
        unawaited(container.read(sync)());
        async.flushMicrotasks();
        check(async.pendingTimers).isEmpty();
      });
    });

    test('a follow-up that ends without reading the sign-in leaves the next '
        'failure its own', () {
      fakeAsync((async) {
        var syncs = 0;
        final followUp = CalendarSignInFollowUp(() async {
          syncs++;
        }, delays: const [Duration(seconds: 30)]);
        for (var failure = 1; failure <= 2; failure++) {
          followUp.failed();
          async.elapse(const Duration(minutes: 1));
          check(syncs).equals(failure);
        }
      });
    });
  });

  group('calendar reminders of the active account', () {
    const scope = 'owui:acct-a';
    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
    });

    Map<String, String>? saved() => const {'username': 'u', 'password': 'p'};
    Map<String, String>? none() => null;
    Map<String, String>? fails() => throw StateError('keychain locked');
    Map<String, String> token(String type, String token) => {
      'username': 'u',
      'password': token,
      'authType': type,
    };
    Map<String, String>? refused() => token(AuthTypes.token, 'token-a');
    Map<String, String>? newer() => token(AuthTypes.token, 'token-b');
    // Its identity provider's refresh token renews it.
    Map<String, String>? renewed() => token(AuthTypes.ssoBrowser, 'token-a');

    /// One sync of the real scheduler over one scheduled reminder, as the
    /// app wires it: what became of the reminder.
    String syncOnce(
      FakeAsync async, {
      required ApiService? live,
      required AuthStatus status,
      required Map<String, String>? Function() signIn,
      required bool? access,
      void Function(ProviderContainer container)? whileReading,
    }) {
      final storage = _Storage();
      when(() => storage.vaultedSessions(accountIds: any(named: 'accountIds')))
          .thenAnswer((_) async => const []);
      final reading = Completer<void>();
      when(storage.getSavedCredentialsStrict).thenAnswer((_) async {
        if (whileReading != null) await reading.future;
        return signIn();
      });
      final container = ProviderContainer(
        overrides: [
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          apiServiceProvider.overrideWithValue(live),
          authStatusProvider.overrideWithValue(status),
          calendarAccessProvider.overrideWithValue(access),
          optimizedStorageServiceProvider.overrideWithValue(storage),
        ],
      );
      addTearDown(container.dispose);
      final port = _Port(scope);
      late final CalendarSignInFollowUp followUp;
      final scheduler = Provider(
        (ref) => CalendarReminderScheduler(
          notifications: port,
          enabled: () => true,
          accounts: () => const [
            (scope: scope, userId: 'user-1', enabled: true, playSound: true),
          ],
          access: (scope) => calendarReminderAccess(ref, scope),
          fetchAgenda: (scope, start, end) => calendarAgendaOf(
            ref,
            'acct-a',
            start,
            end,
            signInFollowUp: followUp,
          ),
          text: (reminder) => (title: reminder.title, body: ''),
        ),
      );
      followUp = CalendarSignInFollowUp(() async {});
      addTearDown(followUp.dispose);
      unawaited(container.read(scheduler).sync());
      async.flushMicrotasks();
      if (whileReading != null) {
        whileReading(container);
        reading.complete();
        async.flushMicrotasks();
      }
      if (live is _LiveApi && !live.refuses && live.reads > 0) return 'synced';
      if (port.cancelled.isNotEmpty) return 'cancelled';
      if (async.pendingTimers.isNotEmpty) return 'retry';
      return 'kept';
    }

    // Session state x calendar access -> what becomes of the reminders.
    // Unknown access alone keeps them; a session the auth state says ended
    // is decided by the agenda read whatever the access.
    for (final (session, status, signIn, live) in [
      ('live', AuthStatus.authenticated, saved, true),
      ('expired, sign-in saved', AuthStatus.tokenExpired, saved, false),
      ('expired, sign-in missing', AuthStatus.tokenExpired, none, false),
      ('credential error', AuthStatus.credentialError, none, false),
      ('expired, sign-in read failed', AuthStatus.tokenExpired, fails, false),
    ]) {
      for (final (access, expected) in switch (session) {
        'live' => [(true, 'synced'), (false, 'cancelled'), (null, 'kept')],
        'expired, sign-in saved' => [
          (true, 'kept'),
          (false, 'cancelled'),
          (null, 'kept'),
        ],
        'expired, sign-in read failed' => [
          (true, 'retry'),
          (false, 'cancelled'),
          (null, 'retry'),
        ],
        _ => [(true, 'cancelled'), (false, 'cancelled'), (null, 'cancelled')],
      }) {
        test('$session, access ${access ?? 'unknown'}: $expected', () {
          fakeAsync((async) {
            check(
              syncOnce(
                async,
                live: live ? _LiveApi() : null,
                status: status,
                signIn: signIn,
                access: access,
              ),
            ).equals(expected);
          });
        });
      }
    }

    // The live client's token was refused: only a session known to have
    // ended for good cancels.
    for (final (status, signIn, label, expected) in [
      (AuthStatus.tokenExpired, saved, 'saved', 'kept'),
      (AuthStatus.tokenExpired, fails, 'read failed', 'retry'),
      (AuthStatus.tokenExpired, none, 'missing', 'cancelled'),
      (AuthStatus.credentialError, saved, 'saved', 'cancelled'),
      // The renewal failed, and may work next time.
      (AuthStatus.authenticated, saved, 'saved', 'kept'),
      (AuthStatus.error, saved, 'saved', 'kept'),
      // Nothing is left to sign in with, whatever the status says so far.
      (AuthStatus.authenticated, none, 'missing', 'cancelled'),
      (AuthStatus.error, none, 'missing', 'cancelled'),
      (AuthStatus.authenticated, refused, 'the refused token', 'cancelled'),
      (AuthStatus.authenticated, newer, 'another token', 'kept'),
      (AuthStatus.authenticated, renewed, 'renewable', 'kept'),
      // Not known: the read failed, or a sign-in is under way.
      (AuthStatus.authenticated, fails, 'read failed', 'retry'),
      (AuthStatus.loading, none, 'missing', 'kept'),
    ]) {
      test('a refused token, ${status.name}, sign-in $label: $expected', () {
        fakeAsync((async) {
          check(
            syncOnce(
              async,
              live: _LiveApi(refuses: true),
              status: status,
              signIn: signIn,
              access: true,
            ),
          ).equals(expected);
        });
      });
    }

    // Not at the app's start, which plans the same reminders.
    test('the phone is asked about notifications as the calendar on screen has '
        'a reminder to plan, which is handed over again once it allows '
        'them', () async {
      final phone = _Phone();
      final notifications = _Notifications();
      final account = OpenWebUiAccountEntry(
        account: OpenWebUiAccount(
          id: 'acct-a',
          serverId: 'harbour',
          userId: 'user-1',
        ),
        server: OpenWebUiServer(
          id: 'harbour',
          name: 'Harbour',
          endpoints: [
            OpenWebUiEndpoint(id: 'lan', url: 'https://example.test'),
          ],
        ),
        summary: const OpenWebUiAccountSummary(),
        isActive: true,
        hasSession: true,
      );
      final container = ProviderContainer(
        overrides: [
          notificationPermissionPortProvider.overrideWithValue(phone),
          localNotificationServiceProvider.overrideWithValue(notifications),
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          openWebUiAccountsProvider.overrideWith((ref) async => [account]),
          currentUserProvider2.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(
            _LiveApi(
              agenda: [
                CalendarEventModel(
                  id: 'e1',
                  calendarId: 'c1',
                  userId: 'user-1',
                  title: 'Tide',
                  startAtNs:
                      DateTime.now()
                          .add(const Duration(hours: 3))
                          .microsecondsSinceEpoch *
                      1000,
                ),
              ],
            ),
          ),
          authStatusProvider.overrideWithValue(AuthStatus.authenticated),
          calendarAccessProvider.overrideWithValue(true),
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          calendarAgendaProvider.overrideWith(_Agenda.new),
        ],
      );
      addTearDown(container.dispose);
      await container.read(openWebUiAccountsProvider.future);
      final settings = container.read(appSettingsProvider.notifier);
      await settings.setNotificationsEnabled(true);
      await container.read(calendarReminderSchedulerProvider).sync();
      await pumpEventQueue();
      check(notifications.handedOver).isGreaterThan(0);
      check(phone.asked).equals(0);

      container.listen(calendarAgendaProvider, (_, _) {});
      await container.read(calendarAgendaProvider.future);
      final before = notifications.handedOver;
      (container.read(calendarAgendaProvider.notifier) as _Agenda).changed();
      await pumpEventQueue();
      check(phone.asked).equals(1);
      check(notifications.handedOver).isGreaterThan(before + 1);
    });

    test('a sign-in found gone after another account became active cancels '
        'nothing', () {
      fakeAsync((async) {
        check(
          syncOnce(
            async,
            live: null,
            status: AuthStatus.tokenExpired,
            signIn: none,
            access: true,
            whileReading: (container) => (container.read(
              settledActiveAccountIdProvider.notifier,
            ) as _Account).settle('acct-b'),
          ),
        ).equals('kept');
      });
    });
  });
}

final class _Agenda extends CalendarAgenda {
  @override
  Future<CalendarAgendaData> build() async => _data();

  static CalendarAgendaData _data() => CalendarAgendaData(
    range: CalendarRange.days(
      CalendarWallTime(2026, 11, 13),
      7,
      zone: const DeviceCalendarZone(),
    ),
  );

  void changed() => state = AsyncData(_data());
}

/// The phone, whose notifications the scheduler hands reminders to.
final class _Notifications extends LocalNotificationService {
  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async =>
      const [];

  @override
  Future<bool> canScheduleExactReminders() async => true;

  int handedOver = 0;

  @override
  Future<bool> scheduleCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
    required bool exact,
  }) async {
    handedOver++;
    return false;
  }
}

final class _Phone implements NotificationPermissionPort {
  NotificationPermission answer = NotificationPermission.notAsked;
  int asked = 0;

  @override
  Future<NotificationPermission?> current() async => answer;

  @override
  Future<void> request() async {
    asked++;
    answer = NotificationPermission.allowed;
  }

  @override
  Future<bool> calm({required bool keyboardDown}) async => true;
}

final class _Storage extends Mock implements OptimizedStorageService {}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';

  void settle(String accountId) => state = accountId;
}

/// The live client of `acct-a`, with an empty agenda.
final class _LiveApi extends ApiService {
  _LiveApi({this.refuses = false, this.agenda = const []})
    : super(
        serverConfig: const ServerConfig(
          id: 'acct-a',
          name: 'Harbour',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'token-a',
      );

  bool refuses;
  final List<CalendarAgendaItem> agenda;
  int reads = 0;

  @override
  Future<List<CalendarAgendaItem>> getCalendarEvents({
    required String startIso,
    required String endIso,
    Iterable<String>? calendarIds,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    reads++;
    if (refuses) {
      final options = RequestOptions(path: '/api/v1/calendar/events');
      throw DioException.badResponse(
        statusCode: 401,
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 401),
      );
    }
    return agenda;
  }
}

/// One reminder scheduled for [scope]; records what is cancelled.
final class _Port implements CalendarReminderPort {
  _Port(this.scope);

  final String scope;
  final cancelled = <int>[];

  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async =>
      [
        if (!cancelled.contains(1))
          ScheduledCalendarReminder(
            id: 1,
            key: 'ev-1|1',
            scope: scope,
            fingerprint: 'f',
            fireAt: _now.add(const Duration(days: 1)),
          ),
      ];

  @override
  Future<void> cancelScheduled(int id) async => cancelled.add(id);

  @override
  Future<void> cancelReminder(
    int id, {
    required String scope,
    required String key,
  }) => cancelScheduled(id);

  @override
  Future<void> cancelScope(String scope) async {}

  @override
  Future<bool> canScheduleExactReminders() async => true;

  @override
  int nextNotificationId() => 2;

  @override
  Future<bool> scheduleCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
    required bool exact,
  }) async => true;

  @override
  Future<bool> postCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
  }) async => true;
}
