part of 'openwebui_account_storage_isolation_test.dart';

void _purgeTests() {
  test('a purge that fails at one of the account\'s records clears the others '
      'and the database in the same try', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugReset();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    var refuses = 0;
    PreferencesStore.debugOverride(
      await FlutterKeyValueStore.load(),
      writeInterceptor: (_, key, _) async =>
          key == PreferenceKeys.hermesMixedSessionBindingTrust && refuses-- > 0
          ? false
          : null,
    );
    addTearDown(() {
      HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
      PreferencesStore.debugReset();
    });
    final token = _sessionToken(_userA, 'session-a', 4102444800);
    final marker = openWebUiAccountOwnerMarker(
      token: token,
      userId: _userA.id,
    )!;
    for (final key in openWebUiAccountOwnerProofKeys(marker)) {
      await HermesMixedSessionBindingTrustStore.remember(
        storageAccountIdentity:
            HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
              serverId: _server.id,
              userId: _userA.id,
              tokenFingerprint: key,
            ),
        conversationId: 'account-a-chat',
        assistantMessageId: 'assistant-a',
        sessionId: 'session-a',
        connectionIdentity: 'connection-a',
      );
    }
    int records() =>
        PreferencesStore.getStringList(
          PreferenceKeys.hermesMixedSessionBindingTrust,
        )?.length ??
        0;
    check(records()).equals(2);
    final leftAtDatabase = <int>[];
    final harness = await _harness(
      initialAuth: _authenticated(token, _userA),
      databasePurge: (_) async => leftAtDatabase.add(records()),
    );

    refuses = 1;
    harness.auth.publish(_authenticated('token-b', _userB));
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
      await harness.container
          .read(openWebUiAccountStorageIsolationProvider.notifier)
          .settled;
    }
    check(leftAtDatabase).deepEquals([1, 0]);
    check(harness.markerStore.read(_server.id)?.userId).equals(_userB.id);
  });
}
