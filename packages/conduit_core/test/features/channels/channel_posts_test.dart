import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/features/channels/providers/channel_posts.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

void main() {
  late _Server server;
  late ChannelPosts posts;

  setUp(() {
    server = _Server()..store('ok', by: 'me');
    posts = ChannelPosts(
      server,
      userId: () => 'me',
      loaded: (_, _) => [
        for (final row in server.rows) ChannelMessage.fromJson(row),
      ],
    );
  });

  Future<ChannelMessage> post({String? parentId, String? replyToId}) =>
      posts.post('c1', content: 'ok', parentId: parentId, replyToId: replyToId);

  test('a refused post fails, and an older message with the same words is '
      'not taken for it', () async {
    server.onPost = (_) => throw _failed(status: 403);
    await expectLater(post(), throwsA(isA<DioException>()));
    server.onPost = null;
    expect((await post()).id, 'm2');
    expect(server.posts, 2);
  });

  for (final (name, failure) in [
    ('timed out', _failed(type: DioExceptionType.receiveTimeout)),
    ('was cut off', _failed(type: DioExceptionType.connectionError)),
    ('became a gateway error', _failed(status: 502)),
    ('was an error after storing it', _failed(status: 400)),
  ]) {
    test('a stored post whose answer $name is sent once', () async {
      server.onPost = (store) {
        store();
        throw failure;
      };
      expect((await post()).id, 'm2');
      expect(server.posts, 1);
    });
  }

  test('when nobody could say, the same words are looked for before they are '
      'sent again', () async {
    server
      ..onPost = (store) {
        store();
        throw _failed(type: DioExceptionType.connectionError);
      }
      ..readable = false;
    await expectLater(post(), throwsA(isA<DioException>()));
    // Still unreachable: not sent blind.
    await expectLater(post(), throwsA(isA<DioException>()));
    expect(server.posts, 1);
    server.readable = true;
    expect((await post()).id, 'm2');
    expect(server.posts, 1);
    // Settled: the same words again are a new message.
    server.onPost = null;
    expect((await post()).id, 'm3');
  });

  test("another reply's, thread's or person's words are not taken for the "
      'post', () async {
    server.onPost = (_) {
      server
        ..store('ok', by: 'someone')
        ..store('ok', by: 'me', replyToId: 'other');
      throw _failed(type: DioExceptionType.receiveTimeout);
    };
    await expectLater(post(replyToId: 'm1'), throwsA(isA<DioException>()));
    server.onPost = (store) {
      store();
      throw _failed(type: DioExceptionType.receiveTimeout);
    };
    expect((await post(parentId: 'm1')).parentId, 'm1');
  });

  test('a post that was stored but answered with an error is not sent again '
      'when the look for it failed too', () async {
    server
      ..onPost = (store) {
        store();
        throw _failed(status: 400);
      }
      ..readable = false;
    await expectLater(post(), throwsA(isA<DioException>()));
    server.readable = true;
    expect((await post()).id, 'm2');
    expect(server.posts, 1);
  });

  test('a stored post of files is not sent again while its files cannot be '
      'read, and does not hold back plain words', () async {
    Future<ChannelMessage> post(List<String> ids) => posts.post(
      'c1',
      content: '',
      files: [
        for (final id in ids) {'id': id},
      ],
    );
    server
      ..onPost = (_) {
        server.store('', by: 'me', files: ['f1']);
        throw _failed(type: DioExceptionType.receiveTimeout);
      }
      ..filesReadable = false;
    await expectLater(post(['f1']), throwsA(isA<DioException>()));
    await expectLater(post(['f1']), throwsStateError);
    expect(server.posts, 1);
    server.filesReadable = true;
    expect((await post(['f1'])).id, 'm2');
    expect(server.posts, 1);

    // The same words with files nobody could read are not a post without any.
    server
      ..onPost = (_) {
        server.store('ok', by: 'me', files: ['f2']);
        throw _failed(status: 403);
      }
      ..filesReadable = false;
    await expectLater(
      posts.post('c1', content: 'ok'),
      throwsA(isA<DioException>()),
    );
    server.onPost = null;
    expect((await posts.post('c1', content: 'ok')).id, 'm4');
  });

  test('two identical posts at once: one stored row answers for one', () async {
    // The channel as it was loaded: neither post is in it yet.
    final before = [ChannelMessage.fromJson(server.rows.single)];
    posts = ChannelPosts(server, userId: () => 'me', loaded: (_, _) => before);
    final first = Completer<void>();
    server.onPost = (store) {
      if (server.posts > 1) throw _failed(status: 403);
      return store();
    };
    server.hold = first.future;
    final sent = post();
    final refused = expectLater(post(), throwsA(isA<DioException>()));
    await pumpEventQueue();
    first.complete();
    expect((await sent).id, 'm2');
    await refused;
  });

  test('a stored post is found behind more newer messages than one page '
      'holds, and not sent again while they cannot all be read', () async {
    server
      ..onPost = (store) {
        store();
        throw _failed(type: DioExceptionType.connectionError);
      }
      ..readable = false;
    await expectLater(post(), throwsA(isA<DioException>()));
    for (var i = 0; i < 70; i++) {
      server.store('tide $i', by: 'someone');
    }
    server
      ..readable = true
      ..readablePages = 1;
    await expectLater(post(), throwsA(isA<DioException>()));
    server.readablePages = 2;
    expect((await post()).id, 'm2');
    expect(server.posts, 1);
  });

  test(
    'a message deleted while the pages are read hides no stored post',
    () async {
      server
        ..onPost = (store) {
          store();
          throw _failed(type: DioExceptionType.connectionError);
        }
        ..readable = false;
      await expectLater(post(), throwsA(isA<DioException>()));
      // The stored post is the first of the second page, then the last of the
      // first one.
      for (var i = 0; i < 50; i++) {
        server.store('tide $i', by: 'someone');
      }
      server
        ..readable = true
        ..afterRead = () {
          server
            ..afterRead = null
            ..rows.removeAt(0);
        };
      await expectLater(post(), throwsStateError);
      expect((await post()).id, 'm2');
      expect(server.posts, 1);
    },
  );

  test('a look ends after ten seconds, whatever its pages take, and then '
      'nothing is known', () {
    onFakeTime(() async {
      server
        ..readTime = const Duration(seconds: 6)
        ..onPost = (store) {
          store();
          for (var i = 0; i < 50; i++) {
            server.store('tide $i', by: 'someone');
          }
          throw _failed(status: 400);
        };
      await expectLater(post(), throwsA(isA<DioException>()));
      server.readTime = null;
      expect((await post()).id, 'm2');
      expect(server.posts, 1);
    });
  });

  test('Retry finds a post of files whose answer was lost, though the list says '
      'only that a message has data', () async {
    final wire = _Wire();
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 's',
        name: 'S',
        url: 'https://example.com',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    )..dio.httpClientAdapter = wire;
    addTearDown(api.dispose);
    final posts = ChannelPosts(api, userId: () => 'me', loaded: (_, _) => []);
    Future<ChannelMessage> post() => posts.post(
      'c1',
      content: '',
      files: [
        {'id': 'f2'},
      ],
      tempId: 'sending-1',
    );
    await expectLater(post(), throwsA(isA<DioException>()));
    wire.reachable = true;
    expect((await post()).id, 'm2');
    expect(wire.asked.where((path) => path == '/post'), hasLength(1));
  });

  test('a stored post of files is known by its files', () async {
    server.onPost = (_) {
      server
        ..store('', by: 'me', files: ['f1'])
        ..store('', by: 'me', files: ['f2']);
      throw _failed(type: DioExceptionType.receiveTimeout);
    };
    final sent = await posts.post(
      'c1',
      content: '',
      files: [
        {'id': 'f1'},
      ],
    );
    expect(sent.id, 'm2');
  });
}

