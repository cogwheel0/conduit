import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesPromptWatch;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesApprovalMeta, kHermesDecisionMeta;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _session = WaitingPromptOpened(
  'hermes:conn-1:approval-7',
  scope: NotificationScope.hermes('conn-1'),
  chatId: 'session-9',
  group: 'hermes:session-9',
  title: 'Garden irrigation',
);

const _settings = AppSettings(
  notificationsEnabled: true,
  notificationInAppBanner: true,
  notificationSystem: true,
  notificationChatEnabled: true,
);

void main() {
  group('WaitingAlerts', () {
    late List<AppNotification> raised;
    late List<String> withdrawn;
    late WaitingAlerts alerts;

    void start() {
      raised = [];
      withdrawn = [];
      alerts = WaitingAlerts(raise: raised.add, withdraw: withdrawn.add);
    }

    test('a prompt still open after the grace raises one alert: the chat\'s '
        'title, the device\'s own line, threaded with the chat', () {
      fakeAsync((async) {
        start();
        alerts.onChange(_session);
        async.elapse(const Duration(seconds: 9));
        check(raised).isEmpty();
        async.elapse(const Duration(seconds: 1));
        final alert = raised.single;
        check(alert.kind).equals(NotificationKind.chatWaiting);
        check(alert.scope).equals('hermes:conn-1');
        check(alert.sourceId).equals('session-9');
        check(alert.title).equals('Garden irrigation');
        check(alert.body).isEmpty();
        check(alert.group).equals('hermes:session-9');
        check(alert.sharesPushDedupKey).isFalse();
        async.elapse(const Duration(minutes: 5));
        check(raised).length.equals(1);
      });
    });

    // The device's notification ledger outlives the app: an alert that reused
    // an earlier run's key would be refused as already shown.
    test('a prompt that opens again after a restart alerts under a key of '
        'its own', () {
      fakeAsync((async) {
        start();
        alerts.onChange(_session);
        async.elapse(WaitingAlerts.defaultGrace);
        final before = raised.single.dedupKey;
        alerts.dispose();
        async.elapse(const Duration(minutes: 3));
        start();
        alerts.onChange(_session);
        async.elapse(WaitingAlerts.defaultGrace);
        check(raised.single.dedupKey).not((it) => it.equals(before));
        check(raised.single.dedupKey).startsWith('hermes:conn-1|waiting:');
      });
    });

    test('a settled prompt names its chat, whether or not it alerted', () {
      fakeAsync((async) {
        final settled = <String>[];
        final alerts = WaitingAlerts(
          raise: (_) {},
          withdraw: (_) {},
          settledIn: (scope, group) => settled.add('$scope|$group'),
        );
        alerts.onChange(_session);
        alerts.onChange(WaitingPromptSettled(_session.key));
        const second = WaitingPromptOpened(
          'hermes:conn-1:approval-8',
          scope: NotificationScope.hermes('conn-1'),
          chatId: 'session-9',
          group: 'hermes:session-9',
        );
        alerts.onChange(second);
        async.elapse(WaitingAlerts.defaultGrace);
        alerts.onChange(WaitingPromptSettled(second.key));
        check(settled).deepEquals([
          'hermes:conn-1|hermes:session-9',
          'hermes:conn-1|hermes:session-9',
        ]);
      });
    });

    test('a prompt answered within the grace raises nothing', () {
      fakeAsync((async) {
        start();
        alerts.onChange(_session);
        async.elapse(const Duration(seconds: 4));
        alerts.onChange(WaitingPromptSettled(_session.key));
        async.elapse(const Duration(minutes: 1));
        check(raised).isEmpty();
        check(withdrawn).isEmpty();
      });
    });

    test('a prompt answered after its alert takes the alert back', () {
      fakeAsync((async) {
        start();
        alerts.onChange(_session);
        async.elapse(WaitingAlerts.defaultGrace);
        alerts.onChange(WaitingPromptSettled(_session.key));
        check(withdrawn).deepEquals([raised.single.dedupKey]);
      });
    });

    test('a prompt announced after it settled stays quiet, and each prompt '
        'alerts under a key of its own', () {
      fakeAsync((async) {
        start();
        alerts
          ..onChange(const WaitingPromptSettled('mcp-approval-1'))
          ..onChange(
            const WaitingPromptOpened(
              'mcp-approval-1',
              scope: NotificationScope.direct(),
              chatId: 'direct-local:1',
              group: 'chat:direct-local:1',
            ),
          )
          ..onChange(_session)
          ..onChange(
            const WaitingPromptOpened(
              'hermes:conn-1:approval-8',
              scope: NotificationScope.hermes('conn-1'),
              chatId: 'session-9',
              group: 'hermes:session-9',
            ),
          );
        async.elapse(WaitingAlerts.defaultGrace);
        check(raised).length.equals(2);
        check(raised.first.dedupKey)
            .not((it) => it.equals(raised.last.dedupKey));
      });
    });
  });

  group('a waiting alert through the router', () {
    late List<String> effects;

    NotificationRouter router({
      AppSettings settings = _settings,
      ActiveView view = const ActiveView(),
      bool foreground = true,
      Future<void>? sound,
    }) {
      effects = [];
      return NotificationRouter(
        readSettings: () => settings,
        readActiveView: () => view,
        isAppForeground: () => foreground,
        localNotifications: _Delivery(effects),
        sound: _Sound(sound),
        showInAppBanner: (n) => effects.add('banner:${n.sourceId}'),
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
    }

    AppNotification alert() => appNotificationForWaitingPrompt(_session, '1');

    test('is held back while its chat shows', () async {
      final shown = router(
        view: const ActiveView(
          hermesConnectionId: 'conn-1',
          hermesSessionId: 'session-9',
        ),
      );
      check(await shown.route(alert())).equals(NotificationSurface.suppressed);
      check(effects).isEmpty();

      check(await router().route(alert())).equals(NotificationSurface.banner);
    });

    test('one whose prompt is answered while its sound plays shows nothing, '
        'in the foreground or the background', () async {
      for (final foreground in [true, false]) {
        final playing = Completer<void>();
        final held = router(
          settings: _settings.copyWith(
            notificationSound: true,
            notificationSoundAlways: true,
          ),
          foreground: foreground,
          sound: playing.future,
        );
        final routing = held.route(alert());
        await held.withdrawWaiting(alert().dedupKey);
        playing.complete();
        check(await routing).equals(NotificationSurface.suppressed);
        check(effects).isEmpty();
      }
    });

    // The push and the app's own alert for one prompt have keys of their
    // own (Hermes names the push by an id only its plugin sees): in the
    // foreground, whichever comes second for the chat shows nothing.
    test('in the foreground, one prompt\'s push and its alert show once, '
        'in either order', () async {
      final push = alert().copyWith(
        dedupKey: 'hermes:conn-1|hermes:session-9:waiting:req-1',
        sharesPushDedupKey: true,
      );
      final pushFirst = router();
      check(await pushFirst.route(push, alreadyClaimed: true))
          .equals(NotificationSurface.banner);
      check(await pushFirst.route(alert()))
          .equals(NotificationSurface.suppressed);
      check(effects).deepEquals(['banner:session-9']);

      final alertFirst = router();
      check(await alertFirst.route(alert())).equals(NotificationSurface.banner);
      check(await alertFirst.route(push, alreadyClaimed: true))
          .equals(NotificationSurface.suppressed);
      check(effects).deepEquals(['banner:session-9']);

      // Once that prompt is answered, the chat's next prompt pushes again.
      await alertFirst.withdrawWaiting(alert().dedupKey);
      final next = push.copyWith(
        dedupKey: 'hermes:conn-1|hermes:session-9:waiting:req-2',
      );
      check(await alertFirst.route(next, alreadyClaimed: true))
          .equals(NotificationSurface.banner);
    });

    AppNotification pushFor(String request) => alert().copyWith(
      dedupKey: 'hermes:conn-1|hermes:session-9:waiting:$request',
      sharesPushDedupKey: true,
    );

    test('a waiting push that showed nothing holds back no alert', () async {
      var settings = _settings.copyWith(notificationInAppBanner: false);
      var view = const ActiveView(
        hermesConnectionId: 'conn-1',
        hermesSessionId: 'session-9',
      );
      final shown = <String>[];
      final foreground = NotificationRouter(
        readSettings: () => settings,
        readActiveView: () => view,
        isAppForeground: () => true,
        localNotifications: _Delivery([]),
        sound: _Sound(),
        showInAppBanner: (n) => shown.add(n.dedupKey),
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      // Its chat on screen, then banners off.
      check(await foreground.route(pushFor('req-1'), alreadyClaimed: true))
          .equals(NotificationSurface.suppressed);
      view = const ActiveView();
      check(await foreground.route(pushFor('req-2'), alreadyClaimed: true))
          .equals(NotificationSurface.silent);
      settings = _settings;
      check(await foreground.route(alert())).equals(NotificationSurface.banner);
      check(shown).deepEquals([alert().dedupKey]);
    });

    test('a waiting push still on its way holds back the alert until it '
        'shows, or shows nothing', () async {
      final playing = Completer<void>();
      final settings = _settings.copyWith(
        notificationSound: true,
        notificationSoundAlways: true,
      );
      final foreground = NotificationRouter(
        readSettings: () => settings,
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        localNotifications: _Delivery([]),
        sound: _Sound(playing.future),
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final routing = foreground.route(pushFor('req-1'), alreadyClaimed: true);
      final early = appNotificationForWaitingPrompt(_session, 'early');
      check(await foreground.route(early))
          .equals(NotificationSurface.suppressed);
      // It ends showing nothing: its connection was signed out meanwhile.
      foreground.signedOut('hermes:conn-1');
      playing.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      check(await foreground.route(alert())).equals(NotificationSurface.banner);
    });

    // Whichever routes first can still show nothing: here the app leaves the
    // front, with system notifications off, while its sound plays.
    for (final pushFirst in [true, false]) {
      test('${pushFirst ? 'an alert held back by a push' : 'a push held back '
                    'by an alert'} that then showed nothing shows once the '
          'app is in front, unless its prompt settled', () async {
        for (final answered in [false, true]) {
          final playing = Completer<void>();
          var foreground = true;
          final shown = <String>[];
          final routed = NotificationRouter(
            readSettings: () => _settings.copyWith(
              notificationSystem: false,
              notificationSound: true,
              notificationSoundAlways: true,
            ),
            readActiveView: () => const ActiveView(),
            isAppForeground: () => foreground,
            localNotifications: _Delivery([]),
            sound: _Sound(playing.future),
            showInAppBanner: (n) => shown.add(n.dedupKey),
            onChannelUnread: (_) {},
            scopeNotificationsEnabled: (_) => true,
          );
          final push = pushFor('req-1');
          final first = pushFirst
              ? routed.route(push, alreadyClaimed: true)
              : routed.route(alert());
          check(
            await (pushFirst
                ? routed.route(alert())
                : routed.route(push, alreadyClaimed: true)),
          ).equals(NotificationSurface.suppressed);
          foreground = false;
          playing.complete();
          check(await first).equals(NotificationSurface.silent);
          await pumpEventQueue();
          check(shown).isEmpty();

          if (answered) {
            await routed.withdrawWaiting(alert().dedupKey);
            routed.waitingSettled('hermes:conn-1', 'hermes:session-9');
          }
          foreground = true;
          routed
            ..appInFront()
            ..appInFront();
          await pumpEventQueue();
          check(shown).deepEquals([
            if (!answered) (pushFirst ? alert() : push).dedupKey,
          ]);
        }
      });
    }

    // With system notifications off, or blocked, nothing shows outside the
    // app's page: in the background, or with a native page over it.
    for (final (away, blocked) in [
      ('leaves the front', false),
      ('leaves the front, messages blocked,', true),
      ('is covered', false),
    ]) {
      test('one held back that goes again as the app $away shows once its '
          'page is seen', () async {
        final first = Completer<void>();
        final sound = _Sound(first.future);
        final delivery = _Delivery([])..blocked = blocked;
        final covered = away == 'is covered';
        var seen = true;
        final shown = <String>[];
        final routed = NotificationRouter(
          readSettings: () => _settings.copyWith(
            notificationSystem: blocked,
            notificationSound: true,
            notificationSoundAlways: true,
          ),
          readActiveView: () => const ActiveView(),
          isAppForeground: () => covered || seen,
          bannerSeen: () => !covered || seen,
          localNotifications: delivery,
          sound: sound,
          showInAppBanner: (n) => shown.add(n.dedupKey),
          onChannelUnread: (_) {},
          scopeNotificationsEnabled: (_) => true,
        );
        final routing = routed.route(alert());
        await routed.route(pushFor('req-1'), alreadyClaimed: true);
        seen = false;
        first.complete();
        await routing;

        final again = Completer<void>();
        sound.playing = again.future;
        seen = true;
        routed.appInFront();
        await pumpEventQueue();
        seen = false;
        again.complete();
        await pumpEventQueue();
        check(shown).isEmpty();
        seen = true;
        routed.appInFront();
        await pumpEventQueue();
        check(shown).deepEquals([pushFor('req-1').dedupKey]);
        routed.appInFront();
        await pumpEventQueue();
        check(shown).length.equals(1);
      });
    }

    test('a push held back is not shown when its prompt is answered while it '
        'goes again', () async {
      final first = Completer<void>();
      final sound = _Sound(first.future);
      var foreground = true;
      final shown = <String>[];
      final routed = NotificationRouter(
        readSettings: () => _settings.copyWith(
          notificationSystem: false,
          notificationSound: true,
          notificationSoundAlways: true,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => foreground,
        localNotifications: _Delivery([]),
        sound: sound,
        showInAppBanner: (n) => shown.add(n.dedupKey),
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final routing = routed.route(alert());
      await routed.route(pushFor('req-1'), alreadyClaimed: true);
      foreground = false;
      first.complete();
      await routing;

      final again = Completer<void>();
      sound.playing = again.future;
      foreground = true;
      routed.appInFront();
      await pumpEventQueue();
      check(sound.plays).equals(2);
      await routed.withdrawWaiting(alert().dedupKey);
      routed.waitingSettled('hermes:conn-1', 'hermes:session-9');
      again.complete();
      await pumpEventQueue();
      check(shown).isEmpty();
    });

    test('with banners off, a prompt\'s push and its alert play one sound', () async {
      for (final pushFirst in [true, false]) {
        final playing = Completer<void>();
        final sound = _Sound(playing.future);
        final routed = NotificationRouter(
          readSettings: () => _settings.copyWith(
            notificationInAppBanner: false,
            notificationSound: true,
            notificationSoundAlways: true,
          ),
          readActiveView: () => const ActiveView(),
          isAppForeground: () => true,
          localNotifications: _Delivery([]),
          sound: sound,
          showInAppBanner: (_) {},
          onChannelUnread: (_) {},
          scopeNotificationsEnabled: (_) => true,
        );
        Future<NotificationSurface> route(bool push) => push
            ? routed.route(pushFor('req-1'), alreadyClaimed: true)
            : routed.route(alert());
        final first = route(pushFirst);
        await route(!pushFirst);
        playing.complete();
        check(await first).equals(NotificationSurface.silent);
        await pumpEventQueue();
        check(sound.plays).equals(1);
      }
    });

    test('a push that comes after the answer, while the alert is still on its '
        'way, is not shown', () async {
      final playing = Completer<void>();
      final shown = <String>[];
      final routed = NotificationRouter(
        readSettings: () => _settings.copyWith(
          notificationSound: true,
          notificationSoundAlways: true,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        localNotifications: _Delivery([]),
        sound: _Sound(playing.future),
        showInAppBanner: (n) => shown.add(n.dedupKey),
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final routing = routed.route(alert());
      await routed.withdrawWaiting(alert().dedupKey);
      routed.waitingSettled('hermes:conn-1', 'hermes:session-9');
      await routed.route(pushFor('req-1'), alreadyClaimed: true);
      playing.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      await pumpEventQueue();
      check(shown).isEmpty();

      // The next question there is held back and shown as any.
      await routed.route(pushFor('req-2'), alreadyClaimed: true);
      check(shown).deepEquals([pushFor('req-2').dedupKey]);
    });

    test('with banners and system notifications off, a sound that ends in the '
        'background is the only one', () async {
      final playing = Completer<void>();
      final sound = _Sound(playing.future);
      var foreground = true;
      final routed = NotificationRouter(
        readSettings: () => _settings.copyWith(
          notificationInAppBanner: false,
          notificationSystem: false,
          notificationSound: true,
          notificationSoundAlways: true,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => foreground,
        localNotifications: _Delivery([]),
        sound: sound,
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final routing = routed.route(alert());
      await routed.route(pushFor('req-1'), alreadyClaimed: true);
      foreground = false;
      playing.complete();
      await routing;
      foreground = true;
      routed.appInFront();
      await pumpEventQueue();
      check(sound.plays).equals(1);
    });

    // The platform is asked whether it shows messages before a post; what is
    // over by then is not posted. A native page covers the app's, so that the
    // app in front posts too.
    for (final (over, pushed) in [
      ('is signed out of', false),
      ('is answered', false),
      ('is answered', true),
      ('is on screen', false),
    ]) {
      test('${pushed ? 'a push' : 'an alert'} whose chat $over while the '
          'platform gets ready is not posted', () async {
        final effects = <String>[];
        final getting = Completer<void>();
        final delivery = _Delivery(effects)..readyHeld = getting.future;
        var view = const ActiveView();
        final routed = NotificationRouter(
          readSettings: () => _settings,
          readActiveView: () => view,
          isAppForeground: () => true,
          bannerSeen: () => false,
          localNotifications: delivery,
          sound: _Sound(),
          showInAppBanner: (_) {},
          onChannelUnread: (_) {},
          scopeNotificationsEnabled: (_) => true,
        );
        final routing = pushed
            ? routed.route(pushFor('req-1'), alreadyClaimed: true)
            : routed.route(alert());
        await pumpEventQueue();
        switch (over) {
          case 'is signed out of':
            routed.signedOut('hermes:conn-1');
          case 'is answered':
            await routed.withdrawWaiting(alert().dedupKey);
            routed.waitingSettled('hermes:conn-1', 'hermes:session-9');
          case _:
            view = const ActiveView(
              hermesConnectionId: 'conn-1',
              hermesSessionId: 'session-9',
            );
        }
        getting.complete();
        check(await routing).equals(NotificationSurface.suppressed);
        check(effects).isEmpty();
      });
    }

    test('an alert held back by a push that showed is not shown when the '
        'app comes back later', () async {
      final playing = Completer<void>();
      final shown = <String>[];
      final routed = NotificationRouter(
        readSettings: () => _settings.copyWith(
          notificationSound: true,
          notificationSoundAlways: true,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        localNotifications: _Delivery([]),
        sound: _Sound(playing.future),
        showInAppBanner: (n) => shown.add(n.dedupKey),
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final push = pushFor('req-1');
      final routing = routed.route(push, alreadyClaimed: true);
      await routed.route(alert());
      playing.complete();
      await routing;
      routed.appInFront();
      await pumpEventQueue();
      check(shown).deepEquals([push.dedupKey]);
    });

    // Another prompt in the chat may have no push of its own.
    test('a push holds back only the alert of a prompt already open, and '
        'only until a prompt in the chat settles', () async {
      var now = DateTime(2026, 12, 17, 9);
      final foreground = NotificationRouter(
        readSettings: () => _settings,
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        localNotifications: _Delivery([]),
        sound: _Sound(),
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
        now: () => now,
      );
      AppNotification alertFor(String opening) =>
          appNotificationForWaitingPrompt(_session, opening);
      check(await foreground.route(pushFor('req-1'), alreadyClaimed: true))
          .equals(NotificationSurface.banner);
      // A prompt that opened a second after that push alerts ten after.
      now = now.add(const Duration(seconds: 11));
      final later = alertFor('later');
      check(await foreground.route(later)).equals(NotificationSurface.banner);
      await foreground.withdrawWaiting(later.dedupKey);

      check(await foreground.route(pushFor('req-2'), alreadyClaimed: true))
          .equals(NotificationSurface.banner);
      // One already open when the push showed is held back...
      now = now.add(const Duration(seconds: 5));
      check(await foreground.route(alertFor('open')))
          .equals(NotificationSurface.suppressed);
      // ...until a prompt in the chat is answered.
      foreground.waitingSettled('hermes:conn-1', 'hermes:session-9');
      check(await foreground.route(alertFor('still-open')))
          .equals(NotificationSurface.banner);
    });

    // A prompt answered while its notification is still being shown leaves
    // no hold behind it.
    test('a prompt that settles while its notification shows holds back '
        'nothing after', () async {
      final posting = Completer<void>();
      final playing = Completer<void>();
      var sound = false;
      final delivery = _Delivery([])..showHeld = posting.future;
      final covered = NotificationRouter(
        readSettings: () => _settings.copyWith(
          notificationSound: sound,
          notificationSoundAlways: sound,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        // A native page covers Flutter's: the alert posts as a notification.
        bannerSeen: () => false,
        localNotifications: delivery,
        sound: _Sound(playing.future),
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      final posted = covered.route(alert());
      await pumpEventQueue();
      await covered.withdrawWaiting(alert().dedupKey);
      covered.waitingSettled('hermes:conn-1', 'hermes:session-9');
      posting.complete();
      check(await posted).equals(NotificationSurface.system);
      check(await covered.route(pushFor('req-1'), alreadyClaimed: true))
          .equals(NotificationSurface.system);

      // A push still on its sound as the chat's prompt settles.
      sound = true;
      final routing = covered.route(pushFor('req-2'), alreadyClaimed: true);
      await pumpEventQueue();
      covered.waitingSettled('hermes:conn-1', 'hermes:session-9');
      playing.complete();
      check(await routing).equals(NotificationSurface.suppressed);
      sound = false;
      check(
        await covered.route(appNotificationForWaitingPrompt(_session, 'next')),
      ).equals(NotificationSurface.system);
    });

    // Only an alert that really posted stands in for the chat's push.
    test('an alert whose post failed holds back no push', () async {
      final delivery = _Delivery([])..failingShows = 1;
      final covered = NotificationRouter(
        readSettings: () => _settings,
        readActiveView: () => const ActiveView(),
        isAppForeground: () => true,
        bannerSeen: () => false,
        localNotifications: delivery,
        sound: _Sound(),
        showInAppBanner: (_) {},
        onChannelUnread: (_) {},
        scopeNotificationsEnabled: (_) => true,
      );
      await covered.route(alert());
      check(await covered.route(pushFor('req-1'), alreadyClaimed: true))
          .equals(NotificationSurface.system);
      check(delivery.effects).length.equals(1);
    });

    test('shows nothing with Waiting for You off', () async {
      final off = router(
        settings: _settings.copyWith(notificationWaitingEnabled: false),
      );
      check(await off.route(alert())).equals(NotificationSurface.suppressed);
      check(effects).isEmpty();
    });

    test('in the background posts a notification that its prompt\'s answer '
        'takes back by the id and tag it posted under, and one taken back on '
        'its way never posts', () async {
      final background = router(foreground: false);
      final first = alert();
      check(await background.route(first)).equals(NotificationSurface.system);
      await background.withdrawWaiting(first.dedupKey);
      final taken = ['post:1', 'cancel:1:${first.dedupKey}'];
      check(effects).deepEquals(taken);

      final second = appNotificationForWaitingPrompt(_session, '2');
      await background.withdrawWaiting(second.dedupKey);
      check(await background.route(second))
          .equals(NotificationSurface.suppressed);
      check(effects).deepEquals(taken);
    });
  });

  test('a notification whose take-back failed is taken back with the next '
      'one', () async {
    final effects = <String>[];
    final delivery = _Delivery(effects);
    final background = NotificationRouter(
      readSettings: () => _settings,
      readActiveView: () => const ActiveView(),
      isAppForeground: () => false,
      localNotifications: delivery,
      sound: _Sound(),
      showInAppBanner: (_) {},
      onChannelUnread: (_) {},
      scopeNotificationsEnabled: (_) => true,
    );
    final first = appNotificationForWaitingPrompt(_session, '1');
    final second = appNotificationForWaitingPrompt(_session, '2');
    await background.route(first);
    await background.route(second);
    delivery.failingCancels = 1;
    await background.withdrawWaiting(first.dedupKey);
    check(effects).deepEquals(['post:1', 'post:2']);
    await background.withdrawWaiting(second.dedupKey);
    check(effects).deepEquals([
      'post:1',
      'post:2',
      'cancel:2:${second.dedupKey}',
      'cancel:1:${first.dedupKey}',
    ]);
  });

  group('the Open WebUI prompts', () {
    late ProviderContainer container;
    late List<WaitingPromptChange> changes;

    setUp(() {
      container = ProviderContainer(
        overrides: [
          settledActiveAccountIdProvider.overrideWith(_Account.new),
          openWebUiWaitingFormsProvider.overrideWith(_NoForms.new),
          openWebUiLivePromptProvider.overrideWith(_NoLivePrompt.new),
          conversationsProvider.overrideWith(_Chats.new),
        ],
      );
      addTearDown(container.dispose);
      // One already waiting as the account comes into use.
      container
          .read(pendingApprovalChatIdsProvider.notifier)
          .set('chat-old', pending: true);
      changes = [];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      container.listen(openWebUiWaitingPromptsProvider, (_, _) {});
    });

    test('a chat that comes to wait opens a prompt, and leaving settles it; '
        'one that waited already is not announced', () async {
      await container.read(conversationsProvider.future);
      final pending = container.read(pendingApprovalChatIdsProvider.notifier);
      pending.set('chat-1', pending: true);
      final opened = changes.single as WaitingPromptOpened;
      check(opened.scope).equals(const NotificationScope.openWebUi('acct-a'));
      check(opened.chatId).equals('chat-1');
      check(opened.group).equals('chat:chat-1');
      check(opened.title).equals('Tide tables');

      pending.set('chat-1', pending: false);
      check(changes.last)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(opened.key);

      // A later wait in the same chat is a prompt of its own.
      pending.set('chat-1', pending: true);
      check((changes.last as WaitingPromptOpened).key)
          .not((it) => it.equals(opened.key));
    });

    test('a chat is named only by a chat of the account: one on this device '
        'alone with the same id lends it nothing', () async {
      await container.read(conversationsProvider.future);
      final pending = container.read(pendingApprovalChatIdsProvider.notifier);
      pending.set('chat-1', pending: true);
      pending.set('chat-4', pending: true);
      check([for (final c in changes.cast<WaitingPromptOpened>()) c.title])
          .deepEquals(['Tide tables', null]);
    });

    test('a chat listed while the list reloads (the last account\'s, still '
        'held) lends no title', () async {
      await container.read(conversationsProvider.future);
      container.invalidate(conversationsProvider);
      container
          .read(pendingApprovalChatIdsProvider.notifier)
          .set('chat-1', pending: true);
      check((changes.single as WaitingPromptOpened).title).isNull();
    });

    test('the first list the server gives is what already waited: a chat it '
        'names is not announced, and one that comes to wait after is', () {
      final pending = container.read(pendingApprovalChatIdsProvider.notifier);
      pending.setAll({'chat-old', 'chat-2'}, since: pending.mark());
      check(changes).isEmpty();

      pending.set('chat-1', pending: true);
      check((changes.single as WaitingPromptOpened).chatId).equals('chat-1');
      pending.setAll({'chat-1', 'chat-2', 'chat-3'}, since: pending.mark());
      check((changes.last as WaitingPromptOpened).chatId).equals('chat-3');
    });

    test('a list cleared for the same account (a new session or client) is '
        'followed by one taken as what already waited', () {
      final pending = container.read(pendingApprovalChatIdsProvider.notifier);
      pending.setAll({'chat-1'}, since: pending.mark());
      pending.setAll(const {});
      pending.setAll({'chat-1', 'chat-2'}, since: pending.mark());
      check(changes).isEmpty();
      pending.set('chat-3', pending: true);
      check((changes.single as WaitingPromptOpened).chatId).equals('chat-3');
    });

    // Raises and withdraws through the scheduler, under fake time.
    ({List<AppNotification> raised, List<String> withdrawn}) alerting() {
      final raised = <AppNotification>[];
      final withdrawn = <String>[];
      final alerts = WaitingAlerts(raise: raised.add, withdraw: withdrawn.add);
      final feeding = container
          .read(waitingPromptChangesProvider)
          .stream
          .listen(alerts.onChange);
      addTearDown(feeding.cancel);
      return (raised: raised, withdrawn: withdrawn);
    }

    test('a clear for the same account answers nothing: the alert raised '
        'before it stays while the next list still names its chat, and goes '
        'once a list does not', () {
      fakeAsync((async) {
        final (:raised, :withdrawn) = alerting();
        final pending = container.read(pendingApprovalChatIdsProvider.notifier);
        pending.setAll({'chat-old'}, since: pending.mark());
        pending.set('chat-1', pending: true);
        async.elapse(WaitingAlerts.defaultGrace);
        check(raised).length.equals(1);

        pending.setAll(const {});
        async.elapse(const Duration(minutes: 1));
        check(withdrawn).isEmpty();
        // A prompt opens before any list comes, and a second clear follows:
        // it answers nothing either.
        pending.set('chat-2', pending: true);
        async.elapse(WaitingAlerts.defaultGrace);
        check(raised).length.equals(2);
        // An event that changes nothing comes in between.
        pending.set('chat-gone', pending: false);
        pending.setAll(const {});
        async.elapse(const Duration(minutes: 1));
        check(withdrawn).isEmpty();
        pending.setAll({'chat-old', 'chat-1', 'chat-2'}, since: pending.mark());
        async.elapse(const Duration(minutes: 1));
        check(raised).length.equals(2);
        check(withdrawn).isEmpty();

        pending.setAll(const {});
        pending.setAll({'chat-old'}, since: pending.mark());
        check(
          withdrawn,
        ).unorderedEquals([for (final alert in raised) alert.dedupKey]);
      });
    });

    test('a prompt held across a clear ends when the server says again that '
        'it waits and then that it is answered', () {
      fakeAsync((async) {
        final (:raised, :withdrawn) = alerting();
        final pending = container.read(pendingApprovalChatIdsProvider.notifier);
        pending.setAll({'chat-old'}, since: pending.mark());
        pending.set('chat-1', pending: true);
        async.elapse(WaitingAlerts.defaultGrace);
        pending.setAll(const {});
        check(withdrawn).isEmpty();

        pending.set('chat-1', pending: true);
        check(withdrawn).isEmpty();
        pending.set('chat-1', pending: false);
        check(withdrawn).deepEquals([raised.single.dedupKey]);
      });
    });

    // Open WebUI 0.13's `chat:active` with `pending_approval: false` after a
    // clear: the list already left the chat out, so only the event says.
    test('a prompt held across a clear ends when the server says only that '
        'it is answered', () {
      fakeAsync((async) {
        final (:raised, :withdrawn) = alerting();
        final pending = container.read(pendingApprovalChatIdsProvider.notifier);
        pending.setAll({'chat-old'}, since: pending.mark());
        pending.set('chat-1', pending: true);
        async.elapse(WaitingAlerts.defaultGrace);
        pending.setAll(const {});
        check(withdrawn).isEmpty();

        pending.set('chat-1', pending: false);
        check(withdrawn).deepEquals([raised.single.dedupKey]);
      });
    });

    for (final clearedFirst in [true, false]) {
      test('the account switched to takes its own first list as what already '
          'waited, the old list cleared ${clearedFirst ? 'before' : 'after'} '
          'the switch', () {
        final pending = container.read(pendingApprovalChatIdsProvider.notifier);
        pending.setAll({'chat-old'}, since: pending.mark());
        pending.set('chat-a1', pending: true);
        final old = changes.single as WaitingPromptOpened;
        if (clearedFirst) pending.setAll(const {});
        (container.read(settledActiveAccountIdProvider.notifier) as _Account)
            .use('acct-b');
        if (!clearedFirst) pending.setAll(const {});
        // The last account's prompt is taken back.
        check(changes.whereType<WaitingPromptSettled>().map((it) => it.key))
            .deepEquals([old.key]);
        changes.clear();

        pending.setAll({'chat-b1', 'chat-b2'}, since: pending.mark());
        check(changes).isEmpty();
        pending.set('chat-b3', pending: true);
        final opened = changes.single as WaitingPromptOpened;
        check(opened.chatId).equals('chat-b3');
        check(opened.scope).equals(const NotificationScope.openWebUi('acct-b'));
      });
    }
  });

  group('the LibreChat prompts', () {
    late ProviderContainer container;
    late List<WaitingPromptChange> changes;

    setUp(() {
      container = ProviderContainer(
        overrides: [
          activeLibreChatAccountProvider.overrideWith(
            (ref) => ref.watch(_libreChatAccount),
          ),
          conversationsProvider.overrideWith(_LibreChatChats.new),
        ],
      );
      addTearDown(container.dispose);
      changes = [];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      container.listen(libreChatWaitingPromptsProvider, (_, _) {});
    });

    // The chats replies this session runs are paused in, as its runs list
    // them: each with the account it writes for.
    void paused(Set<String> chats, {String accountId = 'lc-a'}) => container
        .read(libreChatAwaitingApprovalProvider.notifier)
        .publish([
          for (final id in chats) (accountId: accountId, conversationId: id),
        ]);

    test('a reply that pauses on an approval or a question opens a prompt in '
        'its chat, and carrying on settles it', () async {
      await container.read(conversationsProvider.future);
      paused({'lc-chat-1'});
      final opened = changes.single as WaitingPromptOpened;
      check(opened.scope).equals(const NotificationScope.libreChat('lc-a'));
      check(opened.chatId).equals('lc-chat-1');
      check(opened.group).equals('chat:lc-chat-1');
      // The LibreChat chat's title, not an Open WebUI chat's with its id.
      check(opened.title).equals('Bread starter');

      paused({});
      check(changes.last)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(opened.key);

      // The next pause in the same chat is a prompt of its own.
      paused({'lc-chat-1'});
      check((changes.last as WaitingPromptOpened).key)
          .not((it) => it.equals(opened.key));
    });

    test('a pause of another account opens nothing, and the account in use '
        'changing settles what waited', () async {
      paused({'lc-chat-2'}, accountId: 'lc-b');
      check(changes).isEmpty();

      paused({'lc-chat-1'});
      final opened = changes.single as WaitingPromptOpened;
      container.read(_libreChatAccount.notifier).use(_libreChatB);
      await container.pump();
      check(changes.last)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(opened.key);
    });
  });

  group('the Hermes prompts', () {
    late List<WaitingPromptChange> changes;
    late HermesPromptWatch watch;
    late ProviderContainer container;
    late List<bool> waits;

    setUp(() {
      container = ProviderContainer();
      addTearDown(container.dispose);
      waits = [];
      changes = [];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      watch = HermesPromptWatch(
        container,
        connectionId: 'conn-1',
        waits: (waiting) {
          if (waits.lastOrNull != waiting) waits.add(waiting);
        },
        chat: (_) => (
          scope: const NotificationScope.hermes('conn-1'),
          chatId: 'session-9',
          group: 'hermes:session-9',
          title: 'Garden irrigation',
        ),
      );
    });

    ChatMessage answer(Map<String, dynamic> metadata) => ChatMessage(
      id: 'answer-1',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026),
      metadata: metadata,
    );

    test('a pending approval opens a prompt in its session, still open while '
        'its answer is sent: a send that fails alerts after the grace, and '
        'one Hermes takes settles it', () {
      fakeAsync((async) {
        final raised = <AppNotification>[];
        final withdrawn = <String>[];
        final alerts = WaitingAlerts(
          raise: raised.add,
          withdraw: withdrawn.add,
        );
        final feeding = container
            .read(waitingPromptChangesProvider)
            .stream
            .listen(alerts.onChange);
        addTearDown(feeding.cancel);
        void approval(String state) => watch.observe(
          answer({
            kHermesApprovalMeta: {'state': state, 'approvalId': 'approval-7'},
          }),
        );

        approval('pending');
        final opened = changes.single as WaitingPromptOpened;
        check(opened.scope).equals(const NotificationScope.hermes('conn-1'));
        check(opened.chatId).equals('session-9');
        check(opened.group).equals('hermes:session-9');
        check(opened.title).equals('Garden irrigation');

        async.elapse(const Duration(seconds: 3));
        approval('resolving');
        approval('pending');
        async.elapse(const Duration(seconds: 7));
        check(raised).length.equals(1);

        approval('resolving');
        approval('approved');
        check(changes.last)
            .isA<WaitingPromptSettled>()
            .has((it) => it.key, 'key')
            .equals(opened.key);
        check(withdrawn).deepEquals([raised.single.dedupKey]);
        check(waits).deepEquals([true, false]);
      });
    });

    test('a second approval of the same run, known only by the run, alerts '
        'as its own prompt', () {
      fakeAsync((async) {
        final raised = <AppNotification>[];
        final alerts = WaitingAlerts(raise: raised.add, withdraw: (_) {});
        final feeding = container
            .read(waitingPromptChangesProvider)
            .stream
            .listen(alerts.onChange);
        addTearDown(feeding.cancel);
        void approval(String state) => watch.observe(
          answer({
            kHermesApprovalMeta: {'state': state, 'approvalId': 'run-3'},
          }),
        );

        approval('pending');
        async.elapse(WaitingAlerts.defaultGrace);
        approval('approved');
        approval('pending');
        async.elapse(WaitingAlerts.defaultGrace);
        check(raised).length.equals(2);
        check(raised.map((it) => it.dedupKey).toSet()).length.equals(2);
      });
    });

    test('a pending question opens a prompt that the turn\'s end settles, and '
        'nothing opens after', () {
      final question = answer({
        kHermesDecisionMeta: {'state': 'pending', 'requestId': 'question-2'},
      });
      watch.observe(question);
      watch.end();
      check(changes).length.equals(2);
      check(changes.last).isA<WaitingPromptSettled>();
      watch.observe(question);
      check(changes).length.equals(2);
    });

    test('a turn whose chat no alert can name says that it waits, and opens '
        'no prompt', () {
      final said = <bool>[];
      final watch = HermesPromptWatch(
        container,
        connectionId: 'conn-1',
        waits: said.add,
        chat: (_) => null,
      );
      void approval(String state) => watch.observe(
        answer({
          kHermesApprovalMeta: {'state': state, 'approvalId': 'approval-7'},
        }),
      );
      approval('pending');
      approval('approved');
      watch
        ..observe(
          answer({
            kHermesDecisionMeta: {
              'state': 'pending',
              'requestId': 'question-2',
            },
          }),
        )
        ..settle('question-2')
        ..end();
      check(said).deepEquals([true, false, true, false, false]);
      check(changes).isEmpty();
    });
  });
}

final class _Delivery implements NotificationDeliveryPort {
  _Delivery(this.effects);

  final List<String> effects;
  var _id = 0;

  /// How many cancels fail from now on.
  var failingCancels = 0;

  /// While set, a notification is posted only once it completes.
  Future<void>? showHeld;

  /// How many posts fail from now on (the platform refused them).
  var failingShows = 0;

  @override
  int nextNotificationId() => ++_id;

  /// Whether the platform shows none of the app's messages.
  var blocked = false;

  /// While set, the platform is ready to post only once it completes.
  Future<void>? readyHeld;

  @override
  Future<bool> ready() async {
    await readyHeld;
    return !blocked;
  }

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async {
    await showHeld;
    if (failingShows > 0) {
      failingShows--;
      return false;
    }
    effects.add('post:$id');
    return true;
  }

  @override
  Future<void> cancel(int id, {required String tag}) async {
    if (failingCancels > 0) {
      failingCancels--;
      throw StateError('not taken back');
    }
    effects.add('cancel:$id:$tag');
  }
}

final class _Sound implements NotificationSoundPort {
  _Sound([this.playing]);

  Future<void>? playing;

  int plays = 0;

  @override
  Future<void> play() async {
    plays++;
    await playing;
  }
}

final class _Account extends SettledActiveAccountId {
  @override
  String? build() => 'acct-a';

  void use(String id) => state = id;
}

final class _NoForms extends OpenWebUiWaitingForms {
  @override
  Map<String, DateTime> build() => const {};
}

final class _NoLivePrompt extends OpenWebUiLivePromptNotifier {
  @override
  OpenWebUiLivePromptState? build() => null;
}

final class _Chats extends Conversations {
  @override
  Future<List<Conversation>> build() async => [
    // A chat on this device only, sharing the id of a chat of the account.
    for (final id in ['chat-1', 'chat-4'])
      Conversation(
        id: id,
        title: 'Seed order',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: {
          kChatStorageKindMetadataKey: ChatStorageKind.directLocal.name,
        },
      ),
    Conversation(
      id: 'chat-1',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
  ];
}

const _libreChatServer = LibreChatServer(baseUrl: 'https://chat.example.test');
const _libreChatA = LibreChatAccount(
  id: 'lc-a',
  server: _libreChatServer,
  userId: 'user-a',
);
const _libreChatB = LibreChatAccount(
  id: 'lc-b',
  server: _libreChatServer,
  userId: 'user-b',
);

final _libreChatAccount =
    NotifierProvider<_LibreChatAccountInUse, LibreChatAccount?>(
      _LibreChatAccountInUse.new,
    );

final class _LibreChatAccountInUse extends Notifier<LibreChatAccount?> {
  @override
  LibreChatAccount? build() => _libreChatA;

  void use(LibreChatAccount account) => state = account;
}

final class _LibreChatChats extends Conversations {
  @override
  Future<List<Conversation>> build() async => [
    // An Open WebUI chat sharing the id of the LibreChat one.
    Conversation(
      id: 'lc-chat-1',
      title: 'Tide tables',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
    Conversation(
      id: 'lc-chat-1',
      title: 'Bread starter',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: {kChatStorageKindMetadataKey: ChatStorageKind.libreChat.name},
    ),
  ];
}
