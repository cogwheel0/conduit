import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Open WebUI refuses the lists of notes and channels in the same words to an
/// account that may not have them and to one whose session has ended: "401
/// Unauthorized". Only the first says that the account has none.
void main() {
  late ApiService api;
  late _Server server;

  setUp(() {
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'session-a',
    );
    api.dio.httpClientAdapter = server = _Server();
  });

  tearDown(() => api.dispose());

  const unauthorized = (401, '{"detail":"401 Unauthorized"}');
  for (final (name, read)
      in <(String, Future<(List<Object?>, bool)> Function())>[
        ('notes', () => api.getNotes()),
        ('channels', () => api.getChannels()),
      ]) {
    test('$name are off only for an account that may not have them', () async {
      for (final (what, list, session) in [
        ('no permission', unauthorized, (200, '{"id":"u1"}')),
        ('switched off', (403, '{"detail":"Feature is disabled"}'), null),
      ]) {
        server
          ..list = list
          ..session = session;
        check(because: what, (await read()).$2).isFalse();
      }
    });

    test('$name are not read while the session is refused, or the server '
        'can\'t be asked about it', () async {
      for (final (list, session) in [
        (unauthorized, unauthorized),
        (unauthorized, null),
        (unauthorized, (502, 'Bad gateway')),
        // A sign-in proxy's, in front of the server.
        ((401, 'Sign in'), unauthorized),
        ((403, 'Forbidden'), unauthorized),
      ]) {
        server
          ..list = list
          ..session = session;
        await check(because: '$list, $session', read()).throws<DioException>();
      }
    });
  }
}

/// Answers who is signed in with [session], everything else with [list]; null
/// is no answer.
final class _Server implements HttpClientAdapter {
  (int, String)? list;
  (int, String)? session;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final answer = options.uri.path.startsWith('/api/v1/auths')
        ? session
        : list;
    if (answer == null) throw const SocketException('No route to host');
    final (status, body) = answer;
    return ResponseBody.fromBytes(
      utf8.encode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [
          body.startsWith('{') ? Headers.jsonContentType : 'text/plain',
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
