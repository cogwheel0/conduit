// The `events:channel` envelope routing (routers/channels.py): a thread
// reply is a `message` with a parent_id and must not land in the channel's
// own list, as in Open WebUI's Channel.svelte.
import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

void main() {
  late _CapturingSocket socket;
  late ProviderContainer container;

  setUp(() async {
    socket = _CapturingSocket();
    final epoch = Object();
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        openWebUiAuthSessionEpochProvider.overrideWithValue(epoch),
        apiServiceProvider.overrideWithValue(null),
        channelsListProvider.overrideWith(_ListedChannels.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
      ],
    );
    container.listen(channelSocketHandlerProvider, (_, _) {});
    container.listen(channelMessagesProvider('c1'), (_, _) {});
    await container.read(channelMessagesProvider('c1').future);
    container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
  });

  tearDown(() => container.dispose());

  Map<String, dynamic> messageEvent(Map<String, dynamic> message) => {
    'channel_id': 'c1',
    'message_id': message['id'],
    'data': {'type': 'message', 'data': message},
  };

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  fakeTimeTest('a top-level message joins the channel list', () async {
    socket.deliver(messageEvent({'id': 'm1', 'content': 'hi'}));
    await settle();
    check(container.read(channelMessagesProvider('c1')).value!.map((m) => m.id))
        .deepEquals(['m1']);
  });

  fakeTimeTest(
    'a thread reply goes to its open thread, not the channel',
    () async {
      container.listen(threadMessagesProvider('c1', 'p1'), (_, _) {});
      await container.read(threadMessagesProvider('c1', 'p1').future);

      socket.deliver(
        messageEvent({'id': 'r1', 'content': 'reply', 'parent_id': 'p1'}),
      );
      await settle();

      check(container.read(channelMessagesProvider('c1')).value!).isEmpty();
      check(
        container
            .read(threadMessagesProvider('c1', 'p1'))
            .value!
            .map((m) => m.id),
      ).deepEquals(['r1']);
    },
  );

  fakeTimeTest('a thread reply for a closed thread is dropped', () async {
    socket.deliver(
      messageEvent({'id': 'r2', 'content': 'reply', 'parent_id': 'p2'}),
    );
    await settle();
    check(container.read(channelMessagesProvider('c1')).value!).isEmpty();
    check(container.read(threadMessagesProvider('c1', 'p2').exists)).isFalse();
  });

  // As Open WebUI's page sends it (Channel.svelte, and Thread.svelte for a thread),
  // and the server hands it on; Conduit itself sent `typing` beside `type`.
  Map<String, dynamic> typing(
    Object? typing, {
    String? thread,
    bool flat = false,
  }) => {
    'channel_id': 'c1',
    'message_id': thread,
    'data': flat
        ? {'type': 'typing', 'typing': typing}
        : {
            'type': 'typing',
            'data': {'typing': typing},
          },
    'user': {'id': 'u9', 'name': 'Robin'},
  };
  List<String> writing() =>
      container.read(channelTypingUsersProvider).values.toList();

  for (final flat in [false, true]) {
    test('somebody types${flat ? ', at an older Conduit' : ''}: until they '
        'stop, or say nothing more for five seconds', () {
      fakeAsync((async) {
        socket.deliver(typing(true, flat: flat));
        check(writing()).deepEquals(['Robin']);
        socket.deliver(typing(false, flat: flat));
        check(writing()).isEmpty();

        socket.deliver(typing(true, flat: flat));
        async.elapse(const Duration(seconds: 4));
        socket.deliver(typing(true, flat: flat));
        async.elapse(const Duration(seconds: 4));
        check(writing()).deepEquals(['Robin']);
        async.elapse(const Duration(seconds: 1));
        check(writing()).isEmpty();
      });
    });
  }

  test('somebody who types in a thread types not in the channel', () {
    socket.deliver(typing(true, thread: 'p1'));
    check(writing()).isEmpty();
    socket
      ..deliver(typing(true))
      ..deliver(typing(false, thread: 'p1'));
    check(writing()).deepEquals(['Robin']);
  });

  // The server hands an event back to who sent it, too.
  test('nobody is told that they type themselves', () {
    final own = {
      'user': {'id': 'me', 'name': 'Ada'},
    };
    for (final flat in [false, true]) {
      socket.deliver({...typing(true, flat: flat), ...own});
      check(writing()).isEmpty();
    }
  });

  // The page never says that somebody has stopped.
  fakeTimeTest('whose message has come types no more', () async {
    Map<String, dynamic> said(String id, {String? parent}) => {
      ...messageEvent({'id': id, 'content': 'hi', 'parent_id': parent}),
      'user': {'id': 'u9', 'name': 'Robin'},
    };
    socket
      ..deliver(typing(true))
      ..deliver(said('r1', parent: 'p1'));
    await settle();
    check(writing()).deepEquals(['Robin']);
    socket.deliver(said('m1'));
    await settle();
    check(writing()).isEmpty();
  });

  test('typing is said as the page says it, and as older versions of Conduit '
      'read it', () {
    final handler = container.read(channelSocketHandlerProvider.notifier);
    for (final typing in [true, false]) {
      handler.emitTyping('c1', typing: typing);
      check(socket.said.last).deepEquals({
        'channel_id': 'c1',
        'message_id': null,
        'data': {
          'type': 'typing',
          'data': {'typing': typing},
          'typing': typing,
        },
      });
    }
  });

  // Open WebUI 0.14.0 sends a model's reply as it is written in
  // `message:response:completion` events, and the whole message in a
  // `message:update` only once it is done.
  test('a model\'s reply grows as its stream events arrive, and the finished '
      'message replaces what they added up to', () {
    Map<String, dynamic> stream(String delta) => {
      'channel_id': 'c1',
      'message_id': 'm1',
      'data': {
        'type': 'message:response:completion',
        'data': {
          'id': 'm1',
          'event': {
            'type': 'response.output_text.delta',
            'output_index': 0,
            'content_index': 0,
            'delta': delta,
            'sequence': 1,
          },
        },
      },
    };
    String shown() =>
        container.read(channelMessagesProvider('c1')).value!.single.content;

    fakeAsync((async) {
      socket.deliver(
        messageEvent({
          'id': 'm1',
          'content': '',
          'data': <String, dynamic>{},
          'user': {'id': 'model-1', 'name': 'Helper'},
        }),
      );
      async.flushMicrotasks();

      socket
        ..deliver(stream('Pack '))
        ..deliver(stream('a coat.'));
      // One change of the list for both, not one each.
      check(shown()).isEmpty();
      async.elapse(const Duration(milliseconds: 100));
      check(shown()).equals('Pack a coat.');
      check(
        container.read(channelMessagesProvider('c1')).value!.single.userName,
      ).equals('Helper');

      socket.deliver(stream(' And boots.'));
      socket.deliver({
        'channel_id': 'c1',
        'message_id': 'm1',
        'data': {
          'type': 'message:update',
          'data': {'id': 'm1', 'content': 'Pack a coat and boots.'},
        },
      });
      async.elapse(const Duration(milliseconds: 100));
      check(shown()).equals('Pack a coat and boots.');
    });
  });

  // A list holds a reply without its output items (`data: true`), so one
  // opened while the model writes is first read as it stands, as the web
  // client reads it, and the events after that add to it.
  for (final (label, api) in [
    ('in the channel', _ReplyUnderWayApi()),
    // No `message` event named its thread: it began before the channel was
    // opened.
    ('in a thread opened since', _ReplyUnderWayApi(root: 'p1')),
    ('whose first read fails', _ReplyUnderWayApi(failedReads: 1)),
  ]) {
    test('a reply already under way $label is read before its stream events '
        'add to it', () {
      fakeAsync((async) {
        final socket = _CapturingSocket();
        final container = ProviderContainer(
          overrides: [
            socketServiceProvider.overrideWithValue(socket),
            openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
            apiServiceProvider.overrideWithValue(api),
            channelsListProvider.overrideWith(_ListedChannels.new),
          ],
        );
        addTearDown(container.dispose);
        final root = api.root;
        final list = root == null
            ? channelMessagesProvider('c1')
            : threadMessagesProvider('c1', root);
        container.listen(channelSocketHandlerProvider, (_, _) {});
        container.listen(channelMessagesProvider('c1'), (_, _) {});
        container.listen(list, (_, _) {});
        async.flushMicrotasks();
        container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
        String shown() => container
            .read(list)
            .value!
            .singleWhere((message) => message.id == 'm1')
            .content;
        void deliver(String delta) => socket.deliver({
          'channel_id': 'c1',
          'message_id': 'm1',
          'data': {
            'type': 'message:response:completion',
            'data': {
              'id': 'm1',
              'event': {
                'type': 'response.output_text.delta',
                'output_index': 0,
                'content_index': 0,
                'delta': delta,
              },
            },
          },
        });
        check(shown()).equals('Pack');

        // Left out: the read that it starts already holds it.
        deliver(' a');
        async.flushMicrotasks();
        if (label.contains('fails')) {
          // The next event does not ask again at once, one after a pause
          // does.
          deliver(' a');
          async.flushMicrotasks();
          check(shown()).equals('Pack');
          async.elapse(const Duration(seconds: 2));
          deliver(' a');
          async.flushMicrotasks();
        }
        check(shown()).equals('Pack a');

        deliver(' coat.');
        async.elapse(const Duration(milliseconds: 100));
        check(shown()).equals('Pack a coat.');
      });
    });
  }

  fakeTimeTest(
    'an update without a user keeps the sender and the reactions',
    () async {
      // The edit endpoint and message:update carry the bare MessageModel.
      socket.deliver(
        messageEvent({
          'id': 'm1',
          'content': 'hi',
          'user': {'id': 'u1', 'name': 'Ada'},
          'reactions': [
            {'name': 'tada', 'count': 1},
          ],
          'reply_count': 2,
        }),
      );
      await settle();

      socket.deliver({
        'channel_id': 'c1',
        'message_id': 'm1',
        'data': {
          'type': 'message:update',
          'data': {'id': 'm1', 'content': 'hi edited', 'data': {}},
        },
      });
      await settle();

      final message = container
          .read(channelMessagesProvider('c1'))
          .value!
          .single;
      check(message.content).equals('hi edited');
      check(message.userName).equals('Ada');
      check(message.reactions.map((r) => r.name)).deepEquals(['tada']);
      check(message.replyCount).equals(2);
    },
  );

  fakeTimeTest(
    'a webhook keeps its name when its message is read again',
    () async {
      // GET /channels/{id}/messages/{message_id} names the user who made the
      // webhook as the sender (routers/channels.py, get_channel_message).
      final reader = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(socket),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          apiServiceProvider.overrideWithValue(_WebhookApi()),
          channelsListProvider.overrideWith(_ListedChannels.new),
        ],
      );
      addTearDown(reader.dispose);
      reader.listen(channelSocketHandlerProvider, (_, _) {});
      await reader.read(channelMessagesProvider('c1').future);
      await reader.read(threadMessagesProvider('c1', 'm1').future);
      reader.read(channelSocketHandlerProvider.notifier).subscribe('c1');

      for (final id in ['m1', 'r1']) {
        socket.deliver({
          'channel_id': 'c1',
          'message_id': id,
          'data': {
            'type': 'message:reaction:add',
            'data': {'id': id, 'name': 'tada'},
          },
        });
      }
      await settle();

      for (final message in [
        reader.read(channelMessagesProvider('c1')).value!.single,
        reader.read(threadMessagesProvider('c1', 'm1')).value!.single,
      ]) {
        check(message.reactions.map((r) => r.name)).deepEquals(['tada']);
        check(message.userName).equals('Kiln');
      }
    },
  );

  fakeTimeTest(
    'a thread reply edit keeps the sender and the reactions',
    () async {
      container.listen(threadMessagesProvider('c1', 'p1'), (_, _) {});
      await container.read(threadMessagesProvider('c1', 'p1').future);
      socket.deliver(
        messageEvent({
          'id': 'r1',
          'content': 'reply',
          'parent_id': 'p1',
          'user': {'id': 'u1', 'name': 'Ada'},
          'reactions': [
            {'name': 'tada', 'count': 1},
          ],
        }),
      );
      await settle();

      socket.deliver({
        'channel_id': 'c1',
        'message_id': 'r1',
        'data': {
          'type': 'message:update',
          'data': {
            'id': 'r1',
            'content': 'reply edited',
            'parent_id': 'p1',
            'data': {},
          },
        },
      });
      await settle();

      final reply = container
          .read(threadMessagesProvider('c1', 'p1'))
          .value!
          .single;
      check(reply.content).equals('reply edited');
      check(reply.userName).equals('Ada');
      check(reply.reactions.map((r) => r.name)).deepEquals(['tada']);
    },
  );

  // Open WebUI 0.12.1 sends channel:mute to the user's own sessions.
  fakeTimeTest(
    'channel:mute sets the listed channel to mentions only',
    () async {
      await container.read(channelsListProvider.future);
      Map<String, dynamic> muteEvent(Object? muted) => {
        'channel_id': 'c1',
        'data': {
          'type': 'channel:mute',
          'data': {'is_channel_muted': muted},
        },
      };
      bool muted() =>
          container.read(channelsListProvider).value!.single.isChannelMuted;

      socket.deliver(muteEvent(true));
      check(muted()).isTrue();

      // A malformed event changes nothing.
      socket.deliver(muteEvent('yes'));
      check(muted()).isTrue();

      socket.deliver(muteEvent(false));
      check(muted()).isFalse();
    },
  );

  test('parseChannelMuteEvent reads only channel:mute events', () {
    check(
      parseChannelMuteEvent({
        'channel_id': 'c9',
        'data': {
          'type': 'channel:mute',
          'data': {'is_channel_muted': true},
        },
      }),
    ).equals((channelId: 'c9', isChannelMuted: true));
    check(
      parseChannelMuteEvent({
        'channel_id': 'c9',
        'data': {'type': 'message', 'data': <String, dynamic>{}},
      }),
    ).isNull();
  });
}

