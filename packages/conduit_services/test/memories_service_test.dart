@TestOn('vm')
library;

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

const _ava = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'admin',
);

/// `memories.list` for one signed-in account, as the Mac's Personalization
/// pane asks for it each time it opens.
void main() {
  late _Api api;
  setUp(() => api = _Api());
  tearDown(() {
    api.dispose();
    _MemoryOn.failure = null;
  });

  MemoriesService service() {
    final container = ProviderContainer(
      retry: daemonProviderRetry,
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => _ava),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        personalizationSettingsProvider.overrideWith(_MemoryOn.new),
      ],
    );
    addTearDown(container.dispose);
    return MemoriesService(container);
  }

  test('a list that could not be read is read again on the next ask', () async {
    final memories = service();

    api.listFailure = DioException.connectionError(
      requestOptions: RequestOptions(path: '/api/v1/memories/'),
      reason: 'offline',
    );
    await expectLater(memories.list(), throwsA(isA<DioException>()));

    api.listFailure = null;
    final list = await memories.list();
    expect(list.items.map((memory) => memory.content), [
      'Prefers metric units',
    ]);
  });

  test(
    'settings that could not be read are read again on the next ask',
    () async {
      final memories = service();
      // A refusal, which the daemon does not retry.
      _MemoryOn.failure = DioException.badResponse(
        statusCode: 400,
        requestOptions: RequestOptions(path: '/api/v1/users/user/settings'),
        response: Response(
          requestOptions: RequestOptions(path: '/api/v1/users/user/settings'),
          statusCode: 400,
        ),
      );
      await expectLater(memories.list(), throwsA(isA<DioException>()));

      final list = await memories.list();
      expect(list.enabled, isTrue);
    },
  );
}

class _MemoryOn extends PersonalizationSettings {
  /// What the next read throws, once, when set.
  static Object? failure;

  @override
  Future<ServerUserSettings> build() async {
    if (failure case final error?) {
      failure = null;
      throw error;
    }
    return const ServerUserSettings(memoryEnabled: true);
  }
}

final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  /// What reading the list throws, when set.
  Object? listFailure;

  @override
  Future<List<ServerMemory>> getMemories({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (listFailure case final failure?) throw failure;
    return const [
      ServerMemory(
        id: 'm1',
        userId: 'user-1',
        content: 'Prefers metric units',
        updatedAtEpoch: 10,
        createdAtEpoch: 1,
      ),
    ];
  }
}
