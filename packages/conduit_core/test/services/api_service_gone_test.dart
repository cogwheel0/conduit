import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A proxy that answers for each deleted note with a page of its own, in front
/// of a server that says so when it is asked for its settings.
final class _Server implements HttpClientAdapter {
  /// Every request, in order; each question waits here for its answer.
  final asked = <String>[];
  final questions = <Completer<bool>>[];

  /// What the second try of a request gets.
  int second = 404;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    asked.add(path.split('/').lastWhere((part) => part != 'delete'));
    if (path == '/api/config') {
      final question = Completer<bool>();
      questions.add(question);
      return await question.future
          ? _json('{"status":true,"version":"0.14.2","features":{}}')
          : _page();
    }
    final again = asked.where((it) => it == asked.last).length > 1;
    return !again || second == 404 ? _page() : _json('true', second);
  }

  ResponseBody _json(String body, [int status = 200]) =>
      ResponseBody.fromString(
        body,
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );

  ResponseBody _page() => ResponseBody.fromString(
    '<html>Not found</html>',
    404,
    headers: {
      Headers.contentTypeHeader: ['text/html'],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  late _Server server;
  late ApiService api;

  setUp(() {
    server = _Server();
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Marsh',
        url: 'https://marsh.example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'invented-token',
    )..dio.httpClientAdapter = server;
  });
  tearDown(() => api.dispose());

  /// Lets everything go on until the server got [count] requests, and as far
  /// as it goes without another.
  Future<void> asked(int count) async {
    for (var turn = 0; turn < 200 && server.asked.length < count; turn++) {
      await pumpEventQueue();
    }
    await pumpEventQueue();
    check(server.asked).length.equals(count);
  }

  test('a question on its way counts for no 404 that comes after it, and those '
      'who wait share the next', () async {
    final first = api.deleteNoteRaw('one');
    await asked(2);
    check(server.asked).deepEquals(['one', 'config']);
    // The server was asked before these were answered.
    final others = [api.deleteNoteRaw('two'), api.deleteNoteRaw('three')];
    await asked(4);
    check(server.questions).length.equals(1);
    server.questions[0].complete(true);
    check(await first).isFalse();
    // The first one's second try, and one question for the two.
    await asked(6);
    check(server.asked.skip(4)).unorderedEquals(['one', 'config']);
    // The server was stopped in between.
    final waits = [for (final it in others) check(it).throws<DioException>()];
    server.questions[1].complete(false);
    await Future.wait(waits);
    await asked(6);
    // And the next one asks anew.
    final last = api.deleteNoteRaw('four');
    await asked(8);
    check(server.questions).length.equals(3);
    server.questions[2].complete(true);
    check(await last).isFalse();
  });

  test('what the second try gets is the answer', () async {
    server.second = 200;
    final deleted = api.deleteNoteRaw('one');
    await asked(2);
    server.questions.single.complete(true);
    check(await deleted).isTrue();

    server.second = 503;
    final failed = check(api.deleteNoteRaw('two')).throws<DioException>(
      (it) => it.has((e) => e.response?.statusCode, 'status').equals(503),
    );
    await asked(5);
    server.questions.last.complete(true);
    await failed;
  });
}
