import 'dart:async';
import 'dart:collection';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';

export 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show NotificationSurface;

abstract interface class NotificationDeliveryPort {
  int nextNotificationId();

  /// Gets ready to post, and answers whether the platform shows this app's
  /// messages. [show] then posts before anything else can run: a [cancel]
  /// asked for later can't overtake it.
  Future<bool> ready();

  /// Posts [notification] under [id], and answers whether the platform took
  /// it.
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  });

  /// Removes the notification [show] posted under [id] for [tag], its
  /// dedup key: Android tells a posted notification by both.
  Future<void> cancel(int id, {required String tag});
}

abstract interface class NotificationSoundPort {
  Future<void> play();
}

/// Claims [dedupKey] before a system notification for it is posted, and says
/// whether this app may post it. [localNotificationId] is the id the posted
/// notification will have, so a source that loses the race can remove it.
/// The router claims again with the same id right after posting: a push that
/// took the key over in between had nothing to remove yet, so the platform
/// removes this copy then.
///
/// Push wires this to the native ledger it shares with the notification
/// service extension, so a socket notification and a push for the same event
/// never both show.
typedef NotificationClaim = Future<bool> Function(
  String dedupKey,
  String? localNotificationId,
);

Future<bool> _alwaysClaim(String dedupKey, String? localNotificationId) =>
    Future<bool>.value(true);

/// Whether notifications for one scope (`owui:<accountId>`,
/// `hermes:<connectionId>`, `direct`) are switched on.
typedef ScopeNotificationsEnabled = bool Function(String scope);

/// Whether a push will report the same event as [notification]: push is on
/// for its scope (a test push decrypted here) and, for a Hermes reply, the
/// plugin pushes that session's turns.
typedef PushCovers = bool Function(AppNotification notification);

bool _noPush(AppNotification notification) => false;

bool _bannerAlwaysSeen() => true;

bool _bannerNeverWaits() => false;

Object? _oneAccount() => null;

/// The single decision point for whether and how to surface a classified
/// [AppNotification]. UI-free and dependency-injected so every gating branch is
/// unit-testable. The widget/provider layer supplies the collaborators.
class NotificationRouter {
  NotificationRouter({
    required AppSettings Function() readSettings,
    required ActiveView Function() readActiveView,
    required bool Function() isAppForeground,
    bool Function() bannerSeen = _bannerAlwaysSeen,
    bool Function() bannerWaits = _bannerNeverWaits,
    Object? Function() inUse = _oneAccount,
    required NotificationDeliveryPort localNotifications,
    required NotificationSoundPort sound,
    required void Function(AppNotification) showInAppBanner,
    required void Function(AppNotification) onChannelUnread,
    NotificationClaim claim = _alwaysClaim,
    ScopeNotificationsEnabled? scopeNotificationsEnabled,
    PushCovers pushCovers = _noPush,
    DateTime Function() now = DateTime.now,
    int dedupCapacity = 200,
  }) : _readSettings = readSettings,
       _scopeNotificationsEnabled = scopeNotificationsEnabled,
       _pushCovers = pushCovers,
       _readActiveView = readActiveView,
       _isAppForeground = isAppForeground,
       _bannerSeen = bannerSeen,
       _bannerWaits = bannerWaits,
       _inUse = inUse,
       _localNotifications = localNotifications,
       _sound = sound,
       _showInAppBanner = showInAppBanner,
       _onChannelUnread = onChannelUnread,
       _claim = claim,
       _now = now,
       _dedupCapacity = dedupCapacity;

  /// How long a Hermes reply suppresses another for the same session.
  ///
  /// The app can't know the server's turn id for a reply it watched finish, so
  /// its key never matches the push for the same turn; the session does
  /// (docs/push/PROTOCOL.md §2).
  static const Duration hermesGroupWindow = Duration(seconds: 120);

  /// How long a waiting push shown in the foreground holds back the app's
  /// own alert for a prompt in the same chat: both come about ten seconds
  /// after the prompt opens.
  static const Duration waitingPushWindow = Duration(seconds: 60);

  /// How long a channel message counted as unread by one of its two
  /// notifications, a frame that named no message and left its alert to
  /// push, or its push, stands in for the other's count.
  static const Duration countedForPushWindow = Duration(minutes: 10);

