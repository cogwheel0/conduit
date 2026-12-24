// A channel read made while the live connection can't take it. The server
// stamps a read as it comes in and drops one from a connection that is not in
// the channel's room (socket/main.py, channel_events), so the read is told
// again from the channel list, and only when nothing newer was posted.
import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late _Server server;
  late ProviderContainer container;
  final session = NotifierProvider<_Session, Object>(_Session.new);

  setUp(() async {
    server = _Server()
      ..post('m1')
      ..post('m2');
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(server.socket),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(session),
        ),
        apiServiceProvider.overrideWithValue(server),
      ],
    );
    addTearDown(container.dispose);
    await container.read(channelsListProvider.future);
  });

  int badge() => container.read(channelsListProvider).value!.single.unreadCount;
  ChannelsList list() => container.read(channelsListProvider.notifier);
  void show(String? id) =>
      container.read(shownChannelsProvider.notifier).show('page', id);

  /// As a channel's page does while it is there.
  void watch() => addTearDown(
    container.listen(channelMessagesProvider('c1'), (_, _) {}).close,
  );

  /// As a channel page's load does.
  void read() {
    container.read(channelSocketHandlerProvider.notifier).emitLastReadAt('c1');
    list().markRead('c1');
  }

  /// The newest post comes over the live connection.
  void arrive() => container
      .read(channelMessagesProvider('c1').notifier)
      .prependMessage(ChannelMessage.fromJson(server._posts.first));

  List<String> shown() => [
    for (final message
        in container.read(channelMessagesProvider('c1')).requireValue)
      message.id,
  ];

  /// Opens the channel, which reads it, and has its messages come.
  Future<void> open() async {
    watch();
    show('c1');
    read();
    await container.read(channelMessagesProvider('c1').future);
  }

  for (final (name, connected) in [
    ('without a connection', false),
    ('before the connection is in the rooms', true),
  ]) {
    test('a read made $name reaches the server at the next list read, but not '
        'over a message that was not shown', () async {
      server.socket.isConnected = connected;
      await open();
      check(badge()).equals(0);
      check(server.unread).equals(2);
      show(null);
      server.post('m3');
      server.socket
        ..inRooms = true
        ..isConnected = true;

      await list().refresh();
      check(badge()).equals(3);
      check(server.unread).equals(3);

      // Shown too, and read as badly: now nothing is newer.
      server.socket.inRooms = false;
      container.invalidate(channelMessagesProvider);
      await open();
      server.socket.inRooms = true;
      list().onRoomsJoined();
      await pumpEventQueue();
      check(badge()).equals(0);
      check(server.unread).equals(0);
    });
  }

  test('messages that come once the channel is left are not read', () async {
    server.page = Completer<void>();
    show('c1');
    read();
    final loading = container.read(channelMessagesProvider('c1').future);
    show(null);
    server.page!.complete();
    await loading;
    server.socket.inRooms = true;
    await list().refresh();
    check(badge()).equals(2);
    check(server.unread).equals(2);
  });

  test('a page load that ends once the channel is left counts none of its '
      'messages as shown', () async {
    watch();
    server.socket.isConnected = false;
    await container.read(channelMessagesProvider('c1').future);
    read();
    server.socket
      ..inRooms = true
      ..isConnected = true;
    await list().refresh();
    check(badge()).equals(2);
    check(server.unread).equals(2);

    // On screen again, its messages there already: now they are seen.
    show('c1');
    await pumpEventQueue();
    check(badge()).equals(0);
    check(server.unread).equals(0);
  });

  for (final (name, before) in [
    ('the first channel shown', false),
    ('a channel shown after another', true),
  ]) {
    test('$name is read once its messages come, though the connection joined '
        'the rooms before them', () async {
      if (before) container.read(newestShownInChannelsProvider)['c2'] = 1;
      server.page = Completer<void>();
      watch();
      server.socket.isConnected = false;
      show('c1');
      read();
      final loading = container.read(channelMessagesProvider('c1').future);
      server.socket
        ..inRooms = true
        ..isConnected = true;
      list().onRoomsJoined();
      await pumpEventQueue();
      check(server.unread).equals(2);

      server.page!.complete();
      await loading;
      await pumpEventQueue();
      check(server.unread).equals(0);
      check(badge()).equals(0);
    });
  }

  test('a message posted after the page that loads was read keeps the badge, '
      'one that arrives on screen does not', () async {
    server.page = Completer<void>();
    server.socket.isConnected = false;
    watch();
    show('c1');
    read();
    server.post('m3');
    server.socket
      ..inRooms = true
      ..isConnected = true;
    server.page!.complete();
    await container.read(channelMessagesProvider('c1').future);
    await pumpEventQueue();
    check(badge()).equals(3);
    check(server.unread).equals(3);

    // One that comes on screen does not read the missed one with it: the page
    // is read again first, once.
    server.post('m4');
    arrive();
    check(server.unread).equals(4);
    await pumpEventQueue();
    check(shown()).deepEquals(['m4', 'm3', 'm2', 'm1']);
    check(badge()).equals(0);
    check(server.unread).equals(0);

    // With nothing missed, one that comes is read, and nothing asked for.
    final asked = server.requests;
    server.post('m5');
    arrive();
    check(server.unread).equals(0);
    await pumpEventQueue();
    check(server.requests).equals(asked);
  });

  for (final (name, fails) in [
    ('is still being read again', false),
    ('could not be read again', true),
  ]) {
    test('a message that comes while the page $name after the connection was '
        'away does not read what was missed', () async {
      server.socket.inRooms = true;
      await open();
      await pumpEventQueue();
      check(server.unread).equals(0);

      server.post('m3');
      final held = server.page = Completer<void>();
      container.invalidate(channelMessagesProvider);
      if (fails) {
        await pumpEventQueue();
        held.completeError(TimeoutException('the page'));
        await pumpEventQueue();
        server.page = null;
      }
      server.post('m4');
      arrive();
      check(server.unread).equals(2);

      if (!fails) {
        await pumpEventQueue();
        check(server.unread).equals(2);
        held.complete();
      }
      await pumpEventQueue();
      check(shown()).deepEquals(['m4', 'm3', 'm2', 'm1']);
      check(server.unread).equals(0);
    });
  }

  group('with older messages loaded', () {
    final messages = channelMessagesProvider('c1');

    /// Loads all of 72 messages, 'p0' to 'p69' on 'm1' and 'm2'.
    Future<void> loadAll() async {
      await container.read(messages.notifier).loadMore();
      check(shown()).length.equals(72);
    }

    setUp(() {
      for (var i = 0; i < 70; i++) {
        server.post('p$i');
      }
    });

    test('the list starts over from the newest page when some may have been '
        'missed, and the older ones load again from there', () async {
      await open();
      await loadAll();
      server
        ..socket.inRooms = true
        ..delete('p60')
        ..post('missed')
        ..post('new');
      arrive();
      await pumpEventQueue();
      check(shown()).deepEquals(server.ids.take(50));
      check(server.unread).equals(0);

      await container.read(messages.notifier).loadMore();
      check(shown()).deepEquals(server.ids);
    });

    test('they stay when a post comes long after the connection joined the '
        'rooms, though the page was read before that', () async {
      await open();
      server.post('missed');
      server.socket.inRooms = true;
      list().onRoomsJoined();
      await pumpEventQueue();
      check(shown()).deepEquals(server.ids.take(50));

      await container.read(messages.notifier).loadMore();
      final asked = server.requests;
      server.post('new');
      arrive();
      await pumpEventQueue();
      check(shown()).deepEquals(server.ids);
      check(server.requests).equals(asked);
      check(server.unread).equals(0);
    });
  });

  /// The connection signs in: a new one, or the same with a renewed token.
  void signIn() => list().onRoomsJoined();

  test('a sign-in renewed on the same connection leaves the messages loaded, '
      'a new connection starts over', () async {
    for (var i = 0; i < 70; i++) {
      server.post('p$i');
    }
    server.socket.inRooms = true;
    await open();
    await container.read(channelMessagesProvider('c1').notifier).loadMore();
    final asked = server.pages;
    signIn();
    await pumpEventQueue();
    check(shown()).deepEquals(server.ids);
    check(server.pages).equals(asked);

    // Away and back: read again at once, before the sign-in is answered.
    server.socket.inRooms = false;
    container.invalidate(channelMessagesProvider);
    await pumpEventQueue();
    server.post('missed');
    server.socket.inRooms = true;
    signIn();
    await pumpEventQueue();
    check(shown()).deepEquals(server.ids.take(50));
  });

  test('nothing counts as read while reading the messages again fails, and the '
      'next one asks again', () async {
    await open();
    server
      ..socket.inRooms = true
      ..post('missed')
      ..post('new');
    final held = server.page = Completer<void>();
    arrive();
    await pumpEventQueue();
    held.completeError(TimeoutException('the page'));
    await pumpEventQueue();
    check(server.unread).equals(4);

    server.page = null;
    server.post('newer');
    arrive();
    await pumpEventQueue();
    check(shown()).deepEquals(server.ids);
    check(server.unread).equals(0);
  });

  test('a message of one\'s own posted without the live connection does not '
      'read what was missed', () async {
    server.socket.inRooms = true;
    await open();
    await pumpEventQueue();
    server.socket.isConnected = false;
    server
      ..post('m3')
      ..post('mine');
    arrive();
    server.socket.isConnected = true;
    await list().refresh();
    check(server.unread).equals(2);

    container.invalidate(channelMessagesProvider);
    await pumpEventQueue();
    check(server.unread).equals(0);
  });

  for (final (name, asks) in <(String, Future<void> Function())>[
    ('once the rooms are joined', () async => list().onRoomsJoined()),
    ('once messages are loaded', open),
  ]) {
    test('a list the app reads by itself $name leaves the list there when it '
        'fails, one the user asks for says so', () async {
      container.read(newestShownInChannelsProvider)['c2'] = 1;
      final held = server.failsList = Completer<void>();
      await asks();
      held.complete();
      await pumpEventQueue();
      check(container.read(channelsListProvider).hasError).isFalse();
      // As `channels.list` reads it for the Mac.
      final listed = await container.read(channelsListProvider.future);
      check(listed.single.id).equals('c1');

      await list().refresh();
      check(container.read(channelsListProvider).hasError).isTrue();
    });
  }

  for (final (name, pulled, edited, damaged) in [
    ('an edit interrupts stays quiet', false, true, false),
    ('a read of the app\'s own overtakes says so', true, false, false),
    ('that and an edit interrupt says so', true, true, false),
    ('with a damaged row says so', true, false, true),
  ]) {
    test(
      'a failing list read ${pulled ? 'the user asked for ' : ''}$name',
      () async {
        container.read(newestShownInChannelsProvider)['c2'] = 1;
        final held = server.failsList = Completer<void>();
        server.damagesList = damaged;
        if (pulled) unawaited(list().refresh());
        list().onRoomsJoined();
        if (edited) list().bumpUnread('c1');
        held.complete();
        await pumpEventQueue();
        final read = container.read(channelsListProvider);
        check(read.isLoading).isFalse();
        check(read.hasError).equals(pulled);
        check(read.value!.single.id).equals('c1');
      },
    );
  }

  test('a list the user pulls ends, though each answer is outdated by a new '
      'post', () async {
    server.whileListed = () => list().bumpUnread('c1');
    var ended = false;
    unawaited(list().refresh().whenComplete(() => ended = true));
    await pumpEventQueue();
    check(ended).isTrue();

    server.whileListed = null;
    await pumpEventQueue();
    check(badge()).equals(server.unread);
  });

  test('a list the user pulls does not end before the later request that '
      'replaced its own', () async {
    container.read(newestShownInChannelsProvider)['c2'] = 1;
    var ended = false;
    unawaited(list().refresh().whenComplete(() => ended = true));
    final held = server.holdsList = Completer<void>();
    server.post('m3');
    list().onRoomsJoined();
    await pumpEventQueue();
    check(ended).isFalse();

    held.complete();
    await pumpEventQueue();
    check(ended).isTrue();
    check(badge()).equals(3);
  });

  for (final (name, published) in [
    ('once a still later one has brought the list', true),
    ("once the list is another session's", false),
  ]) {
    test('a list the user pulls ends $name', () async {
      var ended = false;
      final first = server.holdsList = Completer<void>();
      unawaited(list().refresh().whenComplete(() => ended = true));
      server.holdsList = Completer<void>();
      unawaited(list().refresh(quiet: true));
      first.complete();
      await pumpEventQueue();
      check(ended).isFalse();

      server.holdsList = null;
      if (published) {
        await list().refresh(quiet: true);
      } else {
        container.read(session.notifier).another();
        await container.read(channelsListProvider.future);
      }
      await pumpEventQueue();
      check(ended).isTrue();
    });
  }

  for (final (name, fails, leaves) in [
    ('until its data is there', false, false),
    ('until reading its data has failed', true, false),
    ('when the channel is left before that', false, true),
  ]) {
    test('a message whose data is still being read is not read with the reply '
        'after it $name', () async {
      container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
      server.socket.inRooms = true;
      await open();
      await pumpEventQueue();
      check(server.unread).equals(0);

      final data = server.messageData = Completer<Map<String, dynamic>>();
      server.send('m3', hasData: true);
      server.reply('r1', to: 'm1');
      await pumpEventQueue();
      check(shown()).deepEquals(['m2', 'm1']);
      check(server.unread).equals(2);

      if (leaves) show(null);
      final asked = server.requests;
      if (fails) {
        data.completeError(TimeoutException('the data'));
      } else {
        data.complete({'output': <Object>[]});
      }
      await pumpEventQueue();
      check(shown()).deepEquals(['m3', 'm2', 'm1']);
      check(server.unread).equals(leaves ? 2 : 0);
      check(server.requests).equals(asked);
      // Which would tell the server a read it has not taken.
      await list().refresh();
      check(server.unread).equals(leaves ? 2 : 0);
      check(badge()).equals(leaves ? 2 : 0);
    });
  }

  test('a message still on its way when the channel was left does not hold the '
      'reads of the next visit', () async {
    final events = container.read(channelSocketHandlerProvider.notifier);
    events.subscribe('c1');
    server.socket.inRooms = true;
    await open();
    server.messageData = Completer<Map<String, dynamic>>();
    server.send('m3', hasData: true);
    await pumpEventQueue();
    show(null);
    events.unsubscribe();

    events.subscribe('c1');
    show('c1');
    server.send('m4');
    await pumpEventQueue();
    check(server.unread).equals(0);
  });

  test('a message of one\'s own is read once its data is there, though the '
      'answer to the post brought it before', () async {
    container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
    server.socket.inRooms = true;
    await open();
    await pumpEventQueue();
    final data = server.messageData = Completer<Map<String, dynamic>>();
    server.send('m3', hasData: true);
    arrive();
    check(server.unread).equals(1);
    data.complete({});
    await pumpEventQueue();
    check(shown()).deepEquals(['m3', 'm2', 'm1']);
    check(server.unread).equals(0);
  });

  for (final (name, opened) in [('an open', true), ('a closed', false)]) {
    test('a reply in $name thread is read as it comes, but not over a message '
        'that was missed', () async {
      container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
      await open();
      if (opened) {
        await container.read(threadMessagesProvider('c1', 'm1').future);
      }
      // Missed: posted before the connection was in the rooms.
      server.post('m3');
      server.socket.inRooms = true;
      final held = server.page = Completer<void>();
      server.reply('r1', to: 'm1');
      await pumpEventQueue();
      // One more while the page is being read.
      server.reply('r2', to: 'm1');
      await pumpEventQueue();
      check(server.unread).equals(5);

      held.complete();
      await pumpEventQueue();
      check(shown()).deepEquals(['m3', 'm2', 'm1']);
      check(server.unread).equals(0);
      check(badge()).equals(0);

      final asked = server.requests;
      server.reply('r3', to: 'm1');
      await pumpEventQueue();
      check(server.unread).equals(0);
      check(server.requests).equals(asked);
    });
  }

  test('a post that comes late leaves the newer time of the row', () async {
    list().bumpUnread('c1', postedAt: 1);
    final row = container.read(channelsListProvider).value!.single;
    check(row.unreadCount).equals(3);
    check(row.lastMessageAt).equals(102);
  });

  test('one reply that comes after some may have been missed is read once the '
      'page is there', () async {
    container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
    await open();
    server.socket.inRooms = true;
    server.reply('r1', to: 'm1');
    await pumpEventQueue();
    check(server.unread).equals(0);
    check(badge()).equals(0);
  });

  test('a reply one session heard of is not read for the next', () async {
    container.read(channelSocketHandlerProvider.notifier).subscribe('c1');
    server.socket.inRooms = true;
    await open();
    server.reply('r1', to: 'm1');
    await pumpEventQueue();
    check(server.unread).equals(0);

    // The next one has read nothing, and is shown a page without the reply.
    server._readAt = 0;
    container.read(session.notifier).another();
    await container.read(channelMessagesProvider('c1').future);
    await pumpEventQueue();
    check(container.read(newestShownInChannelsProvider)['c1']).equals(102);
    check(server.unread).equals(3);
  });

  test('what one session showed is not read for the next', () async {
    await open();
    show(null);
    container.read(session.notifier).another();
    server.socket.inRooms = true;
    await container.read(channelsListProvider.future);
    check(badge()).equals(2);
    check(server.unread).equals(2);
  });
}

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void another() => state = Object();
}

