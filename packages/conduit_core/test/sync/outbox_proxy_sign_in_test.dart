/// A sign-in proxy in front of the server that turns the app away has refused
/// no change: the outbox keeps it, without counting a failed try, asks nothing
/// more while the proxy is known to ask, and sends it once let through (#2312).
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/behind_proxy.dart';
import '../support/on_fake_time.dart';

/// Which account the proxy asks, as the core would find out.
final class _Asked extends Notifier<String?> {
  @override
  String? build() => null;

  void say(String? account) => state = account;
}

final _asked = NotifierProvider<_Asked, String?>(_Asked.new);

/// The client in use; none while the account's server is read again.
final class _Client extends Notifier<SyncApiClient?> {
  @override
  SyncApiClient? build() => FakeSyncApiClient(FakeOpenWebUiServer());

  void use(SyncApiClient? client) => state = client;
}

final _client = NotifierProvider<_Client, SyncApiClient?>(_Client.new);

final class _Runner implements RequestCompletionRunner {
  bool turnedAway = true;
  int runs = 0;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    runs++;
    if (turnedAway) throw _refusal(const {});
  }
}

DioException _refusal(Object body) {
  final options = RequestOptions(path: '/api/v1/chats/new');
  return DioException.badResponse(
    statusCode: 401,
    requestOptions: options,
    response: Response(requestOptions: options, statusCode: 401, data: body),
  );
}

void main() {
  test('a message turned away waits, and goes once the proxy lets the app '
      'through', () {
    onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final runner = _Runner();
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(
              id: FakeOpenWebUiServer.userId,
              username: 'ada',
              email: 'ada@example.com',
              role: 'user',
            ),
          ),
          socketServiceProvider.overrideWithValue(null),
          proxySignInNeededProvider.overrideWithBuild(
            (ref, _) => ref.watch(_asked),
          ),
          syncApiClientProvider.overrideWith((ref) => ref.watch(_client)),
          isOnlineProvider.overrideWith((ref) => true),
          requestCompletionRunnerProvider.overrideWithValue(runner),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      Future<void> settled() =>
          Future<void>.delayed(const Duration(seconds: 1));
      Future<OutboxOp> waiting() async =>
          (await db.outboxDao.pendingForChat('chat-heron')).single;
      try {
        container.listen(syncTriggersProvider, (_, _) {});
        container.listen(syncEngineProvider, (_, _) {});
        await settled();
        await db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'chat-heron',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a1',
            model: 'model-0',
          ).toJson(),
        );

        // Before the app knows who turned it away.
        final engine = container.read(syncEngineProvider.notifier);
        await engine.drainOutbox();
        check(runner.runs).isGreaterThan(0);
        check((await waiting()).attempts).equals(0);

        container.read(_asked.notifier).say('a');
        await settled();
        final before = runner.runs;
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(const Duration(minutes: 1));
          await engine.drainNow();
        }
        check(runner.runs).equals(before);
        check((await waiting()).attempts).equals(0);

        // Signing in there brings a new client, a moment later.
        runner.turnedAway = false;
        container.read(_client.notifier).use(null);
        container.read(_asked.notifier).say(null);
        await settled();
        container
            .read(_client.notifier)
            .use(FakeSyncApiClient(FakeOpenWebUiServer()));
        await settled();
        check(runner.runs).equals(before + 1);
        check(await db.outboxDao.pendingForChat('chat-heron')).isEmpty();
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    });
  });

  // Said as final, a change is set aside and only Retry sends it.
  final writes = <String, Future<Object?> Function(ApiSyncApiClient)>{
    'a new chat': (it) => it.createChat(const {}),
    'a changed chat': (it) => it.updateChat('c', const {}),
    'a pinned chat': (it) => it.togglePin('c'),
    'a new folder': (it) => it.createFolder(name: 'f'),
    'a deleted folder': (it) => it.deleteFolder('f'),
    'a new note': (it) => it.createNote(title: 'n', data: const {}),
    'a deleted note': (it) => it.deleteNote('n'),
  };
  for (final MapEntry(key: what, value: write) in writes.entries) {
    test('$what is refused for good by the server, never by a proxy', () async {
      final workers = WorkerManager(maxConcurrentTasks: 1);
      addTearDown(workers.dispose);
      final transport = BehindProxy();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
        ),
        workerManager: workers,
        authToken: 'invented-token',
      )..dio.httpClientAdapter = transport;
      addTearDown(api.dispose);
      final client = ApiSyncApiClient(api, ownsDatabase: (_) => true);
      for (final body in ['{}', '{"detail":"Not yours"}']) {
        transport.proxy = (
          status: 403,
          type: 'application/json',
          location: null,
          body: body,
        );
        final outcome = await write(client)
            .then<Object?>((it) => it, onError: (Object e) => e);
        body == '{}'
            ? check(outcome).isA<DioException>()
            : check(outcome).isA<SyncTerminalException>();
      }
    });
  }
}