  /// How many such messages one channel keeps at most, for each of the two.
  static const int countedForPushCap = 10;

  final AppSettings Function() _readSettings;
  final ActiveView Function() _readActiveView;
  final bool Function() _isAppForeground;

  /// Whether a banner drawn over the app's page would be seen: not while a
  /// native page covers it.
  final bool Function() _bannerSeen;

  /// Whether something lies over the app's page that the user closes again
  /// soon, a native sheet: a banner waits for that.
  final bool Function() _bannerWaits;

  /// The account and connection in use: a banner that waited says nothing
  /// once they are others.
  final Object? Function() _inUse;

  /// The banners that wait, oldest first, each with its [signOutMark] and what
  /// was [_inUse].
  final List<
    ({
      AppNotification notification,
      bool claimed,
      (int, int) before,
      Object? inUse,
    })
  >
  _bannersWaiting = [];
  final NotificationDeliveryPort _localNotifications;
  final NotificationSoundPort _sound;
  final void Function(AppNotification) _showInAppBanner;
  final void Function(AppNotification) _onChannelUnread;
  final NotificationClaim _claim;

  /// The notification's own switch: its Open WebUI account's, or the
  /// device-level one for Hermes, Direct and LibreChat. Without it, the
  /// active settings' switch stands for every scope.
  final ScopeNotificationsEnabled? _scopeNotificationsEnabled;
  final PushCovers _pushCovers;
  final DateTime Function() _now;
  final int _dedupCapacity;

  /// Bounded LRU of recently surfaced dedup keys. Lives for the router's
  /// lifetime (a keepAlive provider), so it survives socket re-bind and the
  /// buffered-event replay that re-delivers a terminal frame on re-registration.
  final LinkedHashSet<String> _seen = LinkedHashSet<String>();

  /// When a Hermes reply last surfaced, by `<scope>|<group>`.
  final Map<String, DateTime> _hermesGroups = <String, DateTime>{};

  /// Channel messages counted as unread from a frame that named no message
  /// and left its alert to push. Its key never matches its push's, so that
  /// push, if it reaches the router in the foreground, takes the message
  /// from here instead of counting it again.
  late final _CountedMessages _countedByFrame = _CountedMessages(_now);

  /// Channel messages counted as unread from a push in the foreground, for
  /// the same message's frame to take if it names no message and comes
  /// later, by then perhaps with the app in the background.
  late final _CountedMessages _countedByPush = _CountedMessages(_now);

  /// The system notification each waiting prompt's alert posted, by dedup
  /// key, and the alerts taken back before they were posted.
  final Map<String, int> _waitingPosted = <String, int>{};
  final Set<String> _waitingWithdrawn = <String>{};

  /// Posted waiting alerts to take back: each stays until the platform has
  /// taken it, and one that failed is tried again with the next.
  final Set<String> _waitingToCancel = <String>{};

  /// A chat's push and the app's own alert for one waiting prompt have keys
  /// of their own, so in the foreground whichever comes second shows
  /// nothing. By `<scope>|<group>`: when a waiting push last showed, and the
  /// app's alert showing for a prompt not yet answered; and those of each
  /// still routing (waiting on the sound or the claim), which hold the other
  /// back until they show or don't.
  ///
  /// Only that way round: one of the app's alerts never holds back the
  /// next, whose push may not come. A push holds back only the alert of a
  /// prompt already open when it showed (an alert comes
  /// [kWaitingAlertGrace] after its prompt opened), and only until a
  /// prompt in the chat settles ([waitingSettled]).
  final Map<String, DateTime> _waitingPushShown = <String, DateTime>{};
  final Map<String, String> _waitingAlertShown = <String, String>{};
  final Map<String, int> _waitingPushRouting = <String, int>{};
  final Map<String, int> _waitingAlertRouting = <String, int>{};

  /// Those held back by one still routing, by `<scope>|<group>`. They go
  /// again whenever a banner would be seen ([appInFront]), and leave only
  /// once one of them or the other was seen or heard, their prompt settles,
  /// or their scope is signed out of.
  final Map<String, List<({AppNotification notification, bool claimed})>>
  _waitingHeld = {};

