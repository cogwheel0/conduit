import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  for (final (id, declares, refuses) in [
    ('gpt-5', true, false),
    ('plain-model', false, false),
    // Lists the parameter among those it takes, and refuses it.
    ('two-minded', true, true),
  ]) {
    for (final params in <Map<String, dynamic>>[
      {},
      {'reasoning_effort': null},
      {'reasoning_effort': 'low'},
    ]) {
      for (final pick in [kAutomaticReasoningEffort, 'high']) {
        test('$id in a chat saving $params, picked $pick: the effort shown is '
            'the one the request has', () async {
          final item = <String, dynamic>{
            'id': id,
            'name': id,
            if (refuses) ...{
              'supported_parameters': ['reasoning_effort'],
              'capabilities': {'reasoning_effort': false},
            },
          };
          final model = Model.fromJson(item);
          check(model.advertisesReasoningEffort).equals(declares);
          check(model.explicitlyRejectsReasoningEffort).equals(refuses);
          final sent = await _sent(item, params, pick);
          check(reasoningEffortSent(model, chatParams: params, pick: pick))
              .equals(sent ?? kAutomaticReasoningEffort);
        });
      }
    }
  }
}

Future<String?> _sent(
  Map<String, dynamic> model,
  Map<String, dynamic> chatParams,
  String pick,
) async {
  final workers = WorkerManager();
  addTearDown(workers.dispose);
  final adapter = _Adapter();
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'test',
      name: 'Test Server',
      url: 'http://localhost:9999',
    ),
    workerManager: workers,
  );
  api.dio.httpClientAdapter = adapter;
  api.dio.interceptors.clear();
  await api.sendMessageSession(
    messages: const [
      {'role': 'user', 'content': 'hi'},
    ],
    model: model['id'] as String,
    modelItem: model,
    chatParams: chatParams,
    reasoningEffort: pick,
  );
  final body = adapter.asked!.data as Map<String, dynamic>;
  return (body['params'] as Map)['reasoning_effort'] as String?;
}

final class _Adapter implements HttpClientAdapter {
  RequestOptions? asked;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked = options;
    return ResponseBody.fromString(
      jsonEncode({'task_id': 'task-1', 'status': true}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
