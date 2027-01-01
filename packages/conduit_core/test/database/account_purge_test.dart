import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiDatabasePurgeProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Only what a purge does, with no account signed in.
final class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

void main() {
  test('a purge that fails at one of the account\'s records clears the others, '
      'and the next one the rest', () async {
    var refuses = 0;
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore(),
      writeInterceptor: (_, key, _) async =>
          key == PreferenceKeys.hermesMixedSessionBindingTrust && refuses-- > 0
          ? false
          : null,
    );
    addTearDown(PreferencesStore.debugReset);
    addTearDown(HermesMixedSessionBindingTrustStore.debugResetRuntimeState);
    final purged = <String>[];
    final container = ProviderContainer(
      overrides: [
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        openWebUiDatabasePurgeProvider.overrideWithValue(
          (id) async => purged.add('database'),
        ),
        openWebUiAccountPrivateDataClearProvider.overrideWithValue(
          (id) async => purged.add('choices'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final markers = container.read(openWebUiAccountOwnerMarkerStoreProvider);
    const marker = (
      tokenFingerprint: 'token-print',
      sessionFingerprint: 'session-print',
      userId: 'user',
    );
    await markers.write('owui', marker);
    for (final key in openWebUiAccountOwnerProofKeys(marker)) {
      await HermesMixedSessionBindingTrustStore.remember(
        storageAccountIdentity:
            HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
              serverId: 'owui',
              userId: 'user',
              tokenFingerprint: key,
            ),
        conversationId: 'chat',
        assistantMessageId: 'answer',
        sessionId: 'session',
        connectionIdentity: 'connection',
      );
    }
    int kept() =>
        PreferencesStore.getStringList(
          PreferenceKeys.hermesMixedSessionBindingTrust,
        )?.length ??
        0;
    check(kept()).equals(2);
    final isolation = container.read(
      openWebUiAccountStorageIsolationProvider.notifier,
    );

    refuses = 1;
    await check(isolation.purgeAccount('owui')).throws<StateError>();
    check(kept()).equals(1);
    check(purged).deepEquals(['database', 'choices']);
    // It is how the next purge finds what is left.
    check(markers.read('owui')).isNotNull();

    await isolation.purgeAccount('owui');
    check(kept()).equals(0);
    check(markers.read('owui')).isNull();
  });
}