  /// Prompts settled so far in each chat: one that settles while a waiting
  /// notification there routes (or is being shown) leaves that one no hold.
  final Map<String, int> _waitingSettles = <String, int>{};

  /// Chats whose prompt settled while the app's alert for it still routes. A
  /// push that comes now is most likely for that prompt, and isn't held.
  final Set<String> _waitingSettledRouting = <String>{};

  bool _waitingShownByOther(AppNotification notification, bool pushed) {
    final group = _waitingGroupKey(notification);
    if (group == null) return false;
    if (pushed) {
      return _waitingAlertShown.containsKey(group) ||
          _waitingAlertRouting.containsKey(group);
    }
    if (_waitingPushRouting.containsKey(group)) return true;
    final shownAt = _waitingPushShown[group];
    if (shownAt == null) return false;
    final now = _now();
    final openedAt = now.subtract(kWaitingAlertGrace);
    return now.difference(shownAt) < waitingPushWindow &&
        !shownAt.isBefore(openedAt);
  }

  void _routingWaiting(String group, bool pushed, int by) {
    final routing = pushed ? _waitingPushRouting : _waitingAlertRouting;
    final count = (routing[group] ?? 0) + by;
    if (count > 0) {
      routing[group] = count;
    } else {
      routing.remove(group);
      if (!pushed) _waitingSettledRouting.remove(group);
    }
  }

  void _recordWaitingShown(
    String group,
    AppNotification notification,
    bool pushed,
  ) {
    if (pushed) {
      _waitingPushShown[group] = _now();
    } else {
      _waitingAlertShown[group] = notification.dedupKey;
    }
  }

  /// Holds [notification] back until the chat's other one, still routing,
  /// shows or doesn't. Held back by one that already showed, it is dropped.
  void _holdWaiting(AppNotification notification, bool pushed, bool claimed) {
    final group = _waitingGroupKey(notification)!;
    final other = pushed ? _waitingAlertRouting : _waitingPushRouting;
    if (!other.containsKey(group) ||
        (claimed && _waitingSettledRouting.contains(group))) {
      return;
    }
    (_waitingHeld[group] ??= []).add((
      notification: notification,
      claimed: claimed,
    ));
  }

  /// Routes what chat [group]'s last one to route held back, once a banner
  /// would be seen: with system notifications off it would be lost before.
  void _routeHeld(String group) {
    if (_waitingPushRouting.containsKey(group) ||
        _waitingAlertRouting.containsKey(group) ||
        !_isAppForeground() ||
        !_bannerSeen()) {
      return;
    }
    for (final held in _waitingHeld.remove(group) ?? const []) {
      _seen.remove(held.notification.dedupKey);
      unawaited(
        _route(
          held.notification,
          alreadyClaimed: held.claimed,
          alert: true,
          again: true,
        ).then<void>(
          (_) {},
          onError: (Object error) => DebugLogger.warning(
            'held-waiting-alert-failed',
            scope: 'notifications/router',
            data: <String, Object?>{'errorType': error.runtimeType.toString()},
          ),
        ),
      );
    }
  }

  /// The app may have come to the front, or its page into view: what was held
  /// back and had nowhere to show goes if so.
  void appInFront() {
    _waitingHeld.keys.toList().forEach(_routeHeld);
    _showWaitingBanner();
  }

  /// Shows the newest banner that waited and still means something. One takes
  /// the other's place, so the older ones would not be seen.
  void _showWaitingBanner() {
    if (_bannersWaiting.isEmpty ||
        !_isAppForeground() ||
        !_bannerSeen() ||
        _bannerWaits()) {
      return;
    }
    final settings = _readSettings();
    final view = _readActiveView();
    final inUse = _inUse();
    bool stillMeant(AppNotification notification) =>
        settings.notificationInAppBanner &&
        notificationAlertsEnabled(
          settings,
          notification.kind,
          scopeEnabled: _scopeNotificationsEnabled?.call(notification.scope),
          scope: notification.scope,
        ) &&
        !view.isViewing(notification);
    final newest = _bannersWaiting.reversed
        .where(
          (waiting) =>
              waiting.inUse == inUse &&
              signOutMark(waiting.notification.scope) == waiting.before &&
              stillMeant(waiting.notification),
        )
        .firstOrNull;
    _bannersWaiting.clear();
    if (newest != null) _showInAppBanner(newest.notification);
  }

