import 'package:conduit_core/features/channels/providers/channel_posts.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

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
    posts++;
    Map<String, dynamic> stored() =>
        store(content, by: 'me', parentId: parentId, replyToId: replyToId);
    return onPost?.call(stored) ?? stored();
  }

  Future<List<Map<String, dynamic>>> _read(String? parentId) async {
    if (!readable) throw _failed(type: DioExceptionType.connectionError);
    return [
      for (final row in rows)
        if (row['parent_id'] == parentId) row,
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) => _read(null);

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) => _read(messageId);
}
