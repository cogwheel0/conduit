import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Fails the first read of the account's settings.
final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Garden server',
          url: 'https://garden.invalid',
        ),
        workerManager: WorkerManager(),
      );

  int reads = 0;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (reads++ == 0) {
      throw DioException.connectionError(
        requestOptions: RequestOptions(),
        reason: 'unreachable',
      );
    }
    return {
      'ui': {'webSearch': 'always'},
    };
  }
}

void main() {
  test('settings that could not be read are read again, not kept as none', () {
    fakeAsync((time) {
      final api = _Api();
      final container = ProviderContainer(
        overrides: [apiServiceProvider.overrideWithValue(api)],
      );
      container.listen(rawUserSettingsProvider, (_, _) {});
      time.flushMicrotasks();
      check(container.read(rawUserSettingsProvider).hasError).isTrue();

      time.elapse(const Duration(seconds: 1));

      check(container.read(rawUserSettingsProvider).value).isNotNull()
          .deepEquals({
            'ui': {'webSearch': 'always'},
          });
      container.dispose();
      api.dispose();
    });
  });
}