  void _dropHeld(
    bool Function(String group, AppNotification notification, bool claimed) drop,
  ) => _waitingHeld.removeWhere((group, all) {
    all.removeWhere((held) => drop(group, held.notification, held.claimed));
    return all.isEmpty;
  });

  /// A waiting prompt in chat [group] of [scope] settled: a push shown for
  /// the chat no longer holds back the app's alert for another prompt, and
  /// one held back was most likely for this prompt.
  void waitingSettled(String scope, String group) {
    final key = '$scope|$group';
    _waitingPushShown.remove(key);
    if (_waitingAlertRouting.containsKey(key)) _waitingSettledRouting.add(key);
    _dropHeld((group, _, claimed) => group == key && claimed);
    _bannersWaiting.removeWhere(
      (waiting) =>
          waiting.claimed && _waitingGroupKey(waiting.notification) == key,
    );
    _waitingSettles.update(key, (count) => count + 1, ifAbsent: () => 1);
  }

  static String? _waitingGroupKey(AppNotification notification) =>
      notification.kind == NotificationKind.chatWaiting &&
          notification.group != null
      ? '${notification.scope}|${notification.group}'
      : null;

  /// Takes back the alert [dedupKey] raised for a prompt that is answered:
  /// its system notification, or the one still on its way. A banner on
  /// screen is left to go by itself. A reply's notification in the same chat
  /// stays.
  Future<void> withdrawWaiting(String dedupKey) async {
    _waitingAlertShown.removeWhere((_, shown) => shown == dedupKey);
    _dropHeld((_, notification, _) => notification.dedupKey == dedupKey);
    _bannersWaiting.removeWhere(
      (waiting) => waiting.notification.dedupKey == dedupKey,
    );
    if (_waitingPosted.containsKey(dedupKey)) {
      _waitingToCancel.add(dedupKey);
    } else {
      _waitingWithdrawn.add(dedupKey);
      // One shown as a banner, or not at all, never posts.
      if (_waitingWithdrawn.length > 200) {
        _waitingWithdrawn.remove(_waitingWithdrawn.first);
      }
    }
    for (final key in [
      dedupKey,
      ..._waitingToCancel.difference({dedupKey}),
    ]) {
      final id = _waitingPosted[key];
      if (id == null || !_waitingToCancel.contains(key)) continue;
      try {
        await _localNotifications.cancel(id, tag: key);
      } catch (error) {
        DebugLogger.warning(
          'waiting-alert-cancel-failed',
          scope: 'notifications/router',
          data: <String, Object?>{'errorType': error.runtimeType.toString()},
        );
        continue;
      }
      _waitingPosted.remove(key);
      _waitingToCancel.remove(key);
    }
  }

  /// Sign-outs so far, of everything and by scope.
  int _allSignOuts = 0;
  final Map<String, int> _scopeSignOuts = <String, int>{};

