@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_answer_gone.dart'
    show channelDeletedMessagesProvider;
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    hide ChannelMessages, ChannelTypingUsers;
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/channel_fakes.dart';

/// What `channels.*` adds to the core's channel providers for a window:
/// how the list names and permits each channel, the unread count and the
/// `channels.posted` notice a message from someone else gets (mobile's
/// notification rules), and a list's changes sent as what changed.
void main() {
  late FakeChannelSocket socket;
  late ProviderContainer container;
  late EventBus events;
  late List<EventEnvelope> heard;
  late ChannelsService channels;

  setUp(() {
    socket = FakeChannelSocket();
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(null),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            name: 'Robin',
            role: 'user',
          ),
        ),
        channelsListProvider.overrideWith(ListedChannels.new),
        userPermissionsProvider.overrideWith(
          (ref) async => <String, dynamic>{
            'features': <String, dynamic>{'channels': true},
          },
        ),
      ],
    );
    events = EventBus();
    heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    events.subscribe(
      'window',
      EventSubscription(scopes: <String>[ChannelsService.scopeFor('c1')]),
    );
    channels = ChannelsService(container, events: events);
  });

  tearDown(() => container.dispose());

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test(
    'channels.changed includes a refresh that keeps the previous list',
    () async {
      await container.read(channelsListProvider.future);
      final listed = container.read(channelsListProvider.notifier) as ListedChannels;
      final changes = heard.where(
        (e) => e.event == ConduitEvents.channelsChanged,
      );
      expect(changes, hasLength(1));
      listed.publish(const AsyncLoading());
      expect(container.read(channelsListProvider).hasValue, isTrue);
      expect(changes, hasLength(2));
      listed.publish(const AsyncData([]));
      expect(changes, hasLength(3));
    },
  );

  group('a new channel asked for without a client, by a signed-in account,',
      () {
    late NewChannels api;
    late Completer<ServerConfig?> configRead;
    late ProviderContainer container;
    late ChannelsService channels;
    var back = false;

    setUp(() {
      api = NewChannels();
      back = false;
      configRead = Completer<ServerConfig?>();
      final session = Object();
      container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          socketServiceProvider.overrideWithValue(FakeChannelSocket()),
          apiServiceProvider.overrideWith((ref) => back ? api : null),
          activeServerProvider.overrideWith((ref) => configRead.future),
          openWebUiAuthSessionEpochProvider.overrideWithValue(session),
          settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
          currentUserProvider2.overrideWithValue(null),
          channelsListProvider.overrideWith(ListedChannels.new),
          userPermissionsProvider.overrideWith(
            (ref) async => const <String, dynamic>{},
          ),
        ],
      );
      addTearDown(container.dispose);
      channels = ChannelsService(container, events: EventBus());
    });

    Future<ChannelList> make() => channels.save(
      const ChannelEdit(name: 'Seed swap', private: false),
    );

    test('waits for the one on its way', () async {
      final making = make();
      await pumpEventQueue();
      back = true;
      container.invalidate(apiServiceProvider);
      configRead.complete(null);

      expect((await making).channels.first.name, 'Seed swap');
      expect(api.created, ['Seed swap']);
    });

    test('is refused for want of a connection when none comes', () async {
      final refused = expectLater(
        make(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.connectionFailed,
          ),
        ),
      );
      await pumpEventQueue();
      configRead.completeError(StateError('the settings could not be read'));
      await refused;
    });
  });

  List<ChannelPosted> posted() => <ChannelPosted>[
    for (final envelope in heard)
      if (envelope.event == ConduitEvents.channelsPosted)
        ChannelPosted.fromJson(envelope.payload),
  ];

  int unread(String id) => container
      .read(channelsListProvider)
      .value!
      .singleWhere((c) => c.id == id)
      .unreadCount;

  Map<String, dynamic> message(
    String channelId,
    String id, {
    String author = 'u2',
    String name = 'Juniper',
    String content = 'Seedlings are up',
  }) => <String, dynamic>{
    'channel_id': channelId,
    'channel': <String, dynamic>{'id': channelId, 'name': channelId},
    'data': <String, dynamic>{
      'type': 'message',
      'data': <String, dynamic>{
        'id': id,
        'content': content,
        'user': <String, dynamic>{'id': author, 'name': name},
      },
    },
  };

  // The Mac leaves the description out when its form shows none.
  for (final (sent, description, kept) in [
    ('as it was', 'Sow and swap', 'Sow and swap'),
    ('cleared', null, ''),
  ]) {
    test(
      'a rename with the description $sent keeps the rest of the channel, '
      "and lists the server's answer",
      () async {
        final server = _EditedChannel();
        final api = ApiService(
          serverConfig: _server,
          workerManager: WorkerManager(),
          authToken: 'token-a',
        )..dio.httpClientAdapter = server;
        addTearDown(api.dispose);
        container.updateOverrides([
          socketServiceProvider.overrideWithValue(socket),
          apiServiceProvider.overrideWithValue(api),
          settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          currentUserProvider2.overrideWithValue(null),
          channelsListProvider.overrideWith(ListedChannels.new),
          userPermissionsProvider.overrideWith((ref) async => const {}),
        ]);
        await container.read(channelsListProvider.future);
        (container.read(channelsListProvider.notifier) as ListedChannels).publish(
          AsyncData([Channel.fromJson(_EditedChannel.stored)]),
        );

        final list = await channels.save(
          ChannelEdit(id: 'c1', name: 'seed-swap', description: description),
        );

        expect(server.edits, [
          {
            'name': 'seed-swap',
            'description': kept,
            'is_private': true,
            'data': {'season': 'spring'},
            'meta': {'colour': 'teal'},
          },
        ]);
        final listed = list.channels.single;
        expect(listed.name, 'seed-swap-2');
        expect(listed.description ?? '', kept);
        // What the answer leaves out stays.
        expect(listed.unread, 3);
      },
    );
  }

  test('the list titles a direct message by the others in it', () async {
    final list = await channels.list();
    expect(list.canCreate, isTrue);
    final dm = list.channels.singleWhere((c) => c.id == 'dm1');
    expect(dm.kind, ChannelKind.dm);
    expect(dm.title, 'Juniper');
    expect(dm.canLeave, isTrue);
    expect(dm.canDelete, isFalse);
    final mine = list.channels.singleWhere((c) => c.id == 'c1');
    expect(mine.kind, ChannelKind.group);
    expect(mine.manager && mine.canDelete && mine.canLeave, isTrue);
    final theirs = list.channels.singleWhere((c) => c.id == 'c2');
    expect(theirs.muted, isTrue);
    expect(theirs.manager || theirs.canDelete, isFalse);
  });

  test(
    'someone else posting counts as unread and says whether it alerts',
    () async {
      await container.read(channelsListProvider.future);
      socket.channel(message('c1', 'm1'));
      await settle();
      expect(unread('c1'), 1);
      expect(posted().single.alert, isTrue);
      expect(posted().single.author, 'Juniper');
      expect(posted().single.channelTitle, 'garden-club');

      // A channel set to mentions only counts it, but alerts only when the
      // user is mentioned.
      socket.channel(message('c2', 'm2'));
      socket.channel(
        message(
          'c2',
          'm3',
          content: '${'The beans are up. ' * 20}Over to <@U:me|Robin>',
        ),
      );
      await settle();
      expect(unread('c2'), 2);
      expect(posted().map((p) => p.alert), <bool>[true, false, true]);
      expect(posted().last.mention, isTrue);

      // The user's own message, or one already counted, is not.
      socket.channel(message('c1', 'm4', author: 'me', name: 'Robin'));
      socket.channel(message('c1', 'm1'));
      await settle();
      expect(unread('c1'), 1);
      expect(posted(), hasLength(3));
    },
  );

  test('the channel in front of the user is read as messages come', () async {
    await container.read(channelsListProvider.future);
    await channels.focus('c1');
    expect(socket.emitted.where((e) => e == 'events:channel'), hasLength(1));
    socket.channel(message('c1', 'm5'));
    await settle();
    expect(unread('c1'), 0);
    expect(posted(), isEmpty);
    // Its messages tell the server, once they are loaded and none is missing.
    expect(socket.emitted.where((e) => e == 'events:channel'), hasLength(1));
    // Once it is not, the next one counts.
    await channels.focus(null);
    socket.channel(message('c1', 'm6'));
    await settle();
    expect(unread('c1'), 1);
  });

  test('messages in front of the user count as shown, behind another window '
      'they do not', () async {
    await container.read(channelsListProvider.future);
    await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
    final list = container.read(channelMessagesProvider('c1').notifier);
    int? shown() => container.read(newestShownInChannelsProvider)['c1'];
    void arrives(int at) => list.prependMessage(
      ChannelMessage(id: 'm$at', channelId: 'c1', createdAt: at),
    );

    arrives(1);
    await settle();
    expect(shown(), isNull);
    await channels.focus('c1');
    expect(shown(), 1);
    arrives(2);
    await settle();
    expect(shown(), 2);

    // Loaded behind another window, then brought to the front.
    await channels.focus(null);
    arrives(3);
    await settle();
    expect(shown(), 2);
    await channels.focus('c1');
    expect(shown(), 3);

    // The connection joins its rooms: the list is read again, to tell reads.
    final listed = container.read(channelsListProvider.notifier) as ListedChannels;
    final before = listed.refreshes;
    socket.roomsJoinedHandler!();
    expect(listed.refreshes, before + 1);

    await channels.focus(null);
    arrives(4);
    await settle();
    expect(shown(), 3);
  });

  // Open WebUI's web saves an emoji by its name; earlier app versions saved
  // the emoji itself.
  test('a reaction from the web is sent as its emoji, together with the same '
      'one from the app', () async {
    const query = ChannelMessagesQuery(channelId: 'c1');
    await channels.messages(query);
    container
        .read(channelMessagesProvider('c1').notifier)
        .prependMessage(
          const ChannelMessage(
            id: 'm1',
            channelId: 'c1',
            createdAt: 1,
            reactions: [
              MessageReaction(
                name: '+1',
                count: 1,
                users: [
                  {'id': 'juniper', 'name': 'Juniper'},
                ],
              ),
              MessageReaction(
                name: '👍',
                count: 1,
                users: [
                  {'id': 'me', 'name': 'Robin'},
                ],
              ),
            ],
          ),
        );
    final reactions = (await channels.messages(query))
        .messages
        .single
        .reactions;
    expect(reactions, const [
      ChannelReaction(
        name: '👍',
        count: 2,
        mine: true,
        names: ['Juniper', 'Robin'],
      ),
    ]);
  });

  test('the channel in front goes with the account it was shown for, and stays '
      'while that account signs in again', () async {
    Iterable<String> onScreen() => container.read(shownChannelsProvider).values;
    final account =
        container.read(settledActiveAccountIdProvider.notifier)
            as SettledAccount;
    await container.read(channelsListProvider.future);
    await channels.focus('c1');
    account
      ..settle(null)
      ..settle('account-robin');
    expect(onScreen(), ['c1']);

    account.settle('account-wren');
    expect(onScreen(), isEmpty);
    await channels.focus('c1');
    expect(onScreen(), ['c1']);
  });

  test('the channel in front goes with the window that showed it, and no other '
      'window\'s', () async {
    Iterable<String> onScreen() => container.read(shownChannelsProvider).values;
    await container.read(channelsListProvider.future);
    await channels.focus('c1', window: 'w1');
    await channels.focus('c2', window: 'w2');
    // A window that shows no channel says so, and one that is gone.
    await channels.focus(null, window: 'w1');
    expect(onScreen(), ['c2']);
    channels.forgetWindow('w1');
    expect(onScreen(), ['c2']);
    await channels.focus(null, window: 'w2');
    expect(onScreen(), isEmpty);
    await channels.focus('c2', window: 'w2');
    channels.forgetWindow('w2');
    expect(onScreen(), isEmpty);
  });

  test('a service that goes takes its channel in front with it, and no other '
      'one\'s', () async {
    await container.read(channelsListProvider.future);
    final other = ChannelsService(container, keepsChannelList: false);
    addTearDown(other.dispose);
    await other.focus('c1');
    await channels.focus('c1');
    Iterable<String> onScreen() => container.read(shownChannelsProvider).values;

    channels.dispose();
    expect(onScreen(), ['c1']);
    other.dispose();
    expect(onScreen(), isEmpty);

    container
        .read(channelMessagesProvider('c1').notifier)
        .prependMessage(
          const ChannelMessage(id: 'm1', channelId: 'c1', createdAt: 1),
        );
    await settle();
    expect(container.read(newestShownInChannelsProvider), isEmpty);
  });

  test('Mark as Read on a channel that is not open covers what the list has '
      'of it, once the connection is back too', () async {
    await container.read(channelsListProvider.future);
    final listed = container.read(channelsListProvider.notifier) as ListedChannels;
    listed.publish(
      const AsyncData([
        Channel(id: 'c1', name: 'garden-club', unreadCount: 2, lastMessageAt: 7),
      ]),
    );
    int? shown() => container.read(newestShownInChannelsProvider)['c1'];

    // Opening it reads it too, but nothing of it has been seen yet.
    await channels.focus('c1');
    expect(shown(), isNull);
    await channels.focus(null);

    await channels.markRead('c1');
    expect(shown(), 7);
    expect(unread('c1'), 0);

    // One that came since, counted as it came.
    final event = message('c1', 'm9');
    ((event['data'] as Map)['data'] as Map)['created_at'] = 9;
    socket.channel(event);
    await settle();
    expect(unread('c1'), 1);
    await channels.markRead('c1');
    expect(shown(), 9);
    expect(unread('c1'), 0);
  });

  test('a list a window shows is patched with what changed', () async {
    final opened = await channels.messages(
      const ChannelMessagesQuery(channelId: 'c1'),
    );
    expect(opened.messages, isEmpty);
    final list = container.read(channelMessagesProvider('c1').notifier);
    list.prependMessage(
      const ChannelMessage(
        id: 'm1',
        channelId: 'c1',
        userId: 'u2',
        content: 'Ask <@U:me|Robin>',
        createdAt: 1790000000000,
        user: ChannelMessageUser(id: 'u2', name: 'Juniper'),
      ),
    );
    await settle();
    final added = heard.lastWhere(
      (e) => e.event == ConduitEvents.channelsMessage,
    );
    final change = ChannelMessagesChanged.fromJson(added.payload);
    expect(change.full, isFalse);
    expect(change.upserts.single.id, 'm1');
    expect(change.upserts.single.display, 'Ask **@Robin**');
    expect(change.upserts.single.senderKey, 'u2');
    list.removeMessage('m1');
    await settle();
    final gone = ChannelMessagesChanged.fromJson(
      heard.lastWhere((e) => e.event == ConduitEvents.channelsMessage).payload,
    );
    expect(gone.removed, <String>['m1']);
    expect(gone.upserts, isEmpty);
  });

  group("a thread's first message", () {
    late _ThreadServer server;
    late Object account;

    setUp(() {
      server = _ThreadServer();
      account = Object();
      final api = ApiService(
        serverConfig: _server,
        workerManager: WorkerManager(),
        authToken: 'token-a',
      )..dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      channels.dispose();
      container.dispose();
      container = ProviderContainer(
        overrides: [
          socketServiceProvider.overrideWithValue(socket),
          apiServiceProvider.overrideWithValue(api),
          settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'me',
              username: 'robin',
              email: 'robin@example.com',
              role: 'user',
            ),
          ),
          channelsListProvider.overrideWith(ListedChannels.new),
          userPermissionsProvider.overrideWith((ref) async => const {}),
        ],
      );
      channels = ChannelsService(container, events: events);
    });

    Future<ChannelMessageDto?> root({bool older = false}) async =>
        (await channels.messages(
          ChannelMessagesQuery(channelId: 'c1', parentId: 'm1', older: older),
        )).parent;

    List<ChannelMessagesChanged> told() => [
      for (final e in heard)
        if (e.event == ConduitEvents.channelsMessage)
          if (ChannelMessagesChanged.fromJson(e.payload) case final change
              when change.parentId == 'm1' && !change.full)
            change,
    ];

    Future<void> say(String type, Object data) async {
      socket.channel({
        'channel_id': 'c1',
        'data': {'type': type, 'data': data},
      });
      await pumpEventQueue();
    }

    test('comes with the newest page, when the server gives it', () async {
      expect((await root())?.content, 'Sow in May');
      expect(await root(older: true), isNull);
      server.root = null;
      expect(await root(), isNull);
    });

    test('is never the one an earlier account saw', () async {
      server.page = [server.root!];
      final page = await channels.messages(
        const ChannelMessagesQuery(channelId: 'c1'),
      );
      expect(page.messages.single.content, 'Sow in May');
      account = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      server.root = {...server.root!, 'content': 'Harvest in June'};

      expect((await root())?.content, 'Harvest in June');
    });

    test('keeps its reactions and replies through an edit', () async {
      await root();
      final edited = await channels.editMessage(
        const ChannelMessageEdit(
          channelId: 'c1',
          messageId: 'm1',
          content: 'Sow in April',
        ),
      );
      expect(edited.content, 'Sow in April');
      expect(edited.replyCount, 80);
      expect(edited.reactions.single.name, '🌱');
      expect(edited.user?.name, 'Juniper');
      expect(told().first.upserts.single.content, 'Sow in April');
      expect(told().last.upserts.single, edited);
    });

    test('an edit of a message no list holds, or none any more, answers with '
        'its new words', () async {
      const edit = ChannelMessageEdit(
        channelId: 'c1',
        messageId: 'm1',
        content: 'Sow in April',
      );
      expect((await channels.editMessage(edit)).content, 'Sow in April');

      server.page = [server.root!];
      await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      server.onEdit = () => container
          .read(channelMessagesProvider('c1').notifier)
          .removeMessage('m1');
      final edited = await channels.editMessage(edit);
      expect(edited.content, 'Sow in April');
      expect(edited.user?.name, 'Juniper');
    });

    test('a change is told in the channel and over its thread at once, and '
        'taken back when the server refuses it', () async {
      server.page = [server.root!];
      await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      await root();
      const ref = ChannelMessageRef(channelId: 'c1', messageId: 'm1');
      for (final (change, changed) in [
        (
          () => channels.react(
            const ChannelReact(
              channelId: 'c1',
              messageId: 'm1',
              emoji: '🌱',
              add: true,
            ),
          ),
          (ChannelMessageDto m) => m.reactions.single.mine,
        ),
        (
          () => channels.pin(
            const ChannelPin(channelId: 'c1', messageId: 'm1', pinned: true),
          ),
          (ChannelMessageDto m) => m.pinned,
        ),
        (() => channels.deleteMessage(ref), null),
      ]) {
        heard.clear();
        server.refusal = Completer<void>();
        final answer = change();
        final refused = expectLater(answer, throwsA(anything));
        await pumpEventQueue();
        List<ChannelMessagesChanged> inChannel() => [
          for (final e in heard)
            if (e.event == ConduitEvents.channelsMessage)
              if (ChannelMessagesChanged.fromJson(e.payload) case final change
                  when change.parentId == null)
                change,
        ];
        if (changed == null) {
          expect(inChannel().single.removed, ['m1']);
          // The thread stays open until it is taken.
          expect(told(), isEmpty);
        } else {
          expect(changed(inChannel().single.upserts.single), isTrue);
          expect(changed(told().single.upserts.single), isTrue);
        }
        server.refusal!.complete();
        await refused;
        await pumpEventQueue();
        expect(inChannel(), hasLength(2));
        final back = inChannel().last.upserts.single;
        expect(back.content, 'Sow in May');
        expect(changed?.call(back) ?? false, isFalse);
        if (changed != null) {
          expect(changed(told().last.upserts.single), isFalse);
        }
      }
    });

    List<(String, bool)> saidGone() => [
      for (final e in heard)
        if (e.event == ConduitEvents.channelsAnswerGone)
          if (ChannelAnswerChanged.fromJson(e.payload) case final it)
            (it.messageId, it.gone),
    ];

    Map<String, dynamic> stored(String id) => {
      'id': id,
      'channel_id': 'c1',
      'user_id': 'me',
      'content': 'Rain on Sunday',
      'created_at': 1790000000000000001,
    };
    const rain = ChannelPost(channelId: 'c1', content: 'Rain on Sunday');
    List<ChannelMessagesChanged> inChannel() => [
      for (final e in heard)
        if (e.event == ConduitEvents.channelsMessage)
          if (ChannelMessagesChanged.fromJson(e.payload) case final change
              when change.parentId == null)
            change,
    ];
    Future<void> named(String tempId, Map<String, dynamic> row) =>
        say('message', {'temp_id': tempId, ...row});

    test('a post is told to the windows only once its own has the answer, '
        'which its event is, too', () async {
      await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      heard.clear();
      var toldBefore = -1;
      final answer = channels.post(rain).then((message) {
        toldBefore = inChannel().length;
        return message;
      });
      await pumpEventQueue();
      await named(server.posts.keys.single, stored('m9'));
      expect((await answer).id, 'm9');
      await pumpEventQueue();
      expect(toldBefore, 0);
      expect(inChannel().single.upserts.single.id, 'm9');
      server.posts.values.single.complete(stored('m9'));
      await pumpEventQueue();
      expect(inChannel(), hasLength(1));
    });

    test('a post that failed says under which id, and goes from its window '
        'when the server has it after all', () async {
      await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      heard.clear();
      final failed = expectLater(
        channels.post(rain),
        throwsA(
          isA<RpcError>().having(
            (e) => e.args['sendId'],
            'sendId',
            allOf(isNotNull, isNotEmpty),
          ),
        ),
      );
      await pumpEventQueue();
      final id = server.posts.keys.single;
      server.posts[id]!.complete(null);
      await failed;
      expect(inChannel(), isEmpty);
      await named(id, stored('m9'));
      expect(inChannel().expand((c) => c.upserts).single.id, 'm9');
      expect(inChannel().expand((c) => c.removed), [id]);
    });

    // Words that were kept can answer one that is in no list here.
    for (final gone in [false, true]) {
      test('a post answers its message, in a list here or not, '
          '${gone ? 'and none where it is gone' : 'where it is there'}', () async {
        if (gone) server.root = null;
        final answer = channels.post(
          const ChannelPost(
            channelId: 'c1',
            content: 'Rain on Sunday',
            replyToId: 'm1',
          ),
        );
        // It is asked for first.
        await server.posted.future;
        expect(server.repliedTo, [if (gone) null else 'm1']);
        server.posts.values.single.complete(stored('m9'));
        await answer;
        // Known by the time the answer is there.
        expect(saidGone(), [if (gone) ('m1', true)]);
      });
    }

    group('the message a window answers', () {
      Future<void> answers(String? id, {String window = 'window'}) async {
        channels.answering(
          ChannelAnswering(channelId: 'c1', messageId: id),
          window: window,
        );
        await pumpEventQueue();
      }

      setUp(() async {
        server.page = [server.root!];
        await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      });

      test('is told as gone once it is deleted, and as there again where the '
          'server refuses that', () async {
        await answers('m1');
        expect(saidGone(), isEmpty);
        server.refusal = Completer<void>();
        final refused = expectLater(
          channels.deleteMessage(
            const ChannelMessageRef(channelId: 'c1', messageId: 'm1'),
          ),
          throwsA(anything),
        );
        await pumpEventQueue();
        expect(saidGone(), [('m1', true)]);
        server.refusal!.complete();
        await refused;
        await pumpEventQueue();
        expect(saidGone(), [('m1', true), ('m1', false)]);
      });

      test('is told at once where it is gone already', () async {
        server.root = null;
        await answers('m0');
        expect(saidGone(), [('m0', true)]);
        await answers('m0', window: 'another');
        expect(saidGone(), hasLength(2));
      });

      test('is no more told of once the window answers another, or none, or is '
          'gone', () async {
        for (final leaves in <Future<void> Function()>[
          () => answers('m2'),
          () => answers(null),
          () async => channels.forgetWindow('window'),
        ]) {
          await answers('m1');
          await leaves();
          heard.clear();
          container
              .read(channelDeletedMessagesProvider.notifier)
              .add('m1');
          await pumpEventQueue();
          expect(saidGone().where((it) => it.$1 == 'm1'), isEmpty);
          container.invalidate(channelDeletedMessagesProvider);
          await pumpEventQueue();
        }
      });

      test('is no more asked about once another account is in use', () async {
        final account =
            container.read(settledActiveAccountIdProvider.notifier)
                as SettledAccount;
        await answers('m1');
        account.settle(null);
        container.read(channelDeletedMessagesProvider.notifier).add('m1');
        await pumpEventQueue();
        expect(saidGone(), [('m1', true)]);

        account.settle('another');
        heard.clear();
        container.invalidate(channelDeletedMessagesProvider);
        await pumpEventQueue();
        expect(saidGone(), isEmpty);
      });

      test('chosen while the account signs in again is told of once that is '
          'there, and not once it is another', () async {
        final account =
            container.read(settledActiveAccountIdProvider.notifier)
                as SettledAccount;
        final own = container.read(settledActiveAccountIdProvider);
        for (final (next, isTold) in [(own, true), ('another', false)]) {
          account.settle(null);
          await answers('m1');
          account.settle(next);
          heard.clear();
          container.read(channelDeletedMessagesProvider.notifier).add('m1');
          await pumpEventQueue();
          expect(saidGone(), [if (isTold) ('m1', true)]);
          container.invalidate(channelDeletedMessagesProvider);
          await pumpEventQueue();
        }
      });

      test('stays as another channel of the window closes', () async {
        await answers('m1');
        channels.answering(
          const ChannelAnswering(channelId: 'c2'),
          window: 'window',
        );
        container.read(channelDeletedMessagesProvider.notifier).add('m1');
        await pumpEventQueue();
        expect(saidGone(), [('m1', true)]);
      });
    });

    test('what was not sent comes with the newest page, goes out again as the same '
        'one, and stays away once it is let go of', () async {
      const asked = ChannelMessagesQuery(channelId: 'c1');
      Future<List<ChannelUnsentDto>> unsent({bool older = false}) async =>
          (await channels.messages(asked.copyWith(older: older))).unsent;
      expect(await unsent(), isEmpty);
      for (final words in ['Rain on <@U:u2|Juniper>', 'Sun']) {
        final failed = expectLater(
          channels.post(ChannelPost(channelId: 'c1', content: words)),
          throwsA(anything),
        );
        await pumpEventQueue();
        // Not while it is on its way.
        expect((await unsent()).where((it) => it.message.content == words), isEmpty);
        server.posts.values.last.complete(null);
        await failed;
      }
      final [rain, sun] = await unsent();
      expect(rain.message.content, 'Rain on <@U:u2|Juniper>');
      expect(rain.message.mine, isTrue);
      expect(rain.afterMs, isNotNull);
      expect(await unsent(older: true), isEmpty);
      expect(
        (await channels.messages(
          const ChannelMessagesQuery(channelId: 'c1', parentId: 'm1'),
        )).unsent,
        isEmpty,
      );

      heard.clear();
      await channels.dropUnsent(
        ChannelMessageRef(channelId: 'c1', messageId: sun.message.id),
      );
      await pumpEventQueue();
      expect(inChannel().expand((c) => c.removed), [sun.message.id]);
      expect((await unsent()).single, rain);

      // As a window sends it that has it from here.
      final posted = server.posts.length;
      final again = channels.post(
        ChannelPost(channelId: 'c1', content: rain.message.content),
      );
      await pumpEventQueue();
      expect(await unsent(), isEmpty);
      // Under its own id, so it is the same message.
      expect(server.posts, hasLength(posted));
      heard.clear();
      server.posts[rain.message.id]!.complete(stored('m9'));
      await again;
      expect(await unsent(), isEmpty);
      await pumpEventQueue();
      // Every window that had it from here lets go of it.
      expect(inChannel().expand((c) => c.removed), [rain.message.id]);
    });

    test('a failed post sent again is the same one, which the server is asked '
        'for first', () async {
      await channels.messages(const ChannelMessagesQuery(channelId: 'c1'));
      final failed = expectLater(channels.post(rain), throwsA(anything));
      await pumpEventQueue();
      server.posts.values.single.complete(null);
      await failed;
      final again = channels.post(rain);
      await pumpEventQueue();
      expect(server.posts, hasLength(1));
      server.posts.values.single.complete(stored('m9'));
      expect((await again).id, 'm9');
    });

    test('gives up a reaction under each name it is saved under, and shows '
        'what is left where the server refuses one', () async {
      Map<String, Object?> saved(String name) => {
        'name': name,
        'users': [
          {'id': 'me', 'name': 'Robin'},
        ],
        'count': 1,
      };
      const taken = ChannelReact(
        channelId: 'c1',
        messageId: 'm1',
        emoji: '👍',
        add: false,
      );
      server.root = {
        ...server.root!,
        'reactions': [saved('+1'), saved('👍')],
      };
      expect((await root())!.reactions.single.mine, isTrue);
      server.refuses = '+1';
      await expectLater(channels.react(taken), throwsA(anything));
      expect(server.removed, ['👍']);
      expect(told().last.upserts.single.reactions.single.count, 1);

      server.refuses = null;
      await channels.react(taken);
      expect(server.removed, ['👍', '+1']);
      expect(told().last.upserts.single.reactions, isEmpty);
    });

    test('changes by itself with what the server says of it', () async {
      await root();
      server.asked.clear();
      server.root = {...server.root!, 'reply_count': 81};
      await say('message:reply', {'id': 'm1'});
      expect(told().last.upserts.single.replyCount, 81);
      server.root = {...server.root!, 'reactions': <Object?>[]};
      await say('message:reaction:remove', {'message_id': 'm1'});
      expect(told().last.upserts.single.reactions, isEmpty);
      expect(server.asked, isNot(contains(endsWith('/thread'))));
      final before = told().length;
      await say('message:reply', {'id': 'another'});
      expect(told(), hasLength(before));
      await say('message:delete', {'id': 'm1'});
      expect(told().last.removed, ['m1']);
    });
  });

  test('an app answering the user alone reaches the channel', () async {
    socket.app(<String, dynamic>{
      'app_id': 'a1',
      'app_name': 'Builder',
      'channel_id': 'c1',
      'message_id': 'm9',
      'reply': <String, dynamic>{
        'type': 'download',
        'title': 'Report',
        'content': '# Done',
        'filename': 'report.md',
      },
    });
    socket.app(<String, dynamic>{
      'app_id': 'a1',
      'channel_id': 'c1',
      'message_id': 'm9',
      'reply': <String, dynamic>{'type': 'ack'},
    });
    await settle();
    final replies = <ChannelAppReplyEvent>[
      for (final e in heard)
        if (e.event == ConduitEvents.channelsAppReply)
          ChannelAppReplyEvent.fromJson(e.payload),
    ];
    expect(replies.single.reply.kind, ChannelAppReplyKind.download);
    expect(replies.single.appName, 'Builder');
  });
  test('an answer that holds no messages, as a sign-in proxy gives, is said '
      'at once and asked for once', () async {
    final proxy = _ProxyPage();
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
      authToken: 'token',
    )..dio.httpClientAdapter = proxy;
    final container = ProviderContainer(
      retry: daemonProviderRetry,
      overrides: [
        socketServiceProvider.overrideWithValue(FakeChannelSocket()),
        apiServiceProvider.overrideWithValue(api),
        isOnlineProvider.overrideWithValue(true),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(null),
        channelsListProvider.overrideWith(ListedChannels.new),
      ],
    );
    addTearDown(container.dispose);
    final channels = ChannelsService(container, events: EventBus());

    for (final parent in [null, 'm1']) {
      proxy.asked = 0;
      await expectLater(
        channels.messages(
          ChannelMessagesQuery(channelId: 'c1', parentId: parent),
        ),
        throwsFormatException,
      );
      expect(proxy.asked, 1);
    }
  });

  test("a channel read under one account is not the next one's", () async {
    var account = Object();
    final api = _Api();
    // The account's permissions, read once the test says.
    final permissions = Completer<Map<String, dynamic>>();
    final socket = FakeChannelSocket();
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(api),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            name: 'Robin',
            role: 'user',
          ),
        ),
        channelsListProvider.overrideWith(ListedChannels.new),
        userPermissionsProvider.overrideWith((ref) => permissions.future),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    final channels = ChannelsService(container, events: events);
    await container.read(channelsListProvider.future);
    void anotherAccount() {
      account = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    }

    final expired = throwsA(
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.sessionExpired,
      ),
    );
    const seedSwap = <String, dynamic>{
      'id': 'c9',
      'name': 'seed-swap',
      'type': 'group',
      'user_id': 'u2',
    };

    // The channel arrives once another account is signed in: it is neither
    // made the active channel nor read under that account.
    final opening = channels.open('c9');
    anotherAccount();
    api.channel.complete(seedSwap);
    await expectLater(opening, expired);
    expect(container.read(activeChannelProvider), isNull);
    expect(socket.emitted, isEmpty);

    // A clicked link: its channel goes to the window, or the refusal does.
    Future<ChannelLinkTarget> clicked(String url) => channels.resolveLink(url);
    expect(
      await clicked('https://home.invalid/channels/c9?thread=m7'),
      const ChannelLinkTarget(channelId: 'c9', threadId: 'm7'),
    );
    expect(
      await clicked('https://example.com/channels/c9'),
      const ChannelLinkTarget(),
    );
    api.channel = Completer<Map<String, dynamic>>();
    final following = clicked('/channels/c9');
    anotherAccount();
    api.channel.complete(seedSwap);
    await expectLater(following, expired);
    api.refusal = 403;
    await expectLater(
      clicked('/channels/c9'),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    api.refusal = null;

    // An app's answer for the asker alone comes after the switch.
    final pressing = channels.appAction(
      const ChannelAppAction(channelId: 'c1', messageId: 'm7', actionId: 'go'),
    );
    await Future<void>.delayed(Duration.zero);
    anotherAccount();
    api.interaction.complete(<String, dynamic>{
      'type': 'message',
      'content': 'Your plot is B4',
    });
    await expectLater(pressing, expired);

    // A post in a channel the list doesn't hold yet, read after the switch:
    // no notice for the next account.
    api.channel = Completer<Map<String, dynamic>>();
    socket.channel(message('c9', 'm8'));
    await Future<void>.delayed(Duration.zero);
    anotherAccount();
    api.channel.complete(seedSwap);
    await Future<void>.delayed(Duration.zero);
    expect(
      heard.where((e) => e.event == ConduitEvents.channelsPosted),
      isEmpty,
    );

    // The list, its permissions read only after the switch: not the next
    // account's list, with its flags.
    final listing = channels.list();
    await Future<void>.delayed(Duration.zero);
    anotherAccount();
    permissions.complete(<String, dynamic>{
      'features': <String, dynamic>{'channels': true},
    });
    await expectLater(listing, expired);
  });

  test('channel work waiting on the server when the service is disposed '
      'neither announces nor watches', () async {
    final api = _Api();
    final socket = FakeChannelSocket();
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(api),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            name: 'Robin',
            role: 'user',
          ),
        ),
        channelsListProvider.overrideWith(ListedChannels.new),
        userPermissionsProvider.overrideWith(
          (ref) async => <String, dynamic>{
            'features': <String, dynamic>{'channels': true},
          },
        ),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final heard = <String>[];
    events.tap((event, _, _) => heard.add(event));
    final channels = ChannelsService(container, events: events);
    await container.read(channelsListProvider.future);
    const seedSwap = <String, dynamic>{
      'id': 'c9',
      'name': 'seed-swap',
      'type': 'group',
      'user_id': 'u2',
    };

    // A post in a channel the list doesn't hold yet, and the members of
    // one not open, both still being read from the server.
    socket.channel(message('c9', 'm8'));
    final paging = channels.memberPage(
      const ChannelMemberQuery(channelId: 'c9'),
    );
    channels.dispose();
    heard.clear();
    api.channel.complete(seedSwap);

    await expectLater(
      paging,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.shuttingDown,
        ),
      ),
    );
    expect(container.read(activeChannelProvider), isNull);
    expect(heard, isEmpty);
  });
}

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

