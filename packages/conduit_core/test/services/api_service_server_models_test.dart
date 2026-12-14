import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A server whose `/api/models` answers 200 with [body].
final class _Server implements HttpClientAdapter {
  _Server(this.body);

  final Object body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    if (options.path != '/api/models') {
      throw StateError('unexpected ${options.path}');
    }
    return ResponseBody.fromBytes(
      utf8.encode(jsonEncode(body)),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A server whose `/api/v1/models/model` answers [status] with [body].
final class _Record implements HttpClientAdapter {
  _Record(this.status, this.body);

  final int status;
  final Object? body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    if (options.path != '/api/v1/models/model') {
      throw StateError('unexpected ${options.path}');
    }
    return ResponseBody.fromBytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

ApiService _api(HttpClientAdapter server) {
  final workerManager = WorkerManager();
  addTearDown(workerManager.dispose);
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'bench',
      name: 'Bench',
      url: 'http://localhost:9999',
    ),
    workerManager: workerManager,
  );
  addTearDown(api.dispose);
  api.dio.httpClientAdapter = server;
  api.dio.interceptors.clear();
  return api;
}

void main() {
  // A model's record: no record is a 404, as for a base model; anything
  // else that is not the record is one that could not be read.
  for (final (name, status, body, expected) in <(String, int, Object, String?)>[
    ('a record', 200, {'id': 'model-lark'}, 'model-lark'),
    ('no record', 404, {'detail': 'Not found'}, null),
  ]) {
    test('a model\'s record read from $name', () async {
      final record = await _api(_Record(status, body)).getModelRecord('lark');
      check(record?['id']).equals(expected);
    });
  }
  for (final (name, status, body) in <(String, int, Object?)>[
    ('a sign-in that has run out', 401, {'detail': 'Not authenticated'}),
    ('an answer with no body', 200, null),
    ('a server error', 500, {'detail': 'busy'}),
    ('an answer that is not a record', 200, ['model-lark']),
  ]) {
    test('a model\'s record is not read from $name', () async {
      await check(_api(_Record(status, body)).getModelRecord('lark'))
          .throws<Object>();
    });
  }

  // The Admin Panel's model lists take only a model list as the server's
  // models: anything else is not a server with none.
  for (final (name, body, expected) in <(String, Object, List<String>?)>[
    (
      'a model list, a hidden model included',
      {
        'data': [
          {'id': 'model-lark', 'name': 'Lark'},
          {
            'id': 'model-wren',
            'name': 'Wren',
            'info': {
              'meta': {'hidden': true},
            },
          },
        ],
      },
      ['model-lark', 'model-wren'],
    ),
    ('an empty model list', {'data': <Object>[]}, <String>[]),
    ('an answer with no model list', {'detail': 'busy'}, null),
  ]) {
    test('the server models read from $name', () async {
      final workerManager = WorkerManager();
      addTearDown(workerManager.dispose);
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'bench',
          name: 'Bench',
          url: 'http://localhost:9999',
        ),
        workerManager: workerManager,
      );
      addTearDown(api.dispose);
      api.dio.httpClientAdapter = _Server(body);
      api.dio.interceptors.clear();
      final read = api.getServerModels(authSnapshot: api.captureAuthSnapshot());
      if (expected == null) {
        await check(read).throws<FormatException>();
      } else {
        check((await read).map((m) => m.id)).deepEquals(expected);
      }
    });
  }
}
