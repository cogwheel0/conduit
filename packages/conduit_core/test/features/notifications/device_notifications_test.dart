import 'package:checks/checks.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/features/push/services/push_coordinator.dart'
    show notificationsEnabledForScope;
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The switches of a phone, through the ways they come to their values.
final class _Phone {
  var _container = ProviderContainer();

  AppSettingsNotifier get settings =>
      _container.read(appSettingsProvider.notifier);

  /// What the Notifications page shows: the account's switch, and the one for the
  /// chats of no Open WebUI account.
  (bool, bool) get shown {
    final account = _container.read(appSettingsProvider).notificationsEnabled;
    return (account, deviceNotificationsEnabled(activeValue: account));
  }

  Future<void> starts() async {
    _container.dispose();
    _container = ProviderContainer();
    _container.read(appSettingsProvider);
    await pumpEventQueue();
  }

  Future<void> uses(String? account) async {
    account == null
        ? await PreferencesStore.remove(PreferenceKeys.activeServerId)
        : await PreferencesStore.put(PreferenceKeys.activeServerId, account);
    if (account != null) await migrateDeviceSettingsIntoAccount(account);
    await starts();
  }

  Future<void> serverSays(String account, bool on) =>
      settings.applyServerNotificationPrefs(accountId: account, enabled: on);

  /// Whether an answer in [scope] that ends in the background is shown.
  Future<bool> alerts(String scope) async {
    final system = _System();
    await NotificationRouter(
      readSettings: () => _container.read(appSettingsProvider),
      readActiveView: () => const ActiveView(),
      isAppForeground: () => false,
      localNotifications: system,
      sound: system,
      showInAppBanner: (_) {},
      onChannelUnread: (_) {},
      scopeNotificationsEnabled: (scope) => notificationsEnabledForScope(
        scope,
        activeValue: _container.read(appSettingsProvider).notificationsEnabled,
      ),
    ).route(
      AppNotification(
        kind: NotificationKind.chatCompletion,
        scope: scope,
        sourceId: 'chat-1',
        dedupKey: '$scope|answer-1',
        title: 'Tide tables',
        body: 'High water is at noon.',
      ),
    );
    return system.shown;
  }

  void dispose() => _container.dispose();
}

final class _System implements NotificationDeliveryPort, NotificationSoundPort {
  bool shown = false;

  @override
  int nextNotificationId() => 1;

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async => shown = true;

  @override
  Future<void> cancel(int id, {required String tag}) async {}

  @override
  Future<bool> ready() async => true;

  @override
  Future<void> play() async {}
}

const _others = ['hermes:home', 'direct', 'librechat:lc-1'];

void main() {
  tearDown(PreferencesStore.debugReset);

  final ways = <(String, Future<void> Function(_Phone), (bool, bool))>[
    ('a new phone', (p) async {}, (false, false)),
    (
      'a sign-in whose server says on',
      (p) async {
        await p.uses('a');
        await p.serverSays('a', true);
      },
      (true, true),
    ),
    (
      'the off that an old version stored along with another setting',
      (p) async {
        await PreferencesStore.put(PreferenceKeys.notificationsEnabled, false);
        await p.uses('a');
        await p.serverSays('a', true);
      },
      (true, false),
    ),
    (
      'turned off before a sign-in whose server says on',
      (p) async {
        await p.settings.setNotificationsEnabled(true);
        await p.settings.setNotificationsEnabled(false);
        await p.uses('a');
        await p.serverSays('a', true);
      },
      (true, false),
    ),
    (
      'turned off here, then on on the server',
      (p) async {
        await p.uses('a');
        await p.settings.setNotificationsEnabled(false);
        await p.starts();
        await p.serverSays('a', true);
      },
      (true, false),
    ),
    (
      'turned off, then another account whose server says on',
      (p) async {
        await p.uses('a');
        await p.settings.setNotificationsEnabled(false);
        await p.uses('b');
        await p.serverSays('b', true);
      },
      (true, false),
    ),
    (
      'turned on, then another account whose server says off',
      (p) async {
        await p.uses('a');
        await p.settings.setNotificationsEnabled(true);
        await p.uses('b');
        await p.serverSays('b', false);
      },
      (false, true),
    ),
    (
      'turned on here, then off on the server',
      (p) async {
        await p.uses('a');
        await p.settings.setNotificationsEnabled(true);
        await p.starts();
        await p.serverSays('a', false);
      },
      (false, true),
    ),
  ];
  for (final (name, came, shown) in ways) {
    test('Hermes, Direct and LibreChat do what the page shows for them: '
        '$name', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      debugResetDeviceSettingsCopy();
      final phone = _Phone();
      addTearDown(phone.dispose);
      await phone.starts();
      await came(phone);
      check(phone.shown).equals(shown);
      for (final scope in _others) {
        check(because: scope, await phone.alerts(scope)).equals(shown.$2);
      }

      // Their own switch leaves the account's as it is.
      await phone.settings.setDeviceNotificationsEnabled(!shown.$2);
      check(phone.shown).equals((shown.$1, !shown.$2));
      for (final scope in _others) {
        check(because: scope, await phone.alerts(scope)).equals(!shown.$2);
      }
      // The account's, turned here, is for all of them.
      for (final on in [true, false]) {
        await phone.settings.setNotificationsEnabled(on);
        check(phone.shown).equals((on, on));
      }
    });
  }
}
