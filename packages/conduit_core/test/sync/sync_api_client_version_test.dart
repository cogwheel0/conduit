import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A save that leaves messages out takes them from the chat on a server that
/// replaces it, so each push asks the server that answers now.
void main() {
  late AppDatabase db;
  late ApiService api;
  late _Server server;
  late ApiSyncApiClient client;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://example.com',
      ),
      workerManager: WorkerManager(),
      authToken: 'session-one',
    );
    api.dio.httpClientAdapter = server = _Server();
    client = ApiSyncApiClient(api, ownsDatabase: (_) => true);
    await api.getBackendConfig(withAudio: false);
    server.asked = 0;
  });

  test(
    'an older server at the same address is known by the next push',
    () async {
      final before = client.ownedBy(db)!;
      check(await before.keepsAnswersLeftOut()).isTrue();
      check(await before.keepsAnswersLeftOut()).isTrue();
      check(because: 'one push asks once', server.asked).equals(1);

      server.version = '0.11.3';
      check(await client.ownedBy(db)!.keepsAnswersLeftOut()).isFalse();
      server.version = '0.14.3-fork';
      check(await client.ownedBy(db)!.keepsAnswersLeftOut()).isFalse();
      server.version = '0.14.3';
      check(await client.ownedBy(db)!.keepsAnswersLeftOut()).isTrue();
    },
  );

  test('a server that cannot be reached leaves the push owed', () async {
    server.version = null;
    await check(client.ownedBy(db)!.keepsAnswersLeftOut())
        .throws<DioException>();
  });

  test('a push whose session was replaced asks nothing', () async {
    final push = client.ownedBy(db)!;
    api.updateAuthToken('session-two');
    await check(push.keepsAnswersLeftOut()).throws<DioException>();
    check(server.asked).equals(0);
  });
}

class _Server implements HttpClientAdapter {
  /// Null while it cannot be reached.
  String? version = '0.14.3';
  int asked = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final answers = version;
    if (answers == null) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'away',
      );
    }
    check(options.path).equals('/api/config');
    asked += 1;
    return ResponseBody.fromString(
      jsonEncode({'status': true, 'version': answers}),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
