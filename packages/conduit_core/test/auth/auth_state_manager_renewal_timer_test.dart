import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The renewal ahead of expiry of an Open WebUI 0.14.2 token: at four fifths
/// of its lifetime as the server set it (`exp` - `iat`), on fake time, with
/// the device's clock wherever it is.
void main() {
  for (final (name, token) in [
    ('a token that names a session', _token(sid: 'session-a')),
    ('a token from before 0.14.2, naming none', _token()),
  ]) {
    test('$name: ${name.contains('none') ? 'never renewed ahead of time' : 'renewed at four fifths of its lifetime, on the server\'s clock'}',
        () {
      fakeAsync((async) {
        final storage = _Storage();
        when(() => storage.getEffectiveActiveServerId())
            .thenAnswer((_) async => 'timer-test');
        when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => token);
        when(() => storage.getLocalUserWithAvatar())
            .thenAnswer((_) async => null);
        when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
        var savedSignInReads = 0;
        when(() => storage.getSavedCredentialsStrict()).thenAnswer((_) async {
          savedSignInReads++;
          return null;
        });
        final container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(_Api()),
            optimizedStorageServiceProvider.overrideWithValue(storage),
          ],
        );
        addTearDown(container.dispose);

        container.read(authStateManagerProvider.future);
        // The stored token is checked with the server, and published.
        async.elapse(const Duration(seconds: 1));
        check(
          container.read(authStateManagerProvider).requireValue.status,
        ).equals(AuthStatus.authenticated);
        final atStart = savedSignInReads;

        // 15 minutes of lifetime: due at 12.
        async.elapse(const Duration(minutes: 11, seconds: 57));
        check(savedSignInReads).equals(atStart);
        async.elapse(const Duration(seconds: 3));
        check(
          savedSignInReads,
        ).equals(name.contains('none') ? atStart : atStart + 1);
      });
    });
  }
}

String _token({String? sid}) {
  String segment(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '${segment({'alg': 'HS256'})}.'
      '${segment({
        'id': 'user-1',
        'sid': ?sid,
        'typ': ?(sid == null ? null : 'session'),
        'iat': _issuedAt,
        'exp': _issuedAt + 900,
      })}.signature';
}

// Issued on the server's clock in 2030, years ahead of the device's: a
// renewal that compared the device's clock with `exp` would wait for years.
const _issuedAt = 1893456000;

final class _Storage extends Mock implements OptimizedStorageService {}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'timer-test',
          name: 'Timer test',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async => const User(
    id: 'user-1',
    username: 'user',
    email: 'user@example.test',
    role: 'user',
  );

  @override
  Future<bool> checkHealth() async => true;
}
