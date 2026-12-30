import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _entry = ServerConfig(
  id: 'entry',
  name: 'Lab',
  url: 'https://lab.example',
  isActive: true,
);

final class _Auth extends AuthStateManager {
  @override
  Future<AuthState> build() async => _in('linnet');

  void publish(AuthState next) => state = AsyncData(next);
}

AuthState _in(String person) => AuthState(
  status: AuthStatus.authenticated,
  token: 't-$person',
  account: _entry.id,
  user: User(
    id: person,
    username: person,
    email: '$person@example.com',
    role: 'user',
  ),
);

/// The server, as whoever is signed in there finds it.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _entry, workerManager: WorkerManager());

  bool? notifies;
  Completer<void>? holds;

  @override
  Future<ServerUserSettings> getServerUserSettingsModel() async {
    final settings = ServerUserSettings(notificationEnabled: notifies);
    await holds?.future;
    return settings;
  }

  @override
  Future<AccountMetadata> getAccountMetadata() async {
    await holds?.future;
    return const AccountMetadata(
      id: 'u1',
      name: 'Linnet',
      email: 'linnet@example.com',
      role: 'user',
      isActive: true,
    );
  }
}

/// What is remembered in memory by the account's id, once somebody else has that
/// account in the same run.
void main() {
  late _Api api;
  late ProviderContainer container;
  late _Auth auth;

  bool? stored() => PreferencesStore.getBool(
    accountScopedPreferenceKey(PreferenceKeys.notificationsEnabled, _entry.id),
  );

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, _entry.id);
    await PreferencesStore.put(
      PreferenceKeys.accountScopedSettingsMigrated,
      true,
    );
    api = _Api();
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_Auth.new),
        activeServerProvider.overrideWith((ref) async => _entry),
        apiServiceProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(activeServerProvider.future);
    auth = container.read(authStateManagerProvider.notifier) as _Auth;
  });

  Future<void> signsIn(String person) async {
    auth.publish(const AuthState(status: AuthStatus.tokenExpired));
    await pumpEventQueue();
    auth.publish(_in(person));
    await pumpEventQueue();
  }

  for (final (before, after) in [(true, false), (false, true)]) {
    test('their server says whether they are notified: '
        '${after ? 'on' : 'off'}', () async {
      api.notifies = before;
      container
        ..listen(appSettingsProvider, (_, _) {})
        ..listen(personalizationSettingsProvider, (_, _) {});
      await pumpEventQueue();
      check(stored()).equals(before);

      api.notifies = after;
      await signsIn('wren');
      check(stored()).equals(after);
      check(container.read(appSettingsProvider).notificationsEnabled)
          .equals(after);

      // Once: what they choose here stays over a later read.
      await container
          .read(appSettingsProvider.notifier)
          .setNotificationsEnabled(before);
      container.invalidate(personalizationSettingsProvider);
      await pumpEventQueue();
      check(stored()).equals(before);
    });
  }

  test('settings read for the one before are not theirs', () async {
    api
      ..notifies = true
      ..holds = Completer<void>();
    container
      ..listen(appSettingsProvider, (_, _) {})
      ..listen(personalizationSettingsProvider, (_, _) {});
    await pumpEventQueue();
    final late = api.holds!;
    api
      ..notifies = false
      ..holds = null;
    await signsIn('wren');
    check(stored()).equals(false);
    late.complete();
    await pumpEventQueue();
    check(stored()).equals(false);
  });

  for (final (who, name) in [('linnet', 'Linnet'), ('wren', null)]) {
    test(
      'while the profile is read again, $who is '
      '${name == null ? 'not shown the last one' : 'shown their own'}',
      () async {
        container.listen(accountProfileProvider, (_, _) {});
        await container.read(accountProfileProvider.future);
        api.holds = Completer<void>();
        await signsIn(who);
        container.invalidate(accountProfileProvider);
        await pumpEventQueue();
        final profiles = container.read(accountProfileProvider.notifier);
        check(profiles.profileOn(_entry.id)?.name).equals(name);
        api.holds!.complete();
        await pumpEventQueue();
        check(profiles.profileOn(_entry.id)?.name).equals('Linnet');
      },
    );
  }
}