/// Open WebUI's channel routes, on the wire: a list says of a message only that
/// it has data.
final class _Wire implements HttpClientAdapter {
  final asked = <String>[];
  var posted = false;
  var reachable = true;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.path.split('/c1/messages').last;
    asked.add(path);
    if (path == '/post') {
      posted = true;
      reachable = false;
    }
    if (!reachable) throw _failed(type: DioExceptionType.connectionError);
    Map<String, Object?> row(String id, int at) => {
      'id': id,
      'user_id': 'me',
      'content': '',
      'created_at': at,
      'data': true,
    };
    return ResponseBody.fromString(
      jsonEncode(switch (path) {
        '/m3/data' => {
          'files': [
            {'id': 'f3'},
          ],
        },
        '/m2/data' => {
          'files': [
            {'id': 'f2'},
          ],
        },
        _ => [
          if (posted) ...[row('m3', 3), row('m2', 2)],
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

DioException _failed({
  int? status,
  DioExceptionType type = DioExceptionType.badResponse,
}) {
  final request = RequestOptions(path: '/post');
  return DioException(
    requestOptions: request,
    type: type,
    response: status == null
        ? null
        : Response<Object?>(requestOptions: request, statusCode: status),
  );
}

class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 's',
          name: 'S',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final rows = <Map<String, dynamic>>[];
  var posts = 0;
  var readable = true;
  int? readablePages;

  /// How long each page takes, and what happens once one was read.
  Duration? readTime;
  void Function()? afterRead;

  /// While false a row only says that it has files, as the list does.
  var filesReadable = true;

  /// Each post waits for it before it is taken.
  Future<void>? hold;
  Map<String, dynamic> Function(Map<String, dynamic> Function() store)? onPost;

  Map<String, dynamic> store(
    String content, {
    required String by,
    String? parentId,
    String? replyToId,
    List<String> files = const [],
  }) {
    final row = <String, dynamic>{
      'id': 'm${rows.length + 1}',
      'user_id': by,
      'content': content,
      'parent_id': parentId,
      'reply_to_id': replyToId,
      'created_at': rows.length + 1,
      if (files.isNotEmpty)
        'data': {
          'files': [
            for (final id in files) {'id': id},
          ],
        },
    };
    rows.insert(0, row);
    return row;
  }

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    await hold;
    posts++;
    Map<String, dynamic> stored() =>
        store(content, by: 'me', parentId: parentId, replyToId: replyToId);
    return onPost?.call(stored) ?? stored();
  }

  Future<List<Map<String, dynamic>>> _read(
    String? parentId,
    int skip,
    int limit,
  ) async {
    if (readTime case final time?) await Future<void>.delayed(time);
    if (!readable || (skip + 1) ~/ limit >= (readablePages ?? 100)) {
      throw _failed(type: DioExceptionType.connectionError);
    }
    final page = rows
        .where((row) => row['parent_id'] == parentId)
        .skip(skip)
        .take(limit)
        .map(
          (row) => filesReadable || row['data'] == null
              ? row
              : {...row, 'data': true},
        )
        .toList();
    afterRead?.call();
    return page;
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) => _read(null, skip, limit);

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) => _read(messageId, skip, limit);
}
