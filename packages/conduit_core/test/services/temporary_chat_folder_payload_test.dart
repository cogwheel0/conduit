import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

final class _Version implements HttpClientAdapter {
  _Version(this.version);
  final String? version;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({'version': version}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  // An older server would hand the field to the model's provider.
  for (final (version, named) in [
    ('0.8.12', false),
    ('0.9.0', true),
    (null, false),
  ]) {
    test('${named ? 'names' : 'leaves out'} a temporary chat\'s folder on '
        '${version ?? 'a server of unknown version'}', () async {
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://server.example.test',
        ),
        workerManager: WorkerManager(),
      );
      api.dio.httpClientAdapter = _Version(version);
      if (version != null) await api.getBackendConfig();

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'model-1',
        messageId: 'assistant-1',
        sessionId: 'session',
        conversationId: 'local:chat',
        folderId: 'folder-1',
      );

      check(payload['folder_id']).equals(named ? 'folder-1' : null);
    });
  }
}
