import 'package:checks/checks.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart'
    show calendarAlertDedupKey;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart' show DateFormat;

ActiveNotification _posted(int? id, String? payload, {String? tag}) =>
    ActiveNotification(id: id, payload: payload, tag: tag);

String _payload(String scope, String sourceId) => NotificationTap.encode(
  AppNotification(
    kind: NotificationKind.chatCompletion,
    scope: scope,
    title: 't',
    body: 'b',
    sourceId: sourceId,
    dedupKey: '$scope|chat:$sourceId:m',
  ),
);

void main() {
  group('notificationsInScope', () {
    test('picks the scope\'s own and leaves other accounts\' alone', () {
      final active = [
        _posted(1, _payload('owui:acct-1', 'c1'), tag: 'owui:acct-1|a'),
        _posted(2, _payload('owui:acct-2', 'c2'), tag: 'owui:acct-2|b'),
        _posted(3, _payload('hermes:conn-1', 's1')),
        _posted(4, _payload('owui:acct-1', 'c3')),
      ];

      final picked = LocalNotificationService.notificationsInScope(
        active,
        'owui:acct-1',
      );

      check(picked.map((n) => n.id)).deepEquals([1, 4]);
      check(picked.first.tag).equals('owui:acct-1|a');
    });

    test('takes taps from before scopes, which no account can claim', () {
      final picked = LocalNotificationService.notificationsInScope([
        _posted(7, '{"kind":"chatCompletion","sourceId":"c1"}'),
      ], 'owui:acct-1');

      check(picked.map((n) => n.id)).deepEquals([7]);
    });

    test('leaves notifications that are not message notifications', () {
      final picked = LocalNotificationService.notificationsInScope([
        _posted(9, 'voice-call'),
        _posted(10, null),
        _posted(null, _payload('owui:acct-1', 'c1')),
      ], 'owui:acct-1');

      check(picked).isEmpty();
    });

    test('finds them by tag where Android lists them without payload', () {
      final picked = LocalNotificationService.notificationsInScope([
        _posted(11, null, tag: 'owui:acct-1|chat:c1:m1'),
        _posted(12, null, tag: 'owui:acct-10|chat:c2:m2'),
        _posted(13, null, tag: 'hermes:conn-1|hermes:s1:t1'),
        _posted(14, null, tag: 'owui:acct-1'),
        // A payload says which scope it is, whatever the tag.
        _posted(15, _payload('owui:acct-2', 'c3'), tag: 'owui:acct-1|x'),
      ], 'owui:acct-1');

      check(picked.map((n) => n.id)).deepEquals([11]);
    });
  });

  test('messages are blocked with notifications off or their channel '
      'blocked, not another channel', () {
    AndroidNotificationChannel channel(String id, Importance importance) =>
        AndroidNotificationChannel(id, id, importance: importance);
    bool blocked(bool? enabled, List<AndroidNotificationChannel>? channels) =>
        LocalNotificationService.messagesBlocked(
          enabled: enabled,
          channels: channels,
        );
    check(blocked(false, null)).isTrue();
    check(blocked(true, [channel('conduit_messages', Importance.none)]))
        .isTrue();
    check(
      blocked(true, [
        channel('conduit_messages', Importance.low),
        channel('conduit_calendar', Importance.none),
      ]),
    ).isFalse();
    check(blocked(null, null)).isFalse();
  });

  group('notificationDisplayTitle', () {
    final l10n = lookupAppLocalizations(const Locale('en'));

    AppNotification untitled(NotificationKind kind) => AppNotification(
      kind: kind,
      scope: 'hermes:c1',
      title: '',
      body: '',
      sourceId: 's-1',
      dedupKey: 'hermes:c1|hermes:s-1:waiting:r',
    );

    test('an untitled waiting chat says a chat is waiting, as push does', () {
      check(
        notificationDisplayTitle(untitled(NotificationKind.chatWaiting), l10n),
      ).equals(l10n.pushWaitingTitle);
      check(
        notificationDisplayTitle(
          untitled(NotificationKind.chatCompletion),
          l10n,
        ),
      ).equals(l10n.notificationDefaultTitle);
      // An unnamed failed task is still a scheduled task, not a message.
      check(
        notificationDisplayTitle(
          untitled(NotificationKind.scheduledTaskFailed),
          l10n,
        ),
      ).equals(l10n.pushCronTitle);
    });

    test('a chat still called New Chat is named in the app\'s language', () {
      final german = lookupAppLocalizations(const Locale('de'));
      String shown(NotificationKind kind) => notificationDisplayTitle(
        untitled(kind).copyWith(title: 'New Chat'),
        german,
      );
      for (final kind in [
        NotificationKind.chatCompletion,
        NotificationKind.replyFailed,
        NotificationKind.chatWaiting,
      ]) {
        check(shown(kind)).equals('Neuer Chat');
      }
      // A person's own name for something else is theirs.
      check(shown(NotificationKind.scheduledTask)).equals('New Chat');
    });
  });

  group('notificationDisplayBody', () {
    final l10n = lookupAppLocalizations(const Locale('en'));

    AppNotification notification(NotificationKind kind, String body) =>
        AppNotification(
          kind: kind,
          scope: 'direct',
          title: 'Trip ideas',
          body: body,
          sourceId: 'c1',
          dedupKey: 'direct|direct:c1:m:r',
        );

    test('a failed reply without a body says that it failed', () {
      check(
        notificationDisplayBody(
          notification(NotificationKind.replyFailed, ''),
          l10n,
        ),
      ).equals(l10n.notificationReplyFailedBody);
    });

    test('a pushed calendar alert says when it starts, never the server\'s '
        'text', () async {
      await initializeDateFormatting('en');
      final alert = AppNotification(
        kind: NotificationKind.calendarAlert,
        scope: 'owui:a',
        title: '',
        body: 'Room 4',
        sourceId: calendarAlertDedupKey('ev1', 1760003600000000000),
        dedupKey: 'owui:a|calendar:ev1:1760003600000000000',
      );
      final start = DateTime.fromMicrosecondsSinceEpoch(
        1760003600000000,
        isUtc: true,
      ).toLocal();
      check(notificationDisplayBody(alert, l10n)).equals(
        l10n.calendarReminderStartsAt(DateFormat.jm('en').format(start)),
      );
      check(
        notificationDisplayTitle(alert, l10n),
      ).equals(l10n.calendarUntitledEvent);
    });

    test('a failed scheduled task says only that it failed', () {
      check(
        notificationDisplayBody(
          notification(NotificationKind.scheduledTaskFailed, 'Upstream 500'),
          l10n,
        ),
      ).equals(l10n.pushCronFailedBody);
    });

    test('a waiting chat says only that it waits, whatever its body', () {
      check(
        notificationDisplayBody(
          notification(NotificationKind.chatWaiting, 'Run cleanup.sh?'),
          l10n,
        ),
      ).equals(l10n.notificationWaitingBody);
    });

    test('anything else shows its own body', () {
      check(
        notificationDisplayBody(
          notification(NotificationKind.replyFailed, 'Rate limited'),
          l10n,
        ),
      ).equals('Rate limited');
      check(
        notificationDisplayBody(
          notification(NotificationKind.chatCompletion, ''),
          l10n,
        ),
      ).equals('');
    });
  });

  test('a banner always says something', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    String text(String title, String body) => notificationBannerText(
      AppNotification(
        kind: NotificationKind.chatCompletion,
        scope: 'owui:a',
        title: title,
        body: body,
        sourceId: 'c1',
        dedupKey: 'owui:a|chat:c1:m',
      ),
      l10n,
    );
    check(text('Trip ideas', 'Six stops.')).equals('Trip ideas: Six stops.');
    check(text('', 'Six stops.')).equals('Six stops.');
    // A reply with no text of its own: an image, or only a tool's result.
    check(text('Trip ideas', '')).equals('Trip ideas');
    check(text('', '')).equals(l10n.notificationDefaultTitle);
    check(text('   ', '')).equals(l10n.notificationDefaultTitle);
    check(
      text('Is <@M:tide|Tide> right?', 'Yes.'),
    ).equals('Is @Tide right?: Yes.');
    check(
      notificationDisplayTitle(
        const AppNotification(
          kind: NotificationKind.chatCompletion,
          scope: 'owui:a',
          title: '   ',
          body: '',
          sourceId: 'c1',
          dedupKey: 'owui:a|chat:c1:m',
        ),
        l10n,
      ),
    ).equals(l10n.notificationDefaultTitle);
  });

  group('nextNotificationId', () {
    LocalNotificationService serviceAt(int millisecondsSinceEpoch) =>
        LocalNotificationService(
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(millisecondsSinceEpoch),
        );

    test('starts from the launch time, not at 1, so launches differ', () {
      const launch = 1760000000000;
      check(
        serviceAt(launch).nextNotificationId(),
      ).equals((launch & 0x7fffffff) + 1);
      // Launched a millisecond later, it starts one higher.
      check(
        serviceAt(launch + 1).nextNotificationId(),
      ).equals((launch & 0x7fffffff) + 2);
    });

    test('wraps within 31 bits', () {
      check(serviceAt(0x7fffffff).nextNotificationId()).equals(0);
    });
  });
}
