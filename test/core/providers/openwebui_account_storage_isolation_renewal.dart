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
  group('renewed sessions', () {
    Future<List<String>> chatIds(ProviderContainer container) async => [
      for (final chat in await container.read(conversationsProvider.future))
        if (chat.id != 'direct-chat') chat.id,
    ];

    test('a start with a token renewed since the marker was written opens '
        'the account without a purge', () async {
      final harness = await _harness(
        initialAuth: _authenticated(
          _sessionToken(_userA, 'session-a', 2),
          _userA,
        ),
        ownerMarker: openWebUiAccountOwnerMarker(
          token: _sessionToken(_userA, 'session-a', 1),
          userId: _userA.id,
        ),
      );

      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);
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
      check(harness.markerStore.read(_server.id)).equals(
        openWebUiAccountOwnerMarker(token: renewed, userId: _userA.id),
      );
      check(
        harness.markerStore.read(_server.id)?.sessionFingerprint,
      ).isNotNull().equals(marker!.sessionFingerprint!);
      check(await chatIds(harness.container)).deepEquals(['account-a-chat']);
    });
  });
}
