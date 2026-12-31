import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/features/notifications/services/notification_router.dart';
import 'package:conduit/features/notifications/services/notification_sound_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockLocalNotifications extends Mock
    implements LocalNotificationService {}

class _MockSound extends Mock implements NotificationSoundService {}

AppNotification _chat({
  String id = 'chat-1',
  String key = 'k-chat',
  String scope = 'owui:acct-1',
  NotificationKind kind = NotificationKind.chatCompletion,
}) => AppNotification(
  kind: kind,
  scope: scope,
  title: 'Title',
  body: 'Body',
  sourceId: id,
  dedupKey: key,
);

AppNotification _channel({String id = 'chan-1', String key = 'k-chan'}) =>
    AppNotification(
      kind: NotificationKind.channelMessage,
      scope: 'owui:acct-1',
      title: 'Ada',
      body: 'hi',
      sourceId: id,
      dedupKey: key,
    );

AppNotification _hermes({
  String session = 's-1',
  String key = 'k-hermes',
  String connection = 'conn-1',
  NotificationKind kind = NotificationKind.chatCompletion,
}) => AppNotification(
  kind: kind,
  scope: 'hermes:$connection',
  title: 'Plan',
  body: 'Done.',
  sourceId: session,
  dedupKey: key,
  group: 'hermes:$session',
);

