// A message shows as it is sent, and the server's copy takes its place once,
// whichever of the answer, the socket's event and a page read brings it.
import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ada = User(
  id: 'ada',
  username: 'ada',
  email: 'a@x',
  role: 'user',
  profileImage: '/api/v1/users/ada/profile/image',
);

typedef _Post = ({
  String tempId,
  Map<String, dynamic> body,
  Completer<Map<String, dynamic>> answer,
});

final class _Server implements ApiService {
  /// Newest first, as the server gives them.
  final rows = <Map<String, dynamic>>[];
  final posts = <_Post>[];
  var readable = true;

  /// Holds the reads, when set.
  Completer<void>? gate;
  var _at = 10;

  Map<String, dynamic> store(
    String content, {
    String by = 'ada',
    String? parentId,
  }) {
    final row = <String, dynamic>{
      'id': 'm${++_at}',
      'channel_id': 'c',
      'user_id': by,
      'user': {'id': by, 'name': by, 'role': 'user'},
      'content': content,
      'parent_id': parentId,
      'created_at': _at,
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
  }) {
    final post = (
      tempId: tempId!,
      body: {'content': content, 'parent_id': parentId},
      answer: Completer<Map<String, dynamic>>(),
    );
    posts.add(post);
    return post.answer.future;
  }

  Future<List<Map<String, dynamic>>> _read(String? parentId) async {
    await gate?.future;
    if (!readable) throw _lost;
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

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _lost = DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.connectionError,
);
final _refused = DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.badResponse,
  response: Response(requestOptions: RequestOptions(), statusCode: 403),
);

final class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();
  void next() => state = Object();
}

final _epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);

class _CapturingSocket implements SocketService {
  SocketChannelEventHandler? _handler;

