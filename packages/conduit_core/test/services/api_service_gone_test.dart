import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A proxy that answers for whatever is gone with a page of its own, in front
/// of a server that says so when it is asked for its settings.
final class _Server implements HttpClientAdapter {
  /// Every request, in order; each question waits here for its answer.
  final asked = <String>[];
  final questions = <Completer<bool>>[];

  /// The folder of each chat that was to be made.
  final folders = <String?>[];

  /// Completes as the next request arrives.
  var next = Completer<void>();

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
    next.complete();
    next = Completer<void>();
    if (path == '/api/config') {
      final question = Completer<bool>();
      questions.add(question);
      return await question.future
          ? _json('{"status":true,"version":"0.14.2","features":{}}')
          : _page();
    }
    if (path == '/api/v1/chats/new') {
      folders.add((options.data as Map)['folder_id'] as String?);
      if (folders.last == null) {
        return _json('{"id":"made","title":"Reeds","chat":{"title":"Reeds"}}');
      }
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
    while (server.asked.length < count) {
      await server.next.future;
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
    // The first one's second try, and one question for the two.
    await asked(6);
    check(server.asked.skip(4)).unorderedEquals(['one', 'config']);
    // The server was stopped in between.
    final waits = [for (final it in others) check(it).throws<DioException>()];
    server.questions[1].complete(false);
    await Future.wait(waits);
    // Nor does that answer count for the second try, which came after it was
    // asked for.
    await asked(7);
    server.questions[2].complete(true);
    check(await first).isFalse();
    // And the next one asks anew.
    final last = api.deleteNoteRaw('four');
    await asked(9);
    server.questions[3].complete(true);
    await asked(11);
    server.questions[4].complete(true);
    check(await last).isFalse();
  });

  /// [error] is no word of the server's that something is gone.
  void saysNothing(Subject<DioException> error) => error
      .has((it) => isOpenWebUiError(it.response), 'is the server\'s')
      .isFalse();

  test('a server that stops before the second try has not said that something '
      'is gone', () async {
    final deleted = check(api.deleteNoteRaw('one'))
        .throws<DioException>(saysNothing);
    await asked(2);
    server.questions[0].complete(true);
    await asked(4);
    check(server.asked).deepEquals(['one', 'config', 'one', 'config']);
    server.questions[1].complete(false);
    await deleted;
  });

  test('nothing is sent again as another account', () async {
    final deleted = check(api.deleteNoteRaw('one'))
        .throws<DioException>(saysNothing);
    await asked(2);
    api.updateAuthToken('another-invented-token');
    server.questions.single.complete(true);
    await deleted;
    await asked(2);
  });

  test('what a second try leaves running is not held to its account', () async {
    final later = Completer<void>();
    var tries = 0;
    Future<void>? left;
    final sent = check(
      api.sureOf404(() {
        if (++tries == 2) {
          left = later.future.then((_) => api.deleteNoteRaw('later'));
        }
        return api.dio.get<dynamic>('/one');
      }),
    ).throws<DioException>();
    await asked(2);
    server.questions[0].complete(true);
    await asked(4);
    server.questions[1].complete(true);
    await sent;

    api.updateAuthToken('another-invented-token');
    server.second = 200;
    later.complete();
    await asked(6);
    server.questions[2].complete(true);
    await left;
  });

  /// What each of these gives when what it names is gone.
  final gone = <String, (Future<Object?> Function(), void Function(Object?))>{
    'a rating changed': (
      () => api.updateFeedback('one', const {}),
      (it) => check(it).isNull(),
    ),
    'whether a rating is there': (
      () => api.feedbackExists('one'),
      (it) => check(it).equals(false),
    ),
    'a rating taken back': (
      () => api.deleteFeedback('one'),
      (it) => check(it).equals(false),
    ),
    'the folders others share': (
      () => api.getSharedFolders(),
      (it) => check(it).isA<List<Object?>>().isEmpty(),
    ),
    'a new chat in a folder': (
      () => api.createConversation(
        title: 'Reeds',
        messages: const [],
        folderId: 'folder-1',
      ),
      (it) {
        check(it).isA<Conversation>().has((it) => it.id, 'id').equals('made');
        check(server.folders).deepEquals(['folder-1', 'folder-1', null]);
      },
    ),
  };
  for (final MapEntry(key: what, value: (send, isGone)) in gone.entries) {
    test('$what: the second try goes out as no other account that signs in '
        'just then', () async {
      var tries = 0;
      // Dio lets time pass between a request's start and its sign-in.
      api.dio.interceptors.insert(
        0,
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path != '/api/config' && ++tries == 2) {
              api.updateAuthToken('another-invented-token');
            }
            handler.next(options);
          },
        ),
      );
      final sent = check(send()).throws<DioException>(saysNothing);
      await asked(2);
      server.questions.single.complete(true);
      await asked(2);
      await sent;
      check(tries).equals(2);
    });

    test('$what: a stopped server has not said that it is gone', () async {
      final sent = check(send()).throws<DioException>(saysNothing);
      await asked(2);
      server.questions.single.complete(false);
      await sent;
      await asked(2);
    });

    test('$what: gone, behind a proxy with a page of its own', () async {
      final sent = send();
      await asked(2);
      server.questions[0].complete(true);
      await asked(4);
      server.questions[1].complete(true);
      isGone(await sent);
    });
  }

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