void main() {
  // Master + both kinds + both sound flags on; surfaces on. Tests override.
  const allOn = AppSettings(
    notificationsEnabled: true,
    notificationSound: true,
    notificationSoundAlways: true,
    notificationInAppBanner: true,
    notificationSystem: true,
    notificationChatEnabled: true,
    notificationChannelEnabled: true,
    notificationScheduledEnabled: true,
  );

  // Viewing nothing, in account acct-1 and Hermes connection conn-1.
  const home = ActiveView(
    openWebUiAccountId: 'acct-1',
    hermesConnectionId: 'conn-1',
  );

  setUpAll(() {
    registerFallbackValue(_chat());
  });

  late _MockLocalNotifications local;
  late _MockSound sound;
  late List<AppNotification> banners;
  late List<AppNotification> unreads;
  late List<(String, String?)> claims;
  late bool claimResult;
  late DateTime now;

  setUp(() {
    local = _MockLocalNotifications();
    sound = _MockSound();
    banners = [];
    unreads = [];
    claims = [];
    claimResult = true;
    now = DateTime(2026, 10, 10, 12);
    var nextId = 0;
    when(() => local.nextNotificationId()).thenAnswer((_) => ++nextId);
    when(() => local.ready()).thenAnswer((_) async => true);
    when(
      () => local.show(
        any(),
        playSound: any(named: 'playSound'),
        id: any(named: 'id'),
      ),
    ).thenAnswer((_) async => true);
    when(() => sound.play()).thenAnswer((_) async {});
  });

  NotificationRouter build({
    AppSettings settings = allOn,
    ActiveView view = home,
    bool foreground = true,
    bool Function()? isForeground,
    ScopeNotificationsEnabled? scopeEnabled,
    Set<String> pushOn = const {},
    bool Function()? bannerWaits,
    Object? Function()? inUse,
    ActiveView Function()? viewNow,
  }) => NotificationRouter(
    readSettings: () => settings,
    readActiveView: viewNow ?? () => view,
    bannerWaits: bannerWaits ?? () => false,
    inUse: inUse ?? () => null,
    isAppForeground: isForeground ?? () => foreground,
    localNotifications: local,
    sound: sound,
    showInAppBanner: banners.add,
    onChannelUnread: unreads.add,
    claim: (key, localId) async {
      claims.add((key, localId));
      return claimResult;
    },
    scopeNotificationsEnabled: scopeEnabled,
    pushCovers: (notification) => pushOn.contains(notification.scope),
    now: () => now,
  );

  void verifyNeverShown() => verifyNever(
    () => local.show(
      any(),
      playSound: any(named: 'playSound'),
      id: any(named: 'id'),
    ),
  );

  group('signing out while a notification is routed', () {
    test('its account signed out during the sound shows nothing', () async {
      final playing = Completer<void>();
      when(() => sound.play()).thenAnswer((_) => playing.future);
      final router = build(foreground: false);
      final routing = router.route(_chat());
      router.signedOut(_chat().scope);
      playing.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      verifyNeverShown();
    });

    test('its account signed out before it came here shows nothing', () async {
      final router = build();
      final before = router.signOutMark(_chat().scope);
      router.signedOut(_chat().scope);
      check(await router.route(_chat(), signOuts: before))
          .equals(NotificationSurface.suppressed);
      verifyNever(() => sound.play());
      check(banners).isEmpty();
    });

    test('signing out of everything stops it too', () async {
      final playing = Completer<void>();
      when(() => sound.play()).thenAnswer((_) => playing.future);
      final router = build();
      final routing = router.route(_chat());
      router.signedOut(null);
      playing.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      check(banners).isEmpty();
    });

    test('another account signing out leaves it alone', () async {
      final playing = Completer<void>();
      when(() => sound.play()).thenAnswer((_) => playing.future);
      final router = build(foreground: false);
      final routing = router.route(_chat());
      router.signedOut('owui:someone-else');
      playing.complete();
      check(await routing).equals(NotificationSurface.system);
    });
  });

  // The sound plays first when it always plays: where the notification
  // shows is decided once it has, as the app then stands.
  group('the app moving while the sound plays', () {
    test('to the background, it shows as a system notification', () async {
      final playing = Completer<void>();
      when(() => sound.play()).thenAnswer((_) => playing.future);
      var foreground = true;
      final router = build(isForeground: () => foreground);
      final routing = router.route(_chat());
      foreground = false;
      playing.complete();
      check(await routing).equals(NotificationSurface.system);
      check(banners).isEmpty();
    });

    test('to the front, it shows as the banner', () async {
      final playing = Completer<void>();
      when(() => sound.play()).thenAnswer((_) => playing.future);
      var foreground = false;
      final router = build(isForeground: () => foreground);
      final routing = router.route(_chat());
      foreground = true;
      playing.complete();
      check(await routing).equals(NotificationSurface.banner);
      verifyNeverShown();
    });
  });

  group('gating', () {
    test('master toggle off suppresses everything', () async {
      final router = build(
        settings: allOn.copyWith(notificationsEnabled: false),
      );
      final surface = await router.route(_chat());
      check(surface).equals(NotificationSurface.suppressed);
      check(banners).isEmpty();
      verifyNeverShown();
      verifyNever(() => sound.play());
    });

    test('per-kind chat toggle off suppresses chat completions', () async {
      final router = build(
        settings: allOn.copyWith(notificationChatEnabled: false),
      );
      check(await router.route(_chat())).equals(NotificationSurface.suppressed);
    });

    test('per-kind channel toggle off suppresses channel messages', () async {
      final router = build(
        settings: allOn.copyWith(notificationChannelEnabled: false),
      );
      check(await router.route(_channel()))
          .equals(NotificationSurface.suppressed);
    });

    test('duplicate dedupKey is suppressed on the second delivery', () async {
      final router = build();
      check(await router.route(_chat(key: 'dup')))
          .equals(NotificationSurface.banner);
      check(await router.route(_chat(key: 'dup')))
          .equals(NotificationSurface.suppressed);
    });

    test('currently viewing the chat suppresses its completion', () async {
      final router = build(
        view: const ActiveView(chatId: 'chat-1', openWebUiAccountId: 'acct-1'),
      );
      check(await router.route(_chat(id: 'chat-1')))
          .equals(NotificationSurface.suppressed);
    });

    test('currently viewing the channel suppresses its message', () async {
      final router = build(
        view: const ActiveView(
          channelId: 'chan-1',
          openWebUiAccountId: 'acct-1',
        ),
      );
      check(await router.route(_channel(id: 'chan-1')))
          .equals(NotificationSurface.suppressed);
    });

    test(
      'backgrounded, the active chat still notifies (not suppressed)',
      () async {
        // Start a chat (it is the active view), then background the app: the
        // completion must still fire an OS notification.
        final router = build(
          foreground: false,
          view: const ActiveView(
            chatId: 'chat-1',
            openWebUiAccountId: 'acct-1',
          ),
        );
        check(await router.route(_chat(id: 'chat-1')))
            .equals(NotificationSurface.system);
      },
    );
  });

  group('surface selection', () {
    test('foreground shows an in-app banner only', () async {
      final router = build(foreground: true);
      check(await router.route(_chat())).equals(NotificationSurface.banner);
      check(banners).length.equals(1);
      verifyNeverShown();
    });

    test('foreground with banners off is silent', () async {
      final router = build(
        foreground: true,
        settings: allOn.copyWith(notificationInAppBanner: false),
      );
      check(await router.route(_chat())).equals(NotificationSurface.silent);
      check(banners).isEmpty();
    });

    test('background posts a system notification only', () async {
      final router = build(foreground: false);
      check(await router.route(_chat())).equals(NotificationSurface.system);
      check(banners).isEmpty();
      verify(
        () => local.show(
          any(),
          playSound: any(named: 'playSound'),
          id: any(named: 'id'),
        ),
      ).called(1);
    });

    test(
      'system notification sound follows the notificationSound pref',
      () async {
        final router = build(
          foreground: false,
          settings: allOn.copyWith(notificationSound: false),
        );
        await router.route(_chat());
        final played =
            verify(
                  () => local.show(
                    any(),
                    playSound: captureAny(named: 'playSound'),
                    id: any(named: 'id'),
                  ),
                ).captured.single
                as bool;
        check(played).isFalse();
      },
    );

    test('background with system off is silent', () async {
      final router = build(
        foreground: false,
        settings: allOn.copyWith(notificationSystem: false),
      );
      check(await router.route(_chat())).equals(NotificationSurface.silent);
      verifyNeverShown();
    });
  });

  group('side effects', () {
    test('a question answered before its alert came here makes no sound', () async {
      final router = build(
        settings: allOn.copyWith(notificationWaitingEnabled: true),
      );
      final alert = _chat().copyWith(kind: NotificationKind.chatWaiting);
      await router.withdrawWaiting(alert.dedupKey);
      check(await router.route(alert)).equals(NotificationSurface.suppressed);
      verifyNever(() => sound.play());
      check(banners).isEmpty();
    });

    test('sound plays only when sound AND soundAlways are on', () async {
      final router = build();
      await router.route(_chat());
      verify(() => sound.play()).called(1);
    });

    test('sound does not play when soundAlways is off', () async {
      final router = build(
        settings: allOn.copyWith(notificationSoundAlways: false),
      );
      await router.route(_chat());
      verifyNever(() => sound.play());
    });

    test('channel messages bump unread; chat completions do not', () async {
      final router = build();
      await router.route(_channel());
      await router.route(_chat());
      check(unreads).length.equals(1);
      check(unreads.single.kind).equals(NotificationKind.channelMessage);
    });

    // Open WebUI counts a channel message before it reads any notification
    // setting (`+layout.svelte`): switching alerts off leaves the unread
    // count rising, and only the alert goes.
    for (final (name, settings, scopeEnabled) in <(
      String,
      AppSettings,
      ScopeNotificationsEnabled?,
    )>[
      ('notifications', allOn.copyWith(notificationsEnabled: false), null),
      (
        'channel notifications',
        allOn.copyWith(notificationChannelEnabled: false),
        null,
      ),
      ("the account's notifications", allOn, (_) => false),
    ]) {
      for (final foreground in [true, false]) {
        final where = foreground ? 'foreground' : 'background';
        test('with $name off, a channel message alerts nothing but counts '
            'as unread once ($where)', () async {
          final router = build(
            settings: settings,
            scopeEnabled: scopeEnabled,
            foreground: foreground,
          );
          check(await router.route(_channel()))
              .equals(NotificationSurface.suppressed);
          check(await router.route(_channel()))
              .equals(NotificationSurface.suppressed);
          check(unreads).deepEquals([_channel()]);
          check(banners).isEmpty();
          check(claims).isEmpty();
          verifyNeverShown();
          verifyNever(() => sound.play());
        });
      }
    }

    test('with notifications off, the channel on screen still counts '
        'nothing', () async {
      final router = build(
        settings: allOn.copyWith(notificationsEnabled: false),
        view: const ActiveView(
          channelId: 'chan-1',
          openWebUiAccountId: 'acct-1',
        ),
      );
      await router.route(_channel(id: 'chan-1'));
      check(unreads).isEmpty();
    });

    // Open WebUI 0.12.1: a channel set to mentions only keeps counting
    // unread messages but does not alert.
    for (final foreground in [true, false]) {
      test('a muted channel message counts as unread without alerting '
          '(${foreground ? 'foreground' : 'background'})', () async {
        final router = build(foreground: foreground);
        check(
          await router.route(_channel(), alert: false),
        ).equals(NotificationSurface.suppressed);
        check(unreads).length.equals(1);
        check(banners).isEmpty();
        verifyNever(() => sound.play());
        verifyNever(
          () => local.show(any(), playSound: any(named: 'playSound')),
        );
      });
    }
  });
  group('kinds', () {
    test('a failed reply follows the chat toggle', () async {
      final failed = _chat(kind: NotificationKind.replyFailed);
      check(await build().route(failed)).equals(NotificationSurface.banner);
      final off = build(
        settings: allOn.copyWith(notificationChatEnabled: false),
      );
      check(
        await off.route(_chat(kind: NotificationKind.replyFailed, key: 'f2')),
      ).equals(NotificationSurface.suppressed);
    });

    test('a scheduled task follows its own toggle', () async {
      final task = _hermes(kind: NotificationKind.scheduledTask, key: 'cron');
      check(await build().route(task)).equals(NotificationSurface.banner);
      final off = build(
        settings: allOn.copyWith(
          notificationScheduledEnabled: false,
          notificationChatEnabled: true,
        ),
      );
      check(
        await off.route(
          _hermes(kind: NotificationKind.scheduledTask, key: 'cron-2'),
        ),
      ).equals(NotificationSurface.suppressed);
    });

    test('a test push is never surfaced', () async {
      final router = build(foreground: false);
      check(
        await router.route(_chat(kind: NotificationKind.pushTest)),
      ).equals(NotificationSurface.suppressed);
      verifyNeverShown();
      check(claims).isEmpty();
    });
  });

  group('scope-aware viewing', () {
    test('the same chat id in another account still notifies', () async {
      final router = build(
        view: const ActiveView(chatId: 'chat-1', openWebUiAccountId: 'acct-2'),
      );
      check(
        await router.route(_chat(id: 'chat-1')),
      ).equals(NotificationSurface.banner);
    });

    test('the open Hermes session suppresses its reply', () async {
      final router = build(
        view: const ActiveView(
          hermesConnectionId: 'conn-1',
          hermesSessionId: 's-1',
        ),
      );
      check(
        await router.route(_hermes()),
      ).equals(NotificationSurface.suppressed);
    });

    test('the same session on another connection still notifies', () async {
      final router = build(
        view: const ActiveView(
          hermesConnectionId: 'conn-2',
          hermesSessionId: 's-1',
        ),
      );
      check(await router.route(_hermes())).equals(NotificationSurface.banner);
    });

    test('a Direct reply is suppressed while its chat is open', () async {
      final router = build(
        view: const ActiveView(chatId: 'direct-local:1'),
      );
      check(
        await router.route(
          _chat(id: 'direct-local:1', scope: 'direct', key: 'direct|d'),
        ),
      ).equals(NotificationSurface.suppressed);
    });
  });

  group('claim', () {
    test('a system notification is claimed under its key and id', () async {
      var claimsWhenShown = -1;
      when(
        () => local.show(
          any(),
          playSound: any(named: 'playSound'),
          id: any(named: 'id'),
        ),
      ).thenAnswer((_) async {
        claimsWhenShown = claims.length;
        return true;
      });
      final router = build(foreground: false);
      check(
        await router.route(_chat(key: 'owui:acct-1|chat:c:m')),
      ).equals(NotificationSurface.system);
      // Claimed before posting, and again after: a push that took the key
      // over in between had no copy to remove yet.
      check(claimsWhenShown).equals(1);
      check(claims).deepEquals([
        ('owui:acct-1|chat:c:m', '1'),
        ('owui:acct-1|chat:c:m', '1'),
      ]);
      final posted = verify(
        () => local.show(
          any(),
          playSound: any(named: 'playSound'),
          id: captureAny(named: 'id'),
        ),
      ).captured.single;
      check(posted).equals(1);
    });

    test('a key another source claimed is not posted', () async {
      claimResult = false;
      final router = build(foreground: false);
      check(await router.route(_chat())).equals(NotificationSurface.suppressed);
      verifyNeverShown();
    });

    test('banners are not claimed', () async {
      await build(foreground: true).route(_chat());
      check(claims).isEmpty();
    });

    test('a push the extension already claimed is posted unclaimed', () async {
      claimResult = false;
      final router = build(foreground: false);
      check(
        await router.route(_chat(), alreadyClaimed: true),
      ).equals(NotificationSurface.system);
      check(claims).isEmpty();
    });
  });

  group('Hermes session window', () {
    test('another reply for the session within 120 s is dropped', () async {
      final router = build();
      check(
        await router.route(_hermes(key: 'hermes:conn-1|hermes:s-1:local-a')),
      ).equals(NotificationSurface.banner);
      now = now.add(const Duration(seconds: 119));
      check(
        await router.route(_hermes(key: 'hermes:conn-1|hermes:s-1:turn-7')),
      ).equals(NotificationSurface.suppressed);
    });

    test('after the window the session notifies again', () async {
      final router = build();
      await router.route(_hermes(key: 'a'));
      now = now.add(NotificationRouter.hermesGroupWindow);
      check(
        await router.route(_hermes(key: 'b')),
      ).equals(NotificationSurface.banner);
    });

    test('a reply hidden by its open session holds back nothing', () async {
      var foreground = true;
      var view = const ActiveView(
        hermesConnectionId: 'conn-1',
        hermesSessionId: 's-1',
      );
      final router = NotificationRouter(
        readSettings: () => allOn,
        readActiveView: () => view,
        isAppForeground: () => foreground,
        localNotifications: local,
        sound: sound,
        showInAppBanner: banners.add,
        onChannelUnread: unreads.add,
        now: () => now,
      );
      check(
        await router.route(_hermes(key: 'hermes:conn-1|hermes:s-1:local-a')),
      ).equals(NotificationSurface.suppressed);
      // A follow-up, then the app goes to the background.
      now = now.add(const Duration(seconds: 30));
      foreground = false;
      view = home;
      check(
        await router.route(_hermes(key: 'hermes:conn-1|hermes:s-1:local-b')),
      ).equals(NotificationSurface.system);
    });

    test('other sessions and connections are not held back', () async {
      final router = build();
      await router.route(_hermes(key: 'a'));
      check(
        await router.route(_hermes(key: 'b', session: 's-2')),
      ).equals(NotificationSurface.banner);
      check(
        await router.route(_hermes(key: 'c', connection: 'conn-2')),
      ).equals(NotificationSurface.banner);
    });

    test('Open WebUI replies in one chat are not grouped', () async {
      final router = build();
      AppNotification reply(String key) => _chat(key: key).copyWith(
        group: 'chat:chat-1',
      );
      check(await router.route(reply('a'))).equals(NotificationSurface.banner);
      check(await router.route(reply('b'))).equals(NotificationSurface.banner);
    });
  });

  group('a banner while a native sheet lies over the page', () {
    late bool sheet;
    late bool foreground;
    late ActiveView view;
    late Object account;
    late NotificationRouter router;
    setUp(() {
      (sheet, foreground, view, account) = (true, true, home, 'a');
      router = build(
        bannerWaits: () => sheet,
        isForeground: () => foreground,
        viewNow: () => view,
        inUse: () => account,
      );
    });
    void close() {
      sheet = false;
      router.appInFront();
    }

    test('waits, sounds at once, and shows once the sheet is gone', () async {
      check(await router.route(_chat())).equals(NotificationSurface.banner);
      router.appInFront();
      check(banners).isEmpty();
      verify(() => sound.play()).called(1);

      close();
      check(banners).length.equals(1);
      router.appInFront();
      check(banners).length.equals(1);
      verifyNeverShown();
    });

    test('shows the newest of several', () async {
      await router.route(_chat(id: 'chat-1', key: 'a'));
      await router.route(_chat(id: 'chat-2', key: 'b'));
      close();
      check(banners.map((n) => n.sourceId)).deepEquals(['chat-2']);
    });

    final waiting = _chat(kind: NotificationKind.chatWaiting)
        .copyWith(group: 'chat:chat-1');
    for (final (what, notification, meanwhile) in <(
      String,
      AppNotification,
      void Function(),
    )>[
      (
        'its chat was opened',
        _chat(),
        () => view = const ActiveView(
          chatId: 'chat-1',
          openWebUiAccountId: 'acct-1',
        ),
      ),
      ('another account is in use', _chat(), () => account = 'b'),
      (
        'its account was signed out',
        _chat(),
        () => router.signedOut('owui:acct-1'),
      ),
      (
        'its question was answered',
        waiting,
        () => router.withdrawWaiting(waiting.dedupKey).ignore(),
      ),
    ]) {
      test('says nothing once $what, and an older one goes', () async {
        await router.route(
          _chat(id: 'chat-0', key: 'older', scope: 'owui:acct-2'),
        );
        await router.route(notification);
        meanwhile();
        close();
        check(banners.map((n) => n.sourceId)).deepEquals([
          if (what != 'another account is in use') 'chat-0',
        ]);
      });
    }

    test('waits on while the app is in the background', () async {
      await router.route(_chat());
      foreground = false;
      close();
      check(banners).isEmpty();
      foreground = true;
      router.appInFront();
      check(banners).length.equals(1);
    });
  });

  group("each scope's own switch", () {
    test('an inactive account with its switch off is suppressed', () async {
      final router = build(
        foreground: false,
        scopeEnabled: (scope) => scope != 'owui:acct-2',
      );
      check(
        await router.route(_chat(scope: 'owui:acct-2', key: 'a')),
      ).equals(NotificationSurface.suppressed);
      check(
        await router.route(_chat(scope: 'owui:acct-1', key: 'b')),
      ).equals(NotificationSurface.system);
    });

    test("an account's own switch on wins over the active one's off", () async {
      final router = build(
        settings: allOn.copyWith(notificationsEnabled: false),
        scopeEnabled: (scope) => scope == 'owui:acct-2',
      );
      check(
        await router.route(_chat(scope: 'owui:acct-2')),
      ).equals(NotificationSurface.banner);
    });

    test('Hermes and Direct follow the switch given for them', () async {
      final router = build(
        scopeEnabled: (scope) => !scope.startsWith('hermes:'),
      );
      check(await router.route(_hermes())).equals(
        NotificationSurface.suppressed,
      );
      check(
        await router.route(_chat(scope: 'direct', key: 'd')),
      ).equals(NotificationSurface.banner);
    });
  });

  group('a source whose key a push cannot share', () {
    AppNotification watched({String key = 'hermes:conn-1|hermes:s-1:local'}) =>
        _hermes(key: key).copyWith(sharesPushDedupKey: false);

    test('leaves the background notification to a verified push', () async {
      final router = build(foreground: false, pushOn: {'hermes:conn-1'});
      check(await router.route(watched())).equals(
        NotificationSurface.suppressed,
      );
      verifyNeverShown();
      check(claims).isEmpty();
    });

    test('still counts a channel message it leaves to push as unread', () async {
      final router = build(foreground: false, pushOn: {'owui:acct-1'});
      final unnamed = _channel().copyWith(sharesPushDedupKey: false);
      check(await router.route(unnamed)).equals(
        NotificationSurface.suppressed,
      );
      verifyNeverShown();
      check(claims).isEmpty();
      check(unreads).deepEquals([unnamed]);
    });

    test('counts a channel message it leaves to push once', () async {
      final router = build(foreground: false, pushOn: {'owui:acct-1'});
      final unnamed = _channel().copyWith(sharesPushDedupKey: false);
      await router.route(unnamed);
      await router.route(unnamed);
      verifyNeverShown();
      check(unreads).deepEquals([unnamed]);
    });

    group('a channel message counted before its push', () {
      late bool foreground;
      late NotificationRouter router;

      // A frame that named no message, and the push for the same message,
      // which carries the server's message id. Both preview its text.
      AppNotification frame(
        String digest, {
        String channel = 'chan-1',
        String text = 'hi',
      }) => _channel(
        id: channel,
        key: 'owui:acct-1|channel:$channel:$digest',
      ).copyWith(sharesPushDedupKey: false, body: text);
      AppNotification pushed(
        String messageId, {
        String channel = 'chan-1',
        String text = 'hi',
      }) => _channel(
        id: channel,
        key: 'owui:acct-1|channel:$channel:$messageId',
      ).copyWith(body: text);

      setUp(() {
        foreground = false;
        router = build(
          isForeground: () => foreground,
          pushOn: {'owui:acct-1'},
        );
      });

      test('is not counted again by the push in the foreground', () async {
        final unnamed = frame('digest-1');
        await router.route(unnamed);
        // The app comes back before the push is shown, which hands it over.
        foreground = true;
        final push = pushed('m-1');
        check(
          await router.route(push, alreadyClaimed: true),
        ).equals(NotificationSurface.banner);
        check(banners).deepEquals([push]);
        check(unreads).deepEquals([unnamed]);
      });

      for (final (name, settings) in [
        ('', allOn),
        (', notifications off', allOn.copyWith(notificationsEnabled: false)),
      ]) {
        test('in the foreground, is not counted again by its push, and '
            "leaves another message's push to count$name", () async {
          foreground = true;
          router = build(
            settings: settings,
            isForeground: () => foreground,
            pushOn: {'owui:acct-1'},
          );
          final unnamed = frame('digest-1', text: 'See you at 3');
          await router.route(unnamed);
          final other = pushed('m-2', text: 'Lunch?');
          await router.route(other, alreadyClaimed: true);
          await router.route(
            pushed('m-1', text: 'See you at 3'),
            alreadyClaimed: true,
          );
          check(unreads).deepEquals([unnamed, other]);
        });
      }

      test("is not taken by another message's push", () async {
        final unnamed = frame('digest-1', text: 'See you at 3');
        await router.route(unnamed);
        foreground = true;
        // Another message in the channel, whose frame came with its id, or
        // never came: its push counts it.
        final other = pushed('m-2', text: 'Lunch?');
        await router.route(other, alreadyClaimed: true);
        // The push for the frame's own message still finds its count.
        await router.route(
          pushed('m-1', text: 'See you at 3'),
          alreadyClaimed: true,
        );
        check(unreads).deepEquals([unnamed, other]);
      });

      test('with the same text as another is taken once per push', () async {
        final first = frame('digest-1', text: 'ok');
        final second = frame('digest-2', text: 'ok');
        await router.route(first);
        await router.route(second);
        foreground = true;
        await router.route(pushed('m-1', text: 'ok'), alreadyClaimed: true);
        await router.route(pushed('m-2', text: 'ok'), alreadyClaimed: true);
        check(unreads).deepEquals([first, second]);
        // A third has nothing left to take.
        final third = pushed('m-3', text: 'ok');
        await router.route(third, alreadyClaimed: true);
        check(unreads).deepEquals([first, second, third]);
      });

      test('matches its push through mentions, markup and a table', () async {
        // The frame as the socket classifies it, with no message id...
        final unnamed = const NotificationEventClassifier()
            .classifyChannelEvent(
              {
                'channel_id': 'chan-1',
                'channel': {'type': 'group', 'name': 'general'},
                'data': {
                  'type': 'message',
                  'data': {
                    'user': {'id': 'user-2', 'name': 'Ada'},
                    'content':
                        '<@U:user-3|Bob> see you at **3**\n\n'
                        '- bring [the doc](https://x.test/doc)\n\n'
                        '| Day | Tide |\n| --- | --- |\n| Mon | High |',
                  },
                },
              },
              currentUserId: 'user-1',
              scope: 'owui:acct-1',
            )!;
        await router.route(unnamed);
        foreground = true;
        // ...and its push as the Conduit Push function previews it.
        AppNotification push(String messageId, String preview) =>
            appNotificationFromCp1({
              'v': 1,
              'k': 'channel',
              'src': 'owui',
              'ids': {'channel': 'chan-1', 'msg': messageId},
              't': '#general',
              'a': 'Ada',
              'b': preview,
              'dk': 'channel:chan-1:$messageId',
              'g': 'channel:chan-1',
            }, scope: 'owui:acct-1')!;
        final other = push('m-2', 'Lunch?');
        await router.route(other, alreadyClaimed: true);
        await router.route(
          push(
            'm-1',
            '@Bob see you at 3 bring the doc '
                '| Day | Tide | | --- | --- | | Mon | High |',
          ),
          alreadyClaimed: true,
        );
        check(unreads).deepEquals([unnamed, other]);
      });

      test('matches its push, and no other, by the text that has', () async {
        final long = '| Day | Tide |\n| --- | --- |\n${[
          for (var day = 1; day < 20; day++) '| $day | $day:10 |',
        ].join('\n')}';
        for (final (content, own, other) in [
          ('Deploy alpha-beta', 'Deploy alpha-beta', 'Deploy alpha beta'),
          ('Tasks:\n- [x] done', 'Tasks: [x] done', 'Tasks: done'),
          (
            long,
            clipNotificationText(long, notificationPreviewLimit),
            clipNotificationText('$long.', 120),
          ),
        ]) {
          foreground = false;
          unreads.clear();
          router = build(
            isForeground: () => foreground,
            pushOn: {'owui:acct-1'},
          );
          final unnamed = const NotificationEventClassifier()
              .classifyChannelEvent(
                {
                  'channel_id': 'chan-1',
                  'channel': {'type': 'group', 'name': 'general'},
                  'data': {
                    'type': 'message',
                    'data': {
                      'user': {'id': 'user-2', 'name': 'Ada'},
                      'content': content,
                    },
                  },
                },
                currentUserId: 'user-1',
                scope: 'owui:acct-1',
              )!;
          await router.route(unnamed);
          foreground = true;
          final another = pushed('m-2', text: other);
          await router.route(another, alreadyClaimed: true);
          await router.route(pushed('m-1', text: own), alreadyClaimed: true);
          check(because: content, unreads).deepEquals([unnamed, another]);
        }
      });

      test('with no push after still counts once', () async {
        final unnamed = frame('digest-1');
        await router.route(unnamed);
        foreground = true;
        // Another channel's push takes nothing from this one.
        final other = pushed('m-9', channel: 'chan-2');
        await router.route(other, alreadyClaimed: true);
        check(unreads).deepEquals([unnamed, other]);
      });

      test('leaves other messages to count', () async {
        final unnamed = frame('digest-1');
        await router.route(unnamed);
        foreground = true;
        // A frame with its own key is no push: it counts, and takes nothing.
        final named = pushed('m-2');
        await router.route(named);
        await router.route(pushed('m-1'), alreadyClaimed: true);
        final later = pushed('m-3');
        await router.route(later, alreadyClaimed: true);
        check(unreads).deepEquals([unnamed, named, later]);
      });

      test('is taken by its push even with the channel on screen', () async {
        var view = home;
        router = NotificationRouter(
          readSettings: () => allOn,
          readActiveView: () => view,
          isAppForeground: () => foreground,
          localNotifications: local,
          sound: sound,
          showInAppBanner: banners.add,
          onChannelUnread: unreads.add,
          pushCovers: (notification) => notification.scope == 'owui:acct-1',
          now: () => now,
        );
        final unnamed = frame('digest-1');
        await router.route(unnamed);
        foreground = true;
        view = const ActiveView(
          openWebUiAccountId: 'acct-1',
          channelId: 'chan-1',
        );
        check(
          await router.route(pushed('m-1'), alreadyClaimed: true),
        ).equals(NotificationSurface.suppressed);
        // The next message's push, with the channel closed, counts.
        view = home;
        final later = pushed('m-2');
        await router.route(later, alreadyClaimed: true);
        check(unreads).deepEquals([unnamed, later]);
      });

      test('stands in for its push only for a while', () async {
        final unnamed = frame('digest-1');
        await router.route(unnamed);
        now = now.add(NotificationRouter.countedForPushWindow);
        foreground = true;
        final push = pushed('m-1');
        await router.route(push, alreadyClaimed: true);
        check(unreads).deepEquals([unnamed, push]);
      });

      test('keeps only the latest few per channel', () async {
        const cap = NotificationRouter.countedForPushCap;
        for (var i = 0; i <= cap; i++) {
          await router.route(frame('digest-$i', text: 'message $i'));
        }
        foreground = true;
        for (var i = 0; i <= cap; i++) {
          await router.route(
            pushed('m-$i', text: 'message $i'),
            alreadyClaimed: true,
          );
        }
        // The oldest was let go of, so its push counts it again.
        check(unreads).length.equals(cap + 2);
        check(unreads.last.dedupKey).equals('owui:acct-1|channel:chan-1:m-0');
      });

      group('when its push came first', () {
        test('is not counted again by its frame in the background', () async {
          foreground = true;
          final push = pushed('m-1', text: 'See you at 3');
          await router.route(push, alreadyClaimed: true);
          // The app goes to the background before the frame, which names no
          // message, arrives.
          foreground = false;
          await router.route(frame('digest-1', text: 'See you at 3'));
          check(unreads).deepEquals([push]);
        });

        test('is not counted again by its frame in the foreground', () async {
          foreground = true;
          final push = pushed('m-1');
          await router.route(push, alreadyClaimed: true);
          await router.route(frame('digest-1'));
          check(unreads).deepEquals([push]);
        });

        test("leaves another message's frame to count", () async {
          foreground = true;
          final push = pushed('m-1', text: 'See you at 3');
          await router.route(push, alreadyClaimed: true);
          foreground = false;
          final other = frame('digest-2', text: 'Lunch?');
          await router.route(other);
          // The push's own frame still finds its count.
          await router.route(frame('digest-1', text: 'See you at 3'));
          check(unreads).deepEquals([push, other]);
        });

        test('with the same text as another is taken once per frame', () async {
          foreground = true;
          final first = pushed('m-1', text: 'ok');
          final second = pushed('m-2', text: 'ok');
          await router.route(first, alreadyClaimed: true);
          await router.route(second, alreadyClaimed: true);
          check(unreads).deepEquals([first, second]);
          foreground = false;
          await router.route(frame('digest-1', text: 'ok'));
          await router.route(frame('digest-2', text: 'ok'));
          check(unreads).deepEquals([first, second]);
          // A third has nothing left to take.
          final third = frame('digest-3', text: 'ok');
          await router.route(third);
          check(unreads).deepEquals([first, second, third]);
        });

        test('is found by a frame routed while the push plays', () async {
          final playing = Completer<void>();
          when(() => sound.play()).thenAnswer((_) => playing.future);
          foreground = true;
          final push = pushed('m-1');
          final routing = router.route(push, alreadyClaimed: true);
          // The frame arrives in the background while the push's sound is
          // still playing, before the push has counted the message.
          foreground = false;
          await router.route(frame('digest-1'));
          playing.complete();
          await routing;
          check(unreads).deepEquals([push]);
        });
      });
    });

    test('still shows a banner in the foreground', () async {
      final router = build(pushOn: {'hermes:conn-1'});
      check(await router.route(watched())).equals(NotificationSurface.banner);
    });

    test('posts in the background without verified push', () async {
      final router = build(foreground: false, pushOn: {'hermes:conn-2'});
      check(await router.route(watched())).equals(NotificationSurface.system);
    });

    test('asks push about the notification itself, not just its scope', () async {
      // Push is on for the connection, but only session s-1's turns push:
      // s-2's turn started before push was on, so the plugin never watched it.
      final router = NotificationRouter(
        readSettings: () => allOn,
        readActiveView: () => home,
        isAppForeground: () => false,
        localNotifications: local,
        sound: sound,
        showInAppBanner: banners.add,
        onChannelUnread: unreads.add,
        pushCovers: (notification) => notification.sourceId == 's-1',
        now: () => now,
      );
      check(await router.route(watched())).equals(
        NotificationSurface.suppressed,
      );
      final unwatched = _hermes(
        session: 's-2',
        key: 'hermes:conn-1|hermes:s-2:local',
      ).copyWith(sharesPushDedupKey: false);
      check(await router.route(unwatched)).equals(NotificationSurface.system);
    });

    test('does not hold back the push that follows in the foreground', () async {
      var foreground = false;
      final router = NotificationRouter(
        readSettings: () => allOn,
        readActiveView: () => home,
        isAppForeground: () => foreground,
        localNotifications: local,
        sound: sound,
        showInAppBanner: banners.add,
        onChannelUnread: unreads.add,
        pushCovers: (notification) => notification.scope == 'hermes:conn-1',
        now: () => now,
      );
      check(await router.route(watched())).equals(
        NotificationSurface.suppressed,
      );
      // The app comes back before the push is shown, which hands it over.
      foreground = true;
      check(
        await router.route(
          _hermes(key: 'hermes:conn-1|hermes:s-1:turn-9'),
          alreadyClaimed: true,
        ),
      ).equals(NotificationSurface.banner);
    });

    test('a frame with a shared key posts as usual', () async {
      final router = build(foreground: false, pushOn: {'owui:acct-1'});
      check(await router.route(_chat())).equals(NotificationSurface.system);
    });
  });

  // The phone routes with its own side effects (dedup, push cover, claims,
  // per-account switches), but the gating it shares with other hosts must
  // answer as decideNotification does.
  test('routes as the shared gating chain decides', () async {
    // acct-1 turned its own scheduled tasks on.
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(
      accountScopedPreferenceKey(
        PreferenceKeys.notificationOpenWebUiScheduledEnabled,
        'acct-1',
      ),
      true,
    );
    final variants = <String, AppSettings>{
      'all on': allOn,
      'master off': allOn.copyWith(notificationsEnabled: false),
      'chats off': allOn.copyWith(notificationChatEnabled: false),
      'channels off': allOn.copyWith(notificationChannelEnabled: false),
      'Hermes tasks off': allOn.copyWith(notificationScheduledEnabled: false),
      'no banner': allOn.copyWith(notificationInAppBanner: false),
      'no system': allOn.copyWith(notificationSystem: false),
      'no sound': allOn.copyWith(notificationSound: false),
      'sound not always': allOn.copyWith(notificationSoundAlways: false),
    };
    var n = 0;
    for (final MapEntry(key: name, value: settings) in variants.entries) {
      // A scheduled task, of an account or of Hermes, has no view to be on.
      for (final (kind, scope, views) in [
        (NotificationKind.chatCompletion, 'owui:acct-1', [true, false]),
        (NotificationKind.channelMessage, 'owui:acct-1', [true, false]),
        (NotificationKind.scheduledTask, 'owui:acct-1', [false]),
        (NotificationKind.scheduledTask, 'hermes:conn-1', [false]),
      ]) {
        for (final foreground in [true, false]) {
          for (final viewing in views) {
            for (final alert in [true, false]) {
              final key = 'pin-${n++}';
              final notification = switch (kind) {
                NotificationKind.channelMessage => _channel(key: key),
                _ when scope.startsWith('hermes:') => _hermes(
                  kind: kind,
                  key: key,
                ),
                _ => _chat(kind: kind, key: key),
              };
              final view = !viewing
                  ? home
                  : kind == NotificationKind.channelMessage
                  ? const ActiveView(
                      openWebUiAccountId: 'acct-1',
                      channelId: 'chan-1',
                    )
                  : const ActiveView(
                      openWebUiAccountId: 'acct-1',
                      chatId: 'chat-1',
                    );
              unreads.clear();
              clearInteractions(sound);
              final routed = await build(
                settings: settings,
                view: view,
                foreground: foreground,
              ).route(notification, alert: alert);
              final decided = decideNotification(
                settings: settings,
                kind: kind,
                scope: scope,
                foreground: foreground,
                viewing: viewing,
                alert: alert,
              );
              final row =
                  '$name, ${kind.name} in $scope, foreground $foreground, '
                  'viewing $viewing, alert $alert';
              check(because: row, routed).equals(decided.surface);
              check(because: row, unreads.isNotEmpty)
                  .equals(decided.countsUnread);
              if (decided.cue) {
                verify(() => sound.play()).called(1);
              } else {
                verifyNever(() => sound.play());
              }
            }
          }
        }
      }
    }
  });
}