/// One channel, its posts and when the user last read it, on one clock.
class _Server implements ApiService {
  late final socket = _Socket(this);
  final _posts = <Map<String, dynamic>>[];
  int _now = 100;

  /// How often a page or the list was asked for.
  int requests = 0;
  int _readAt = 0;

  /// Holds a page of messages until completed.
  Completer<void>? page;

  int get unread =>
      _posts.where((post) => (post['created_at'] as int) > _readAt).length;

  void post(String id) =>
      _posts.insert(0, {'id': id, 'channel_id': 'c1', 'created_at': ++_now});

  void delete(String id) => _posts.removeWhere((post) => post['id'] == id);

  /// The channel's own messages, newest first.
  List<String> get ids => [
    for (final post in _posts)
      if (post['parent_id'] == null) post['id'] as String,
  ];

  /// How often a page was asked for.
  int pages = 0;

  /// Someone else answers [to] in its thread, over the live connection.
  void reply(String id, {required String to}) {
    final reply = {
      'id': id,
      'channel_id': 'c1',
      'parent_id': to,
      'created_at': ++_now,
    };
    _posts.insert(0, reply);
    socket._handler?.call({
      'channel_id': 'c1',
      'data': {'type': 'message', 'data': reply},
    }, null);
  }

  /// Someone else posts in the channel, over the live connection; with
  /// [hasData], what comes only says that the message has some.
  void send(String id, {bool hasData = false}) {
    post(id);
    socket._handler?.call({
      'channel_id': 'c1',
      'data': {
        'type': 'message',
        'data': {..._posts.first, if (hasData) 'data': true},
      },
    }, null);
  }

