import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show ApiSyncApiClient, ChatSeemsGone, saysChatIsGone;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A proxy that answers for whatever is gone with a page of its own, in front
/// of a server that says so when it is asked for its settings.
final class _Server implements HttpClientAdapter {
  /// Every request, in order; each question waits here for its answer.
  final asked = <String>[];
  final questions = <Completer<bool>>[];

  final methods = <String>[];

  /// What each request was signed in with.
  final tokens = <Object?>[];

  /// The folder of each chat that was to be made.
  final folders = <String?>[];

  /// Completes as the next request arrives.
  var next = Completer<void>();

  /// What the server answers for what is gone, and its reason, if the proxy
  /// lets that through.
  int status = 404;
  String? reason;

  /// Whether the account may write to the folder there is; null for none.
  bool? folderWrites;

  /// What the second try of a request gets.
  int second = 404;

  /// Runs as a request arrives, before its answer.
  void Function()? meanwhile;

  /// What the reads of a chat get, one after the other, the last one again
  /// and again, and whether in the server's words. The questions between them
  /// are all answered then.
  List<({int status, bool own})>? reads;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    tokens.add(options.headers['Authorization']);
    methods.add(options.method);
    asked.add(
      path.split('/').lastWhere((part) => part != 'delete' && part != 'update'),
    );
    next.complete();
    next = Completer<void>();
    meanwhile?.call();
    final question = Completer<bool>();
    if (path == '/api/config' || path == '/api/v1/chats/pinned') {
      questions.add(question);
      if (reads != null) question.complete(true);
      return !await question.future
          ? _page()
          : _json(
              path == '/api/config'
                  ? '{"status":true,"version":"0.14.2","features":{}}'
                  : '[]',
            );
    }
    if (reads case final reads?) {
      final read = reads.length > 1 ? reads.removeAt(0) : reads.single;
      status = read.status;
      reason = !read.own
          ? null
          : status == 401
          ? "We could not find what you're looking for :/"
          : 'Not Found';
      return _page();
    }
    if (path.startsWith('/api/v1/folders/') && folderWrites != null) {
      return _json('{"id":"f1","write_access":$folderWrites}');
    }
    if (path == '/api/v1/chats/new') {
      folders.add((options.data as Map)['folder_id'] as String?);
      if (folders.last == null) {
        return _json('{"id":"made","title":"Reeds","chat":{"title":"Reeds"}}');
      }
    }
    final again = asked.where((it) => it == asked.last).length > 1;
    return !again || second == 404
        ? _page()
        : _json(path.contains('/notes/') ? '{"id":"one"}' : 'true', second);
  }

  ResponseBody _json(String body, [int status = 200]) =>
      ResponseBody.fromString(
        body,
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );

  ResponseBody _page() => reason != null
      ? _json('{"detail":"$reason"}', status)
      : ResponseBody.fromString(
          '<html>Not found</html>',
          status,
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
    final first = api.feedbackExists('one');
    await asked(2);
    check(server.asked).deepEquals(['one', 'config']);
    // The server was asked before these were answered.
    final others = [api.feedbackExists('two'), api.feedbackExists('three')];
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
    final last = api.feedbackExists('four');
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
    final deleted = check(api.feedbackExists('one'))
        .throws<DioException>(saysNothing);
    await asked(2);
    server.questions[0].complete(true);
    await asked(4);
    check(server.asked).deepEquals(['one', 'config', 'one', 'config']);
    server.questions[1].complete(false);
    await deleted;
  });

  test('nothing is sent again as another account', () async {
    final deleted = check(api.feedbackExists('one'))
        .throws<DioException>(saysNothing);
    await asked(2);
    api.updateAuthToken('another-invented-token');
    server.questions.single.complete(true);
    await deleted;
    await asked(2);
  });

  for (final (what, status, read)
      in <(String, int, Future<Object?> Function())>[
        ('a 404', 404, () => api.feedbackExists('one')),
        ("a chat's 401", 401, () => api.getChatRaw('one')),
      ]) {
    test('$what that comes back to another account asks nothing', () async {
      server
        ..status = status
        ..meanwhile = () => api.updateAuthToken('another-invented-token');
      await check(read()).throws<DioException>(saysNothing);
      await pumpEventQueue();
      check(server.asked).deepEquals(['one']);
      check(server.tokens).deepEquals(['Bearer invented-token']);
    });
  }

  test('what a second try leaves running is not held to its account', () async {
    final later = Completer<void>();
    var tries = 0;
    Future<void>? left;
    final sent = check(
      api.sureOf404(() {
        if (++tries == 2) {
          left = later.future.then((_) => api.feedbackExists('later'));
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
    'whether a rating is there': (
      () => api.feedbackExists('one'),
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

  group('a chat read with 401', () {
    setUp(() => server.status = 401);

    /// Reads it; [says] whether the chat is gone.
    Future<void> read({required bool says}) => check(api.getChatRaw('one'))
        .throws<DioException>(
          (it) => it
              .has((it) => saysChatIsGone(it.response), 'says it is gone')
              .equals(says),
        );

    test(
      'is gone when others are shown before and after a second try',
      () async {
        final gone = read(says: true);
        await asked(2);
        check(server.asked).deepEquals(['one', 'pinned']);
        server.questions[0].complete(true);
        await asked(4);
        check(server.asked.skip(2)).deepEquals(['one', 'pinned']);
        server.questions[1].complete(true);
        await gone;
      },
    );

    test('says nothing when others are no longer shown after it', () async {
      final waits = read(says: false);
      await asked(2);
      server.questions[0].complete(true);
      await asked(4);
      server.questions[1].complete(false);
      await waits;
    });

    test('says nothing when others are shown to another account', () async {
      final waits = read(says: false);
      await asked(2);
      server.questions[0].complete(true);
      await asked(4);
      api.updateAuthToken('another-invented-token');
      server.questions[1].complete(true);
      await waits;
    });

    test('goes by no answer that was on its way before', () async {
      final earlier = api.getPinnedChatListRaw();
      await asked(1);
      final waits = read(says: false);
      await asked(3);
      check(server.asked).deepEquals(['pinned', 'one', 'pinned']);
      server.questions[0].complete(true);
      await earlier;
      await asked(3);
      server.questions[1].complete(false);
      await waits;
    });

    test('is gone, too, when the session is renewed meanwhile', () async {
      String token(int issued) {
        String part(Object it) =>
            base64Url.encode(utf8.encode(jsonEncode(it))).replaceAll('=', '');
        return '${part({'alg': 'HS256'})}.${part({'id': 'ada', 'sid': 'session-1', 'typ': 'session', 'iat': issued, 'exp': issued + 900})}.sig';
      }

      api.updateAuthToken(token(1));
      final gone = read(says: true);
      await asked(2);
      api.updateAuthToken(token(2));
      server.questions[0].complete(true);
      await asked(4);
      api.updateAuthToken(token(3));
      server.questions[1].complete(true);
      await gone;
      check(server.tokens.toSet())
          .deepEquals({'Bearer ${token(1)}', 'Bearer ${token(2)}'});
    });

    test('is gone for certain only in the words of the server, whatever a '
        'proxy makes of the reads', () async {
      Future<String> says(List<({int status, bool own})> reads) async {
        server.reads = [...reads];
        try {
          return await ApiSyncApiClient(
                api,
                ownsDatabase: (_) => true,
              ).probeChatExists('one')
              ? 'there'
              : 'gone';
        } on ChatSeemsGone {
          return 'seems gone';
        } on DioException catch (error) {
          return '${error.response?.statusCode}';
        }
      }

      const answers = {
        "proxy's 401": (status: 401, own: false),
        "proxy's 404": (status: 404, own: false),
        "server's 401": (status: 401, own: true),
        "server's 404": (status: 404, own: true),
      };
      for (final MapEntry(key: one, value: first) in answers.entries) {
        for (final MapEntry(key: two, value: second) in answers.entries) {
          check(
            because: '$one, then $two',
            await says([first, second]),
          ).equals(first.own || second.own ? 'gone' : 'seems gone');
        }
      }
    });

    test('asks nothing when the server gives its own reason', () async {
      server.reason = '401 Unauthorized';
      await read(says: false);
      check(server.asked).deepEquals(['one']);
    });
  });

  /// The same of what changes something: it goes out once.
  final writes = <String, (Future<Object?> Function(), void Function(Object?))>{
    'a rating changed': (
      () => api.updateFeedback('one', const {}),
      (it) => check(it).isNull(),
    ),
    'a rating taken back': (
      () => api.deleteFeedback('one'),
      (it) => check(it).equals(false),
    ),
    'a deleted note': (
      () => api.deleteNoteRaw('one'),
      (it) => check(it).equals(false),
    ),
    'a changed note': (
      () => api.updateNoteRaw('one', const {}),
      (it) => check(it).isNull(),
    ),
  };
  for (final MapEntry(key: what, value: (write, isGone)) in writes.entries) {
    test('$what: read twice, and gone, behind a proxy with a page of its '
        'own', () async {
      final sent = write();
      await asked(3);
      server.questions[0].complete(true);
      await asked(5);
      check(server.methods.skip(1).toSet()).deepEquals({'GET'});
      server.questions[1].complete(true);
      isGone(await sent);
    });

    test('$what: a stopped server has not said that it is gone', () async {
      final sent = check(write()).throws<DioException>(saysNothing);
      await asked(3);
      server.questions.single.complete(false);
      await sent;
      await asked(3);
    });

    test('$what: still there, it is no second time sent', () async {
      server.second = 200;
      final sent = check(write()).throws<DioException>(saysNothing);
      await sent;
      check(server.methods.skip(1)).deepEquals(['GET']);
    });

    test('$what: read as no other account that signs in just then', () async {
      var tries = 0;
      api.dio.interceptors.insert(
        0,
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (++tries == 2) api.updateAuthToken('another-invented-token');
            handler.next(options);
          },
        ),
      );
      await check(write()).throws<DioException>(saysNothing);
      await asked(1);
      check(tries).equals(2);
    });
  }

  // Open WebUI answers a move there with 404, as for a folder that is gone.
  test('a move into a folder the account may only read is over', () async {
    server.folderWrites = false;
    check(await api.moveChatToFolderRaw('one', 'f1')).isNull();

    server.folderWrites = true;
    await check(api.moveChatToFolderRaw('two', 'f1'))
        .throws<DioException>(saysNothing);
  });

  test('what the second try gets is the answer', () async {
    server.second = 200;
    final deleted = api.feedbackExists('one');
    await asked(2);
    server.questions.single.complete(true);
    check(await deleted).isTrue();

    server.second = 503;
    final failed = check(api.feedbackExists('two')).throws<DioException>(
      (it) => it.has((e) => e.response?.statusCode, 'status').equals(503),
    );
    await asked(5);
    server.questions.last.complete(true);
    await failed;
  });
}
