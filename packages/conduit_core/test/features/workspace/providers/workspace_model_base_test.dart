import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Marsh',
  url: 'https://marsh.example.test',
);

/// A server that stops as a model is read, so that its proxy answers for it,
/// and is back for the update.
final class _Server implements HttpClientAdapter {
  final requests = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    return switch (path) {
      '/api/v1/models/model' ||
      '/api/config' => _answer('404 page not found', 404, 'text/plain'),
      '/api/v1/models/list' => _answer('{"items":[],"total":0}'),
      _ => _answer('{"id":"model-1","name":"Heron","user_id":"user-1"}'),
    };
  }

  ResponseBody _answer(
    String body, [
    int status = 200,
    String type = Headers.jsonContentType,
  ]) => ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: [type],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  test('a model whose base a proxy hides is not saved without it', () async {
    final server = _Server();
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
      authToken: 'invented-token',
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => _server),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        authTokenProvider3.overrideWithValue('invented-token'),
      ],
    );
    addTearDown(container.dispose);
    await container.read(workspaceModelsProvider.future);

    await check(
      container
          .read(workspaceModelsProvider.notifier)
          .updateItem(const WorkspaceModelForm(id: 'model-1', name: 'Heron')),
    ).throws<DioException>();

    check(server.requests).contains('GET /api/v1/models/model');
    check(server.requests.where((it) => it.contains('update'))).isEmpty();
  });
}
