@TestOn('vm')
library;

import 'dart:async';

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
import 'package:conduit_protocol/conduit_protocol.dart';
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

  MemoriesService service({bool ownSettings = false}) {
    final container = ProviderContainer(
      retry: daemonProviderRetry,
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        currentUserProvider2.overrideWith((ref) => _ava),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        if (!ownSettings)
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

  test('a list read while the switch is on its way says what the server has', () async {
    final memories = service(ownSettings: true);
    expect((await memories.list()).enabled, isTrue);
    for (final taken in [false, true]) {
      final answer = api.switchAnswer = Completer<void>();
      final pressed = memories.setEnabled(const MemoryToggle(enabled: false));
      final ended = taken ? pressed : expectLater(pressed, throwsStateError);
      await pumpEventQueue();
      expect((await memories.list()).enabled, isTrue);
      taken ? answer.complete() : answer.completeError(StateError('refused'));
      await ended;
      expect((await memories.list()).enabled, !taken);
    }
  });

  test('a change goes out while the list cannot be read, is told as written, '
      'and is not taken for all there is', () async {
    final offline = DioException.connectionError(
      requestOptions: RequestOptions(path: '/api/v1/memories/'),
      reason: 'offline',
    );
    for (final (what, change) in <(String, Future<Object?> Function(MemoriesService))>[
      (
        'add',
        (memories) =>
            memories.add(const MemoryEdit(content: 'Lives by the sea')),
      ),
      (
        'update',
        (memories) =>
            memories.update(const MemoryEdit(id: 'm1', content: 'Metric')),
      ),
      (
        'delete',
        (memories) => memories.delete(const MemoryRef(id: 'm2')),
      ),
      ('clear', (memories) => memories.clear()),
      (
        'switch',
        (memories) => memories.setEnabled(const MemoryToggle(enabled: true)),
      ),
    ]) {
      final memories = service();
      api
        ..listFailure = offline
        ..written.clear();
      await expectLater(memories.list(), throwsA(isA<DioException>()));
      await expectLater(
        change(memories),
        throwsA(
          isA<RpcError>().having((e) => e.args['written'], 'written', 'true'),
        ),
        reason: what,
      );
      expect(api.written, [what]);

      api.listFailure = null;
      final list = await memories.list();
      expect(list.items.map((m) => m.id), ['m1'], reason: what);
    }
  });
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

  /// The changes the server has taken.
  final written = <String>[];

  @override
  Future<ServerMemory> createMemory({
    required String content,
    String type = ServerMemory.userType,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async => _memory('m2', content, written: 'add');

  @override
  Future<ServerMemory> updateMemory({
    required String memoryId,
    required String content,
    String? type,
    String? path,
    ApiAuthSnapshot? authSnapshot,
  }) async => _memory(memoryId, content, written: 'update');

  @override
  Future<void> deleteMemory(
    String memoryId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => written.add('delete');

  @override
  Future<void> clearAllMemories({ApiAuthSnapshot? authSnapshot}) async =>
      written.add('clear');

  @override
  Future<ServerUserSettings> getServerUserSettingsModel() async =>
      const ServerUserSettings(memoryEnabled: true, memorySetting: true);

  /// Holds the switch's answer, or refuses it, when set.
  Completer<void>? switchAnswer;

  @override
  Future<ServerUserSettings?> updateUserMemoryEnabled(bool enabled) async {
    await switchAnswer?.future;
    written.add('switch');
    return ServerUserSettings(memoryEnabled: enabled, memorySetting: enabled);
  }

  ServerMemory _memory(String id, String content, {required String written}) {
    this.written.add(written);
    return ServerMemory(
      id: id,
      userId: 'user-1',
      content: content,
      updatedAtEpoch: 20,
      createdAtEpoch: 2,
    );
  }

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
