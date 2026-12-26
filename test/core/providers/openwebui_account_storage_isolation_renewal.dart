part of 'openwebui_account_storage_isolation_test.dart';

/// Account summaries whose write fails after a turn, as one refused during
/// a sign-out does.
final class _FailingAccountSummaries extends OpenWebUiAccountSummaries {
  @override
  Map<String, OpenWebUiAccountSummary> build() => const {};

  @override
  Future<void> recordUser(String accountId, User user) async {
    await Future<void>.delayed(Duration.zero);
    throw StateError('preference writes are closed');
  }
}

final class _ThrowingActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => _openWebUiConversation(
    'visible-state-failure',
    'must still be scrubbed from storage',
  );

  @override
  void set(Conversation? conversation) {
    if (conversation == null) {
      throw StateError('active conversation clear failed');
    }
    super.set(conversation);
  }
}

final class _ThrowingActiveChatIds extends ActiveChatIds {
  @override
  void setAll(Set<String> chatIds, {int? since}) {
    throw StateError('active chat ids clear failed');
  }
}

/// An Open WebUI 0.14.2 access token for [session], unsigned.
String _sessionToken(User user, String session, int exp) {
  String segment(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '${segment({'alg': 'HS256'})}.'
      '${segment({'id': user.id, 'sid': session, 'typ': 'session', 'exp': exp})}'
      '.signature';
}

void _renewalTests() {
  _goneNoteTests();
  group('renewed sessions', () {
    Future<List<String>> chatIds(ProviderContainer container) async => [
      for (final chat in await container.read(conversationsProvider.future))
        if (chat.id != 'direct-chat') chat.id,
    ];

    test('a start with a token renewed since the marker was written opens '
        'the account without a purge, its marker written for that token '
        'first, as the build before 0.14.2 checks it', () async {
      final renewed = _sessionToken(_userA, 'session-a', 2);
      final harness = await _harness(
        initialAuth: _authenticated(renewed, _userA),
        ownerMarker: openWebUiAccountOwnerMarker(
          token: _sessionToken(_userA, 'session-a', 1),
          userId: _userA.id,
        ),
      );

      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);
      // The previous build compares the token's own digest: a renewal that
      // ended before its marker refresh would read as another owner there.
      check(harness.markerStore.read(_server.id)?.tokenFingerprint)
          .equals(sha256.convert(utf8.encode(renewed)).toString());
    });

    test('a start whose marker repair fails still opens the account: its '
        'marker names this session, so its chats are never marked for '
        'deletion, and the next renewal writes the marker', () async {
      final began = _sessionToken(_userA, 'session-a', 1);
      final harness = await _harness(
        initialAuth: _authenticated(
          _sessionToken(_userA, 'session-a', 2),
          _userA,
        ),
        ownerMarker: openWebUiAccountOwnerMarker(
          token: began,
          userId: _userA.id,
        ),
        firstMarkerWrite: Future<void>.error(StateError('writes closed'))
          ..ignore(),
      );
      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);

      // A renewal, then the server read again: what would run a purge.
      final later = _sessionToken(_userA, 'session-a', 3);
      harness.auth.publish(_authenticated(later, _userA));
      harness.serverSelection.set(_server);
      for (var i = 0; i < 3; i++) {
        await pumpEventQueue();
        await harness.container
            .read(openWebUiAccountStorageIsolationProvider.notifier)
            .settled;
      }

      check(harness.container.read(openWebUiDatabaseAccessProvider))
          .equals(OpenWebUiDatabaseAccessPhase.open);
      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);
      check(harness.markerStore.read(_server.id)?.tokenFingerprint)
          .equals(sha256.convert(utf8.encode(later)).toString());
    });

    test('a Hermes proof kept by a turn that began before a renewal is the '
        'one the next turn looks for, and a purge revokes it', () async {
      HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
      addTearDown(HermesMixedSessionBindingTrustStore.debugResetRuntimeState);
      final harness = await _harness(
        initialAuth: _authenticated(
          _sessionToken(_userA, 'session-a', 1),
          _userA,
        ),
      );
      String proofIdentity() =>
          HermesMixedSessionBindingTrustStore.durableStorageAccountIdentity(
            serverId: _server.id,
            userId: _userA.id,
            tokenFingerprint: openWebUiAccountOwnerProofKey(
              harness.markerStore.read(_server.id)!,
            ),
          );
      bool trusted(String identity) =>
          HermesMixedSessionBindingTrustStore.trusts(
            storageAccountIdentity: identity,
            conversationId: 'account-a-chat',
            assistantMessageId: 'assistant-a',
            sessionId: 'hermes-session-a',
            connectionIdentity: 'connection-a',
          );
      // Taken as the turn begins.
      final atLaunch = proofIdentity();

      harness.auth.publish(
        _authenticated(_sessionToken(_userA, 'session-a', 2), _userA),
      );
      await harness.container
          .read(openWebUiAccountStorageIsolationProvider.notifier)
          .settled;
      // The turn ends after the renewal moved the marker on.
      await HermesMixedSessionBindingTrustStore.remember(
        storageAccountIdentity: atLaunch,
        conversationId: 'account-a-chat',
        assistantMessageId: 'assistant-a',
        sessionId: 'hermes-session-a',
        connectionIdentity: 'connection-a',
      );

      check(trusted(proofIdentity())).isTrue();

      // Another user on the account: its database, and the proof, go.
      harness.auth.publish(_authenticated('token-b', _userB));
      for (var i = 0; i < 5; i++) {
        await pumpEventQueue();
        await harness.container
            .read(openWebUiAccountStorageIsolationProvider.notifier)
            .settled;
      }
      // The durable record alone: not the block this process keeps.
      HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
      check(trusted(atLaunch)).isFalse();
    });

    test('a renewal while the account is open keeps it open, its chats and '
        'its marker\'s session', () async {
      final harness = await _harness(
        initialAuth: _authenticated(
          _sessionToken(_userA, 'session-a', 1),
          _userA,
        ),
      );
      final marker = harness.markerStore.read(_server.id);
      final renewed = _sessionToken(_userA, 'session-a', 2);

      harness.auth.publish(_authenticated(renewed, _userA));
      await harness.container
          .read(openWebUiAccountStorageIsolationProvider.notifier)
          .settled;

      check(harness.container.read(openWebUiDatabaseAccessProvider))
          .equals(OpenWebUiDatabaseAccessPhase.open);
      // The session's fingerprint stays; the token's own is the renewed
      // one's, which the build before checks against the stored token.
      check(
        harness.markerStore.read(_server.id),
      ).equals(openWebUiAccountOwnerMarker(token: renewed, userId: _userA.id));
      check(harness.markerStore.read(_server.id)?.sessionFingerprint)
          .isNotNull()
          .equals(marker!.sessionFingerprint!);
      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);
    });

    for (final samePerson in [true, false]) {
      test('the chats that waited for an approval, and their alerts, are '
          '${samePerson ? 'kept for the same person' : 'forgotten for another'}'
          ' signing in again', () async {
        final harness = await _harness();
        final approvals = harness.container.read(
          pendingApprovalChatIdsProvider.notifier,
        );
        final changes = <WaitingPromptChange>[];
        harness.container
            .read(waitingPromptChangesProvider)
            .stream
            .listen(changes.add);
        harness.container.listen(openWebUiWaitingPromptsProvider, (_, _) {});
        approvals.set('account-a-chat', pending: true);
        final opened = changes.single as WaitingPromptOpened;

        harness.auth.publish(
          const AuthState(status: AuthStatus.tokenExpired, error: 'expired'),
        );
        await Future<void>.delayed(Duration.zero);
        final user = samePerson ? _userA : _userB;
        harness.container
            .read(openWebUiValidatedIdentityLedgerProvider)
            .record(token: 'token-2', userId: user.id);
        harness.auth.publish(_authenticated('token-2', user));
        for (var i = 0; i < 3; i++) {
          await Future<void>.delayed(Duration.zero);
          await harness.container
              .read(openWebUiAccountStorageIsolationProvider.notifier)
              .settled;
        }

        check(harness.container.read(openWebUiDatabaseAccessProvider))
            .equals(OpenWebUiDatabaseAccessPhase.open);
        check(approvals.unanswered)
            .deepEquals(samePerson ? {'account-a-chat'} : <String>{});
        // With no chat listed for them, nothing asks the server.
        check([
          for (final change in changes.whereType<WaitingPromptSettled>())
            change.key,
        ]).deepEquals(samePerson ? [] : [opened.key]);
      });
    }
  });
}
