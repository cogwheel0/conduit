import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

/// A renewal of the stored token's session that lands while a cold start
/// checks that token with the server, in the background.
void main() {
  for (final answered in [true, false]) {
    test('a renewal of the stored token\'s session landing during its '
        'background validation neither ends the validation nor is undone '
        '(${answered ? 'answered' : 'no answer'})', () {
      fakeAsync((async) {
        final storage = _Storage();
        when(() => storage.getEffectiveActiveServerId())
            .thenAnswer((_) async => 'renewal-test');
        when(() => storage.getAuthTokenStrict())
            .thenAnswer((_) async => _sessionToken(4102444800));
        when(() => storage.getLocalUserWithAvatar())
            .thenAnswer((_) async => null);
        when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
        final renewed = _sessionToken(4102444801);
        late final ProviderContainer container;
        final api = _RenewedDuringValidationApi(
          renewed,
          answers: answered,
          // As the renewal's commit does: the auth state and the client.
          onRenewal: () =>
              (container.read(authStateManagerProvider.notifier)
                      as _RenewableAuthManager)
                  .publishRenewal(renewed),
        );
        container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(api),
            optimizedStorageServiceProvider.overrideWithValue(storage),
            authStateManagerProvider.overrideWith(_RenewableAuthManager.new),
          ],
        );
        addTearDown(container.dispose);

        container.read(authStateManagerProvider.future);
        async.elapse(const Duration(seconds: 7));

        final auth = container.read(authStateManagerProvider).requireValue;
        if (answered) {
          check(api.asked).equals(2);
          check(auth.status).equals(AuthStatus.authenticated);
          check(auth.user?.id).equals('user-1');
          check(auth.token).equals(renewed);
        } else {
          // No user cached and none read: the start resolves to sign-in
          // rather than staying on loading.
          check(auth.status).equals(AuthStatus.unauthenticated);
        }
      });
    });
  }
}

String _sessionToken(int exp) =>
    sessionToken(user: 'user-1', session: 'session-a', exp: exp);

final class _Storage extends Mock implements OptimizedStorageService {}

/// The auth state a renewal's commit publishes, for a test to land one.
final class _RenewableAuthManager extends AuthStateManager {
  void publishRenewal(String token) =>
      state = AsyncData(state.requireValue.copyWith(token: token));
}

final class _RenewedDuringValidationApi extends ApiService {
  _RenewedDuringValidationApi(
    this.renewed, {
    required this.answers,
    required this.onRenewal,
  }) : super(
        serverConfig: const ServerConfig(
          id: 'renewal-test',
          name: 'Renewal test',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final String renewed;
  final bool answers;
  final void Function() onRenewal;
  var asked = 0;

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    asked++;
    if (asked == 1) {
      updateAuthToken(renewed);
      onRenewal();
    }
    if (asked == 1 || !answers) {
      throw DioException(
        requestOptions: RequestOptions(path: '/api/v1/auths/'),
        type: DioExceptionType.connectionError,
      );
    }
    return const User(
      id: 'user-1',
      username: 'user',
      email: 'user@example.test',
      role: 'user',
    );
  }

  @override
  Future<bool> checkHealth() async => true;
}