/// A server on which the model has written "Pack a" of its reply `m1`, and
/// whose lists still hold the "Pack" it last saved. The reply is in the
/// channel, or in the thread under [root] when one is given.
class _ReplyUnderWayApi implements ApiService {
  _ReplyUnderWayApi({this.root, this.failedReads = 0});

  final String? root;

  /// How many reads of the reply fail before one answers.
  int failedReads;

  static const _reply = <String, dynamic>{
    'id': 'm1',
    'content': 'Pack',
    'data': true,
  };

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => [
    // The thread's root is on an older page than the one loaded.
    if (root == null) _reply,
  ];

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [
    if (messageId == root) {..._reply, 'parent_id': root},
  ];

  @override
  Future<Map<String, dynamic>?> getMessageData(
    String channelId,
    String messageId,
  ) async {
    if (failedReads-- > 0) throw StateError('the read failed');
    return {
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': 'Pack a'},
          ],
        },
      ],
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A channel whose message `m1` and its thread's reply `r1` a webhook posted.
class _WebhookApi implements ApiService {
  static Map<String, dynamic> _posted(String id) => {
    'id': id,
    'channel_id': 'c1',
    'user_id': 'u2',
    'content': 'Build 12 is green',
    if (id == 'r1') 'parent_id': 'm1',
    'meta': {
      'webhook': {'id': 'hook-1'},
    },
    'user': {'id': 'hook-1', 'name': 'Kiln', 'role': 'webhook'},
  };

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => [_posted('m1')];

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [_posted('r1')];

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => {
    ..._posted(messageId),
    'user': {'id': 'u2', 'name': 'Juniper', 'role': 'user'},
    'reactions': [
      {'name': 'tada', 'count': 1},
    ],
  };

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _ListedChannels extends ChannelsList {
  @override
  Future<List<Channel>> build() async => const [
    Channel(id: 'c1', name: 'general'),
  ];
}

class _CapturingSocket implements SocketService {
  SocketChannelEventHandler? _handler;
  final said = <Map<String, dynamic>>[];

  @override
  void emit(String event, dynamic data) =>
      said.add(data as Map<String, dynamic>);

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
