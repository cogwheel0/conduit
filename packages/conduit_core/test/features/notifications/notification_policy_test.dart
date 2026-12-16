import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:test/test.dart';

/// The gating chain every host shares: what one notification does, by the
/// settings and what the host says about the window.
void main() {
  const on = AppSettings(notificationsEnabled: true);

  NotificationDecision decide(
    AppSettings settings, {
    NotificationKind kind = NotificationKind.chatCompletion,
    bool foreground = false,
    bool viewing = false,
    bool alert = true,
    bool mention = false,
    bool direct = false,
  }) => decideNotification(
    settings: settings,
    kind: kind,
    foreground: foreground,
    viewing: viewing,
    alert: alert,
    mention: mention,
    direct: direct,
  );

  test('the master toggle and the kind toggles come first, and silence '
      'alerts only: a channel message still counts as unread', () {
    expect(decide(const AppSettings()), NotificationDecision.suppressed);
    expect(
      decide(on.copyWith(notificationChatEnabled: false)),
      NotificationDecision.suppressed,
    );
    const counted = NotificationDecision(
      surface: NotificationSurface.suppressed,
      countsUnread: true,
    );
    for (final off in [
      const AppSettings(),
      on.copyWith(notificationChannelEnabled: false),
    ]) {
      expect(decide(off, kind: NotificationKind.channelMessage), counted);
      expect(
        decide(off, kind: NotificationKind.channelMessage, foreground: true),
        counted,
      );
      // On screen in front, it is read as it arrives.
      expect(
        decide(
          off,
          kind: NotificationKind.channelMessage,
          foreground: true,
          viewing: true,
        ),
        NotificationDecision.suppressed,
      );
    }
  });

  test('a failed reply follows the chat toggle, a scheduled task its own, '
      'and a test push never shows', () async {
    expect(
      decide(
        on.copyWith(notificationChatEnabled: false),
        kind: NotificationKind.replyFailed,
      ),
      NotificationDecision.suppressed,
    );
    expect(
      decide(on, kind: NotificationKind.replyFailed).surface,
      NotificationSurface.system,
    );
    expect(
      decide(
        on.copyWith(notificationScheduledEnabled: false),
        kind: NotificationKind.scheduledTask,
      ),
      NotificationDecision.suppressed,
    );
    expect(
      decide(on, kind: NotificationKind.scheduledTask).surface,
      NotificationSurface.system,
    );
    expect(
      decide(on, kind: NotificationKind.pushTest),
      NotificationDecision.suppressed,
    );

    // An Open WebUI account's scheduled tasks are its own stored choice, off
    // until made, whichever account the settings were loaded for; a Hermes
    // connection's follow the device-wide switch.
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    // A failed task follows the same choice as a finished one.
    bool scheduled(AppSettings settings, String scope) {
      bool on(NotificationKind kind) =>
          notificationAlertsEnabled(settings, kind, scope: scope);
      final finished = on(NotificationKind.scheduledTask);
      expect(on(NotificationKind.scheduledTaskFailed), finished, reason: scope);
      return finished;
    }
    String key(String accountId) => accountScopedPreferenceKey(
      PreferenceKeys.notificationOpenWebUiScheduledEnabled,
      accountId,
    );
    expect(scheduled(on, 'owui:acct-a'), isFalse);
    await PreferencesStore.put(key('acct-a'), true);
    expect(scheduled(on, 'owui:acct-a'), isTrue);
    // Switched to acct-b, whose choice is off, while the settings still hold
    // acct-a's.
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'acct-b');
    final stale = on.copyWith(notificationOpenWebUiScheduledEnabled: true);
    expect(scheduled(stale, 'owui:acct-b'), isFalse);
    expect(scheduled(stale, 'owui:acct-a'), isTrue);
    await PreferencesStore.put(key('acct-b'), true);
    expect(scheduled(on, 'owui:acct-b'), isTrue);
    expect(scheduled(on, 'hermes:conn-1'), isTrue);
    expect(
      scheduled(
        on.copyWith(notificationScheduledEnabled: false),
        'hermes:conn-1',
      ),
      isFalse,
    );

    // A calendar alert follows the Calendar Reminders switch of its own
    // account, not the one in use.
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'acct-a');
    await PreferencesStore.put(
      accountScopedPreferenceKey(
        PreferenceKeys.notificationCalendarEnabled,
        'acct-b',
      ),
      false,
    );
    bool calendar(String scope) => notificationAlertsEnabled(
      on,
      NotificationKind.calendarAlert,
      scope: scope,
    );
    expect(calendar('owui:acct-a'), isTrue);
    expect(calendar('owui:acct-b'), isFalse);
  });

  test('one surface by lifecycle: a banner in front, a system notification '
      'behind, silent when that surface is off', () {
    expect(decide(on, foreground: true).surface, NotificationSurface.banner);
    expect(decide(on).surface, NotificationSurface.system);
    expect(
      decide(
        on.copyWith(notificationInAppBanner: false),
        foreground: true,
      ).surface,
      NotificationSurface.silent,
    );
    expect(
      decide(on.copyWith(notificationSystem: false)).surface,
      NotificationSurface.silent,
    );
  });

  test('what the user is looking at in front never notifies; behind, it '
      'does', () {
    expect(
      decide(on, foreground: true, viewing: true),
      NotificationDecision.suppressed,
    );
    expect(decide(on, viewing: true).surface, NotificationSurface.system);
  });

  test('sound: the system notification makes its sound, the cue plays for '
      'every alert with Sound Always', () {
    final system = decide(on);
    expect(system.systemSound, isTrue);
    expect(system.cue, isFalse);
    expect(decide(on.copyWith(notificationSound: false)).systemSound, isFalse);
    final always = on.copyWith(notificationSoundAlways: true);
    expect(decide(always, foreground: true).cue, isTrue);
    expect(decide(always, foreground: true).systemSound, isFalse);
    expect(
      decide(always.copyWith(notificationSound: false), foreground: true).cue,
      isFalse,
    );
  });

  test('a channel message counts as unread even when it does not alert', () {
    final muted = decide(
      on,
      kind: NotificationKind.channelMessage,
      alert: false,
    );
    expect(muted.surface, NotificationSurface.suppressed);
    expect(muted.countsUnread, isTrue);
    expect(
      decide(on, kind: NotificationKind.channelMessage).countsUnread,
      isTrue,
    );
    expect(decide(on).countsUnread, isFalse);
  });

  test('mentions only lets mentions and direct messages through', () {
    final mentions = on.copyWith(notificationChannelMentionsOnly: true);
    final plain = decide(mentions, kind: NotificationKind.channelMessage);
    expect(plain.surface, NotificationSurface.suppressed);
    expect(plain.countsUnread, isTrue);
    expect(
      decide(
        mentions,
        kind: NotificationKind.channelMessage,
        mention: true,
      ).surface,
      NotificationSurface.system,
    );
    expect(
      decide(
        mentions,
        kind: NotificationKind.channelMessage,
        direct: true,
      ).surface,
      NotificationSurface.system,
    );
    // Answers are not channel messages.
    expect(decide(mentions).surface, NotificationSurface.system);
  });
}