  /// Holds the data of a message until completed.
  Completer<Map<String, dynamic>>? messageData;

  @override
  Future<Map<String, dynamic>?> getMessageData(
    String channelId,
    String messageId,
  ) async => messageData?.future;

  /// Holds the channel list until completed.
  Completer<void>? holdsList;

  /// Runs while the list is read.
  void Function()? whileListed;

  /// Holds the channel list, then fails it: with [damagesList] by a row that
  /// can't be decoded.
  Completer<void>? failsList;
  bool damagesList = false;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async {
    requests += 1;
    await holdsList?.future;
    if (failsList case final held?) {
      await held.future;
      if (damagesList) {
        return ([<String, dynamic>{'id': 7}], true);
      }
      throw TimeoutException('the channel list');
    }
    if (whileListed case final meanwhile?) {
      // A request takes its time: others get their turn before it answers.
      await Future<void>.delayed(Duration.zero);
      meanwhile();
    }
    return (
      [
        {
          'id': 'c1',
          'name': 'garden-club',
          'unread_count': unread,
          'last_message_at': _posts.first['created_at'],
        },
      ],
      true,
    );
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async {
    requests += 1;
    pages += 1;
    final posts = _posts
        .where((post) => post['parent_id'] == null)
        .skip(skip)
        .take(limit)
        .toList();
    await page?.future;
    return posts;
  }

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => [
    for (final post in _posts)
      if (post['parent_id'] == messageId) post,
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Socket implements SocketService {
  _Socket(this._server);

  final _Server _server;
  bool inRooms = false;
  bool _connected = true;
  int _held = 0;

  SocketChannelEventHandler? _handler;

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
  bool get isConnected => _connected;

  @override
  String? get signedInUserId => _connected && inRooms ? 'me' : null;

  set isConnected(bool connected) {
    _connected = connected;
    while (connected && _held > 0) {
      _held -= 1;
      emit('events:channel', null);
    }
  }

  // As socket_io_client: what is sent without a connection goes out with it.
  @override
  void emit(String event, dynamic data) {
    if (!_connected) {
      _held += 1;
    } else if (inRooms) {
      _server._readAt = ++_server._now;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