  /// Tells the router [scope] was signed out of, or everything when null. A
  /// notification for it still being routed (waiting on its sound or its
  /// claim) then shows nothing.
  void signedOut(String? scope) {
    _dropHeld((_, held, _) => scope == null || held.scope == scope);
    if (scope == null) {
      _allSignOuts++;
    } else {
      _scopeSignOuts.update(scope, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  /// The sign-outs of [scope] so far. What looks something up before it routes
  /// a notification takes this first, for [route].
  (int, int) signOutMark(String scope) =>
      (_allSignOuts, _scopeSignOuts[scope] ?? 0);

  /// Routes [notification] through the gating chain and dispatches it. Returns
  /// the surface taken, primarily for tests and diagnostics.
  ///
  /// [alreadyClaimed] is for a push the platform handed over in the
  /// foreground: the notification service extension claimed its key before
  /// the app saw it, so claiming again would always lose.
  ///
  /// [alert] is false for a message in a channel set to mentions only that
  /// does not mention the user: it still counts as unread, but plays no sound
  /// and shows no banner or system notification, as in Open WebUI.
  ///
  /// [signOuts] is the [signOutMark] from before [notification] was looked up;
  /// one signed out of since shows nothing.
  Future<NotificationSurface> route(
    AppNotification notification, {
    bool alreadyClaimed = false,
    bool alert = true,
    (int, int)? signOuts,
  }) => _route(
    notification,
    alreadyClaimed: alreadyClaimed,
    alert: alert,
    again: false,
    signOuts: signOuts,
  );

  /// [route]; [again] for one held back that goes now ([_routeHeld]).
  Future<NotificationSurface> _route(
    AppNotification notification, {
    required bool alreadyClaimed,
    required bool alert,
    required bool again,
    (int, int)? signOuts,
  }) async {
    final settings = _readSettings();
    final before = signOuts ?? signOutMark(notification.scope);
    bool signedOutSince() => signOutMark(notification.scope) != before;

    // 1. Master toggle: the switch of the account the notification belongs
    // to, not the active account's. Hermes and Direct follow the
    // device-level switch (see notificationsEnabledForScope).
    // 2. Per-kind toggle.
    // Both silence alerts only. As in Open WebUI, a channel message still
    // counts as unread: it goes on through the counting steps below and
    // stops before anything alerts.
    final alerts = notificationAlertsEnabled(
      settings,
      notification.kind,
      scopeEnabled: _scopeNotificationsEnabled?.call(notification.scope),
      scope: notification.scope,
    );
    if (!alerts && notification.kind != NotificationKind.channelMessage) {
      return NotificationSurface.suppressed;
    }

    final foreground = _isAppForeground();

    // 3. In the background a push that reports the same event is shown
    // without this router. A source whose key cannot match the push's (a
    // Hermes turn this app watched, a frame with no message id) would then
    // notify twice, so it leaves the system notification to the push -- only
    // when one is sure to come, though, or nothing would notify at all.
    // The push's own key differs from this source's, so recording this one
    // never holds the push back if it reaches the router in the foreground.
    // A push shown outside the app never reaches the loaded channel list, so
    // its unread count still goes up here, once per message even when the
    // frame is delivered again. If the app comes back before the push is
    // shown, the push reaches the router under its own key, and must not
    // count the message again (see _countedByFrame). Nor does the frame count
    // one whose push came first, in the foreground (see _countedByPush).
    if (!foreground &&
        !alreadyClaimed &&
        !notification.sharesPushDedupKey &&
        _pushCovers(notification)) {
      if (notification.kind == NotificationKind.channelMessage &&
          _markFresh(notification.dedupKey) &&
          !_countedByPush.take(notification)) {
        _onChannelUnread(notification);
        _countedByFrame.record(notification);
      }
      return NotificationSurface.suppressed;
    }

    // 4. De-duplication (also guards replayed terminal frames after re-bind),
    // and a Hermes reply already shown for the same session.
    final pushed = alreadyClaimed || notification.sharesPushDedupKey;
    if (!_markFresh(notification.dedupKey) ||
        _hermesGroupShownRecently(notification)) {
      return NotificationSurface.suppressed;
    }
    if (foreground && _waitingShownByOther(notification, pushed)) {
      _holdWaiting(notification, pushed, alreadyClaimed);
      return NotificationSurface.suppressed;
    }

    // A channel push may be for a message already counted when its frame
    // left the alert to push, and a frame that names no message for one its
    // push counted already. Taken whether or not it alerts below, so one
    // hidden because its channel is on screen does not stay for a later
    // message with the same preview.
    final alreadyCounted =
        notification.kind == NotificationKind.channelMessage &&
        (alreadyClaimed
            ? _countedByFrame.take(notification)
            : !notification.sharesPushDedupKey &&
                  _countedByPush.take(notification));

    // 5. Don't alert for content the user is actively looking at — but only in
    // the foreground. Backgrounded, the user can't see any view, so a
    // completion in the chat they just left (the "active" chat) must still
    // notify. Mirrors Open WebUI's `(notViewingChat) || isInBackground` gate.
    // The same chat id in another account or connection is not on screen.
    if (foreground && _readActiveView().isViewing(notification)) {
      return NotificationSurface.suppressed;
    }

    // A push counts its message below. Recorded before anything is awaited,
    // so the same message's frame, routed meanwhile with no message id, finds
    // it and does not count the message too.
    if (alreadyClaimed &&
        notification.kind == NotificationKind.channelMessage &&
        !alreadyCounted) {
      _countedByPush.record(notification);
    }

    // Only a Hermes reply that got this far holds back the next one for its
    // session: one hidden because its session was on screen was never seen
    // as an alert, so a later reply there must still notify.
    _recordHermesGroup(notification);

    // In the foreground a waiting prompt's push and the app's own alert hold
    // each other back while one routes, and once it shows.
    final waiting = foreground ? _waitingGroupKey(notification) : null;
    if (waiting != null) _routingWaiting(waiting, pushed, 1);
    final settles = _waitingSettles[waiting] ?? 0;
    bool holds() =>
        waiting != null && (_waitingSettles[waiting] ?? 0) == settles;
    // Signed out, answered or opened meanwhile. A push names no prompt: it was
    // most likely for the one that settled ([waitingSettled]); if not, the
    // app's own alert for the other still comes.
    bool isOver() =>
        signedOutSince() ||
        _waitingWithdrawn.remove(notification.dedupKey) ||
        (alreadyClaimed && waiting != null && !holds()) ||
        (_isAppForeground() && _readActiveView().isViewing(notification));
    var reached = false;
    void shown() {
      reached = true;
      if (!holds()) return;
      _recordWaitingShown(waiting!, notification, pushed);
      _waitingHeld.remove(waiting);
    }

    var keep = false;
    try {
      // 6. Side effects for everything that passed gating. A muted channel
      // still counts the message as unread.
      if (notification.kind == NotificationKind.channelMessage &&
          !alreadyCounted) {
        _onChannelUnread(notification);
        // A push for the same message may still come in the foreground, as
        // in step 3's background.
        if (!alreadyClaimed &&
            !notification.sharesPushDedupKey &&
            _pushCovers(notification)) {
          _countedByFrame.record(notification);
        }
      }
      if (!alert || !alerts) return NotificationSurface.suppressed;
      final sounds =
          settings.notificationSound && settings.notificationSoundAlways;
      // A waiting prompt answered meanwhile, while the sound played or before
      // this was routed, alerts nowhere.
      if (isOver()) return NotificationSurface.suppressed;
      if (sounds) {
        await _sound.play();
        if (isOver()) return NotificationSurface.suppressed;
      }

      // 7. Exactly one primary surface, chosen by lifecycle as it stands after
      // the sound. Unlike Open WebUI's web client (which can show an in-app
      // toast AND a browser Notification at once), a foregrounded mobile app
      // only needs the in-app banner; the OS notification is the background
      // affordance, and stands in for a banner nobody would see.
      final surface = notificationSurface(
        settings,
        foreground: _isAppForeground() && _bannerSeen(),
      );
      if (surface == NotificationSurface.banner) {
        if (_bannerWaits()) {
          _bannersWaiting.add((
            notification: notification,
            claimed: alreadyClaimed,
            before: before,
            inUse: _inUse(),
          ));
        } else {
          _showInAppBanner(notification);
        }
        shown();
      } else if (surface == NotificationSurface.system) {
        // Another source (a push) may already have shown this event.
        final id = _localNotifications.nextNotificationId();
        if (!alreadyClaimed && !await _claim(notification.dedupKey, '$id')) {
          return NotificationSurface.suppressed;
        }
        final ready = await _localNotifications.ready();
        // Nothing is awaited from here to the post, so what a sign-out or an
        // answer takes back is either not posted yet, or was posted before.
        if (isOver()) {
          return NotificationSurface.suppressed;
        }
        if (ready && notification.kind == NotificationKind.chatWaiting) {
          _waitingPosted[notification.dedupKey] = id;
        }
        final posted =
            ready &&
            await _localNotifications.show(
              notification,
              playSound: settings.notificationSound,
              id: id,
            );
        // One the platform refused stands in for nothing.
        if (posted) shown();
        if (!alreadyClaimed) await _claim(notification.dedupKey, '$id');
      } else if (sounds && !settings.notificationInAppBanner) {
        // With banners off, its sound is all the app gives.
        shown();
      }
      keep = again && !reached && holds();
      return surface;
    } finally {
      if (waiting != null) {
        _routingWaiting(waiting, pushed, -1);
        _routeHeld(waiting);
        // After that, or it would go again at once.
        if (keep) {
          (_waitingHeld[waiting] ??= []).add((
            notification: notification,
            claimed: alreadyClaimed,
          ));
        }
      }
    }
  }

  /// The key a Hermes reply's session window is kept under, `<scope>|<group>`;
  /// null for anything else.
  static String? _hermesGroupKey(AppNotification notification) {
    final group = notification.group;
    if (group == null ||
        NotificationScope.tryParse(notification.scope)
            is! HermesNotificationScope ||
        (notification.kind != NotificationKind.chatCompletion &&
            notification.kind != NotificationKind.replyFailed)) {
      return null;
    }
    return '${notification.scope}|$group';
  }

  /// Whether a Hermes reply for the same session surfaced within
  /// [hermesGroupWindow].
  bool _hermesGroupShownRecently(AppNotification notification) {
    final key = _hermesGroupKey(notification);
    if (key == null) return false;
    final now = _now();
    _hermesGroups.removeWhere(
      (_, shownAt) => now.difference(shownAt) >= hermesGroupWindow,
    );
    return _hermesGroups.containsKey(key);
  }

  /// Opens the session window of a Hermes reply that passed gating.
  void _recordHermesGroup(AppNotification notification) {
    final key = _hermesGroupKey(notification);
    if (key != null) _hermesGroups[key] = _now();
  }

  /// Returns true if [key] was not seen before (and records it). Evicts the
  /// oldest key once capacity is exceeded.
  bool _markFresh(String key) {
    if (_seen.contains(key)) return false;
    _seen.add(key);
    if (_seen.length > _dedupCapacity) {
      _seen.remove(_seen.first);
    }
    return true;
  }
}

/// Channel messages one notification source counted as unread, oldest
/// first, by `<scope>|<channelId>`: when each was counted, and its preview
/// ([_previewToMatch]). The other source's notification for the same message
/// takes it by its preview instead of counting the message again; another
/// message's takes nothing, so it still counts. A channel keeps the latest
/// [NotificationRouter.countedForPushCap], each for
/// [NotificationRouter.countedForPushWindow].
final class _CountedMessages {
  _CountedMessages(this._now);

  final DateTime Function() _now;
  final Map<String, Queue<({DateTime at, String preview})>> _byChannel = {};

  void record(AppNotification notification) {
    _dropExpired();
    final counted = _byChannel.putIfAbsent(_key(notification), Queue.new)
      ..addLast((at: _now(), preview: _previewToMatch(notification.body)));
    if (counted.length > NotificationRouter.countedForPushCap) {
      counted.removeFirst();
    }
  }

  /// Takes the oldest message of [notification]'s channel with its preview.
  bool take(AppNotification notification) {
    _dropExpired();
    final key = _key(notification);
    final counted = _byChannel[key];
    if (counted == null) return false;
    final preview = _previewToMatch(notification.body);
    for (final entry in counted) {
      if (entry.preview != preview) continue;
      counted.remove(entry);
      if (counted.isEmpty) _byChannel.remove(key);
      return true;
    }
    return false;
  }

  void _dropExpired() {
    final now = _now();
    _byChannel.removeWhere((_, counted) {
      counted.removeWhere(
        (entry) =>
            now.difference(entry.at) >= NotificationRouter.countedForPushWindow,
      );
      return counted.isEmpty;
    });
  }

  static String _key(AppNotification notification) =>
      '${notification.scope}|${notification.sourceId}';

  /// Open WebUI stores a channel mention as `<@U:id|Label>`.
  static final RegExp _mention = RegExp(
    r'<([@#])[A-Z]:([^|<>]+)(?:\|([^<>]+))?>',
  );

  /// A channel message's [body] as its push previews it, so a frame's and
  /// its push's compare equal. Both are cleaned and clipped the same way
  /// ([notificationPreviewText]), but the push's from text whose mentions
  /// already read `@Label` (`_MENTION` in the Conduit Push function), so
  /// mentions are rewritten the same way and both are cleaned once more. A push's
  /// table still has its pipes and rules, the frame's reads as words.
  static String _previewToMatch(String body) => notificationPreviewText(
    body.replaceAllMapped(_mention, (m) => '${m[1]}${m[3] ?? m[2]}'),
  ).replaceAll(_betweenWords, ' ').trim();

  static final RegExp _betweenWords = RegExp(r'[|,;:\s-]+');
}