/// A server with one private group, which keeps each edit's body, and
/// answers it with the stored row alone, under the name it gave the channel.
final class _EditedChannel implements HttpClientAdapter {
  static const stored = <String, dynamic>{
    'id': 'c1',
    'name': 'garden-club',
    'description': 'Sow and swap',
    'type': 'group',
    'user_id': 'me',
    'is_private': true,
    'data': {'season': 'spring'},
    'meta': {'colour': 'teal'},
    'unread_count': 3,
  };

  final edits = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Map<String, dynamic> answer = stored;
    if (options.method == 'POST') {
      final edit = options.data as Map<String, dynamic>;
      edits.add(edit);
      answer = {...stored, ...edit, 'name': 'seed-swap-2'}
        ..remove('unread_count');
    }
    return ResponseBody.fromString(
      jsonEncode(answer),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A channel's page, and a thread whose first message ([root]) it need not
/// hold.
final class _ThreadServer implements HttpClientAdapter {
  Map<String, dynamic>? root = {
    'id': 'm1',
    'channel_id': 'c1',
    'user_id': 'u2',
    'user': {'id': 'u2', 'name': 'Juniper'},
    'content': 'Sow in May',
    'created_at': 1790000000000000000,
    'reply_count': 80,
    'reactions': [
      {
        'name': 'seedling',
        'users': [
          {'id': 'u3', 'name': 'Rowan'},
        ],
        'count': 1,
      },
    ],
  };
  List<Object?> page = const [];

  /// The reactions taken off [root], and the one it won't take off.
  final removed = <String>[];
  String? refuses;

  /// The paths read.
  final asked = <String>[];

  /// What happens while an edit is out.
  void Function()? onEdit;

  /// The posts, by their `temp_id`: null refuses one.
  final posts = <String, Completer<Object?>>{};

  /// Once the first of them is there.
  final posted = Completer<void>();

  /// What each post answers.
  final repliedTo = <Object?>[];

  /// While set, each change is refused once it completes.
  Completer<void>? refusal;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    final Object? answer;
    if (options.path.endsWith('/messages/post')) {
      final id = (options.data as Map)['temp_id'] as String;
      repliedTo.add((options.data as Map)['reply_to_id']);
      final post = posts[id] = Completer<Object?>();
      if (!posted.isCompleted) posted.complete();
      answer = await post.future;
    } else if (refusal case final refusal? when options.method != 'GET') {
      await refusal.future;
      answer = null;
    } else if (options.path.endsWith('/update')) {
      onEdit?.call();
      // The bare row, as Open WebUI answers an edit.
      answer = {
        'id': 'm1',
        'channel_id': 'c1',
        'user_id': 'u2',
        'content': (options.data as Map)['content'],
        'created_at': 1790000000000000000,
      };
    } else if (options.path.endsWith('/reactions/remove')) {
      final name = (options.data as Map)['name'] as String;
      answer = name == refuses ? null : true;
      if (name != refuses) {
        removed.add(name);
        root = {
          ...root!,
          'reactions': [
            for (final reaction in root!['reactions'] as List<Object?>)
              if ((reaction! as Map)['name'] != name) reaction,
          ],
        };
      }
    } else if (options.path.endsWith('/thread')) {
      answer = const <Object?>[];
    } else if (options.path.endsWith('/messages')) {
      answer = page;
    } else {
      answer = root;
    }
    return ResponseBody.fromString(
      jsonEncode(answer),
      answer == null ? 403 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The server's channel answers, each held until the test completes it.
/// Answers everything with a sign-in page, as if all were well.
final class _ProxyPage implements HttpClientAdapter {
  int asked = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked++;
    return ResponseBody.fromString(
      '<html><body>Sign in</body></html>',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/html'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  var channel = Completer<Map<String, dynamic>>();

  /// The status every channel read is refused with, when set.
  int? refusal;
  final interaction = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (refusal case final status?) {
      final request = RequestOptions(path: '/api/v1/channels/$channelId');
      throw DioException.badResponse(
        statusCode: status,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: status),
      );
    }
    return channel.future;
  }

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async => <String, dynamic>{
    'id': messageId,
    'channel_id': channelId,
    'user_id': 'app-1',
    'content': 'Pick a plot',
    'created_at': 1790000000000,
    'app_id': 'allotments',
    'user': <String, dynamic>{'id': 'app-1', 'name': 'Allotments'},
  };

  @override
  Future<Map<String, dynamic>> createAppInteraction(
    String appId, {
    required String messageId,
    required String actionId,
  }) => interaction.future;
}