  void deliver(Map<String, dynamic> event) => _handler?.call(event, null);

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    _handler = handler;
    return SocketEventSubscription(() => _handler = null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late _Server server;
  late _CapturingSocket socket;
  late ProviderContainer container;

  ChannelSends sends() => container.read(channelSendsProvider.notifier);
  List<ChannelMessage> held(String? parentId) => parentId == null
      ? container.read(channelMessagesProvider('c')).requireValue
      : container.read(threadMessagesProvider('c', parentId)).requireValue;

  /// What is shown, oldest first: `…` marks one on its way, `!` one not sent.
  List<String> shown([String? parentId]) => [
    for (final message in withChannelSends(
      held(parentId),
      container
          .read(channelSendsProvider)
          .where((send) => send.parentId == parentId),
    ).reversed)
      '${message.content}${switch (container.read(channelSendsProvider).where((s) => s.id == message.id).firstOrNull) {
        null => '',
        ChannelSend(failed: true) => '!',
        _ => '…',
      }}',
  ];

  void inChannel(
    void Function(FakeAsync async) body, {
    bool readable = true,
  }) => fakeAsync((async) {
    server = _Server()
      ..readable = readable
      ..store('Hello', by: 'bea')
      ..store('ok');
    socket = _CapturingSocket();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        socketServiceProvider.overrideWithValue(socket),
        channelsListProvider.overrideWith(_NoChannels.new),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epoch),
        ),
        currentUserProvider2.overrideWithValue(_ada),
      ],
    );
    container
      ..listen(channelSocketHandlerProvider, (_, _) {})
      ..listen(channelMessagesProvider('c'), (_, _) {})
      ..listen(threadMessagesProvider('c', 'm11'), (_, _) {})
      ..listen(channelSendsProvider, (_, _) {});
    container.read(channelSocketHandlerProvider.notifier).subscribe('c');
    async.elapse(const Duration(seconds: 1));
    body(async);
    container.dispose();
  });

  (List<ChannelMessage>, List<Object>) send(
    String content, {
    String? parentId,
  }) {
    final (sent, failed) = (<ChannelMessage>[], <Object>[]);
    unawaited(
      sends()
          .send('c', content: content, parentId: parentId)
          .sent
          .then(sent.add, onError: failed.add),
    );
    return (sent, failed);
  }

  void event(_Post? post, Map<String, dynamic> row, {bool named = true}) =>
      socket.deliver({
        'channel_id': 'c',
        'message_id': row['id'],
        'data': {
          'type': 'message',
          'data': {'temp_id': named ? post?.tempId : null, ...row},
        },
      });

  test("its sender is drawn as in the person's stored messages, on its way and "
      'once it is there', () {
    inChannel((async) {
      (String?, String?) sender(ChannelMessage message) =>
          (message.userName, message.userProfileImage);
      final stored = sender(held(null).first);
      expect(stored, ('ada', null));
      for (final again in [false, true]) {
        final (sent, _) = send('Tides');
        async.flushMicrotasks();
        final sending = container.read(channelSendsProvider).single;
        expect(sender(sending.message), stored);
        if (again) {
          server.posts.last.answer.completeError(_refused);
          async.flushMicrotasks();
          unawaited(sends().again(sending.id).then(sent.add));
          async.elapse(const Duration(seconds: 1));
        }
        // The server answers with the bare row.
        server.posts.last.answer.complete(
          {...server.store('Tides')}..remove('user'),
        );
        async.flushMicrotasks();
        expect(container.read(channelSendsProvider), isEmpty);
        expect(held(null).first.content, 'Tides');
        expect(sender(held(null).first), stored);
        // Who sent it shows what it gets.
        expect(sender(sent.single), stored, reason: 'again: $again');
      }
    });
  });

  for (final parentId in [null, 'm11']) {
    final place = parentId == null ? 'a channel' : 'a thread';
    final before = parentId == null ? ['Hello', 'ok'] : <String>[];

    for (final (name, comes)
        in <(String, List<void Function(_Post, Map<String, dynamic>)>)>[
          ('the answer', [(post, row) => post.answer.complete(row)]),
          ('the event', [(post, row) => event(post, row)]),
          (
            'the answer, then the event',
            [
              (post, row) => post.answer.complete(row),
              (post, row) => event(post, row),
            ],
          ),
          (
            'the event, then the answer',
            [
              (post, row) => event(post, row),
              (post, row) => post.answer.complete(row),
            ],
          ),
          (
            'the event, though the answer is lost',
            [
              (post, row) => event(post, row),
              (post, row) => post.answer.completeError(_lost),
            ],
          ),
          (
            'a page, then the answer',
            [
              (post, row) {
                container
                  ..invalidate(channelMessagesProvider)
                  ..invalidate(threadMessagesProvider);
              },
              (post, row) => post.answer.complete(row),
            ],
          ),
        ]) {
      test('in $place the message shows once, also when $name brings it', () {
        inChannel((async) {
          final (sent, failed) = send('ok', parentId: parentId);
          expect(shown(parentId), [...before, 'ok…']);
          async.flushMicrotasks();
          final post = server.posts.single;
          final row = server.store('ok', parentId: parentId);
          for (final come in comes) {
            come(post, row);
            async.elapse(const Duration(seconds: 1));
            expect(shown(parentId), [...before, 'ok']);
          }
          expect(container.read(channelSendsProvider), isEmpty);
          expect(sent.single.id, row['id']);
          expect(failed, isEmpty);
          expect(server.posts, hasLength(1));
        });
      });
    }
  }

  for (final (name, comes)
      in <(String, void Function(_Post, Map<String, dynamic>))>[
        ('its event', (post, row) => event(post, row)),
        (
          'a page',
          (post, row) => container.invalidate(channelMessagesProvider),
        ),
        ('Retry', (post, row) => unawaited(sends().again(post.tempId))),
      ]) {
    test('one said not to be sent becomes the message $name finds', () {
      inChannel((async) {
        final (_, failed) = send('ok');
        async.flushMicrotasks();
        final post = server.posts.single;
        final row = server.store('ok');
        server.readable = false;
        post.answer.completeError(_lost);
        async.elapse(const Duration(minutes: 1));
        expect(shown(), ['Hello', 'ok', 'ok!']);
        expect(failed, hasLength(1));

        server.readable = true;
        comes(post, row);
        async.elapse(const Duration(seconds: 1));
        expect(shown(), ['Hello', 'ok', 'ok']);
        expect(container.read(channelSendsProvider), isEmpty);
        expect(server.posts, hasLength(1));
      });
    });
  }

  for (final (order, failure, waits) in [
    ('while Retry looks for it', _lost, false),
    ('while Retry waits for the message before it', _lost, true),
    ('once refused, while Retry waits for the one before it', _refused, true),
  ]) {
    test('one that the socket brings $order is not sent a second time', () {
      inChannel((async) {
        send('ok');
        async.flushMicrotasks();
        final post = server.posts.single;
        // Not there yet as it is looked for.
        server.readable = failure == _refused;
        post.answer.completeError(failure);
        async.elapse(const Duration(minutes: 1));
        expect(shown(), ['Hello', 'ok', 'ok!']);
        final row = server.store('ok');
        server.readable = true;

        final looks = Completer<void>();
        if (waits) {
          send('Two');
          async.flushMicrotasks();
        } else {
          server.gate = looks;
        }
        final found = <ChannelMessage>[];
        unawaited(sends().again(post.tempId).then(found.add));
        async.flushMicrotasks();
        event(post, row);
        async.flushMicrotasks();
        waits
            ? server.posts.last.answer.complete(server.store('Two'))
            : looks.complete();
        async.elapse(const Duration(seconds: 1));

        final two = [if (waits) 'Two'];
        expect(server.posts.map((p) => p.body['content']), ['ok', ...two]);
        expect(found.single.id, row['id']);
        expect(shown(), ['Hello', 'ok', 'ok', ...two]);

        // The same words written again are another message.
        send('ok');
        async.flushMicrotasks();
        expect(server.posts.last.tempId, isNot(post.tempId));
        expect(server.posts, hasLength(waits ? 3 : 2));
      });
    });
  }

  test('messages go in the order written, one that fails stays where it was '
      'sent, and Retry puts it at the end', () {
    inChannel((async) {
      final (_, failed) = send('One');
      send('Two');
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'One…', 'Two…']);
      expect(server.posts.map((p) => p.body['content']), ['One']);

      server.posts[0].answer.completeError(_refused);
      async.flushMicrotasks();
      expect(failed, hasLength(1));
      expect(server.posts.map((p) => p.body['content']), ['One', 'Two']);
      server.posts[1].answer.complete(server.store('Two'));
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'One!', 'Two']);

      // Not by itself, however long it waits.
      async.elapse(const Duration(hours: 1));
      expect(server.posts, hasLength(2));
      unawaited(sends().again(server.posts[0].tempId));
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'Two', 'One…']);
      server.posts[2].answer.complete(server.store('One'));
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'Two', 'One']);
    });
  });

  test('one that could not go before the messages were read stands at their '
      'end', () {
    inChannel(readable: false, (async) {
      send('One');
      send('Two');
      async.elapse(const Duration(minutes: 1));
      expect(server.posts, isEmpty);
      server.readable = true;
      container.invalidate(channelMessagesProvider);
      async.elapse(const Duration(seconds: 1));
      expect(shown(), ['Hello', 'ok', 'One!', 'Two!']);

      // What is written from then on comes after them.
      server.store('Later', by: 'bea');
      container.invalidate(channelMessagesProvider);
      async.elapse(const Duration(seconds: 1));
      expect(shown(), ['Hello', 'ok', 'One!', 'Two!', 'Later']);
    });
  });

  for (final (first, refusedLate) in [
    (<String>[], false),
    (<String>[], true),
    (['Hello'], true),
  ]) {
    test('one written before the first page, which has $first, '
        '${refusedLate ? 'and refused after the next message ' : ''}'
        'stands before what is written later', () {
      inChannel(readable: false, (async) {
        server.rows.clear();
        for (final text in first) {
          server.store(text, by: 'bea');
        }
        if (refusedLate) server.gate = Completer();
        send('One');
        async.elapse(const Duration(seconds: 1));
        server.readable = true;
        server.gate?.complete();
        container.invalidate(channelMessagesProvider);
        async.elapse(const Duration(seconds: 1));
        expect(shown(), [...first, refusedLate ? 'One…' : 'One!']);
        event(null, server.store('Later', by: 'bea'));
        if (refusedLate) server.posts.single.answer.completeError(_refused);
        async.flushMicrotasks();
        expect(shown(), [...first, 'One!', 'Later']);
      });
    });
  }

  test('the same words sent twice are two messages, though the first one was '
      'lost', () {
    inChannel((async) {
      send('ok');
      async.flushMicrotasks();
      server.readable = false;
      server.posts[0].answer.completeError(_lost);
      async.elapse(const Duration(minutes: 1));
      server.readable = true;
      send('ok');
      async.flushMicrotasks();
      server.posts[1].answer.complete(server.store('ok'));
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'ok!', 'ok']);
      container.invalidate(channelMessagesProvider);
      async.elapse(const Duration(seconds: 1));
      expect(shown(), ['Hello', 'ok', 'ok!', 'ok']);
    });
  });

  test('leaving the channel leaves the post on its way, and another account '
      'ends what is shown of it', () {
    inChannel((async) {
      send('One');
      async.flushMicrotasks();
      container.read(channelSocketHandlerProvider.notifier).unsubscribe();
      server.posts.single.answer.complete(server.store('One'));
      async.flushMicrotasks();
      expect(shown(), ['Hello', 'ok', 'One']);

      final (_, failed) = send('Two');
      async.flushMicrotasks();
      container.read(_epoch.notifier).next();
      async.elapse(const Duration(seconds: 1));
      expect(shown(), ['Hello', 'ok', 'One']);
      server.posts.last.answer.completeError(_lost);
      async.elapse(const Duration(minutes: 1));
      expect(container.read(channelSendsProvider), isEmpty);
      expect(failed, hasLength(1));
    });
  });
}

class _NoChannels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [];
}
