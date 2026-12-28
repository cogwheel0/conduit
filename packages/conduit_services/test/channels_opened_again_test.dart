@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    hide ChannelMessages, ChannelTypingUsers;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/channel_fakes.dart';

const _server = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://owui.example.test',
);

/// Channels whose posts are pages of messages, or a thread's when named
/// `channel/thread`, newest first. Counts the pages asked for.
final class _Posts extends ApiService {
  _Posts() : super(serverConfig: _server, workerManager: WorkerManager());

  final posts = <String, List<Map<String, dynamic>>>{};
  final asked = <String>[];

  /// Holds the next pages until completed, or fails them.
  Completer<void>? held;

  Map<String, dynamic> post(String channelId, String id, {String? thread}) {
    final list = posts[thread == null ? channelId : '$channelId/$thread'] ??=
        <Map<String, dynamic>>[];
    final json = <String, dynamic>{
      'id': id,
      'channel_id': channelId,
      'parent_id': thread,
      'content': id,
      'created_at': list.length + 1,
      'user': <String, dynamic>{'id': 'u2', 'name': 'Juniper'},
    };
    list.insert(0, json);
    return <String, dynamic>{
      'channel_id': channelId,
      'data': <String, dynamic>{'type': 'message', 'data': json},
    };
  }

  Future<List<Map<String, dynamic>>> _page(
    String key,
    int skip,
    int limit,
  ) async {
    asked.add(key);
    final page = [...?posts[key]?.skip(skip).take(limit)];
    await held?.future;
    return page;
  }

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => <String, dynamic>{'id': channelId, 'name': channelId};

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) => _page(channelId, skip, limit);

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) => _page('$channelId/$messageId', skip, limit);
}

/// A channel, or a thread in it, that was open before: what is known shows at
/// once, and what was missed meanwhile follows.
void main() {
  late FakeChannelSocket socket;
  late ProviderContainer container;
  late List<EventEnvelope> heard;
  late ChannelsService channels;

  for (final (name, thread) in [('a channel', null), ('a thread', 'm1')]) {
    final key = thread == null ? 'c1' : 'c1/$thread';

    group('$name opened again', () {
      late _Posts api;

      List<Override> account() => [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(api),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(null),
        channelsListProvider.overrideWith(ListedChannels.new),
        userPermissionsProvider.overrideWith((ref) async => const {}),
      ];

      void signIn() => container.updateOverrides(account());

      setUp(() async {
        api = _Posts()..post('c1', 'm1');
        if (thread != null) api.post('c1', 'r1', thread: thread);
        socket = FakeChannelSocket();
        container = ProviderContainer(overrides: account());
        addTearDown(container.dispose);
        heard = <EventEnvelope>[];
        final events = EventBus()
          ..attach('window', heard.add)
          ..subscribe(
            'window',
            EventSubscription(scopes: <String>[ChannelsService.scopeFor('c1')]),
          );
        channels = ChannelsService(container, events: events);
        await container.read(channelsListProvider.future);
      });

      /// As a window opens it: the channel, and the thread beside it.
      Future<List<String>> open(String channelId) async {
        await channels.open(channelId);
        var shown = await channels.messages(
          ChannelMessagesQuery(channelId: channelId),
        );
        if (thread != null && channelId == 'c1') {
          shown = await channels.messages(
            ChannelMessagesQuery(channelId: channelId, parentId: thread),
          );
        }
        return [for (final message in shown.messages) message.id];
      }

      List<ChannelMessagesChanged> changes() => [
        for (final event in heard)
          if (event.event == ConduitEvents.channelsMessage)
            if (ChannelMessagesChanged.fromJson(event.payload) case final change
                when change.parentId == thread)
              change,
      ];

      test('shows what was posted while another was open', () async {
        final first = await open('c1');
        await open('c2');
        socket.channel(api.post('c1', 'missed', thread: thread));
        await pumpEventQueue();
        heard.clear();

        // What was known at once, then what was missed.
        final held = api.held = Completer<void>();
        expect(await open('c1'), first);
        held.complete();
        await pumpEventQueue();
        expect(changes().single.full, isFalse);
        expect(changes().single.upserts.map((m) => m.id), ['missed']);
        expect(changes().single.removed, isEmpty);
        expect(await open('c1'), ['missed', ...first]);
      });

      test('keeps what was known when it cannot be read, and reads it the next '
          'time', () async {
        final first = await open('c1');
        await open('c2');
        api.post('c1', 'missed', thread: thread);
        final held = api.held = Completer<void>();
        expect(await open('c1'), first);
        await pumpEventQueue();
        held.completeError(TimeoutException('the page'));
        await pumpEventQueue();
        api.held = null;

        expect(await open('c1'), first);
        await pumpEventQueue();
        expect(await open('c1'), ['missed', ...first]);
      });

      test('shows nothing the account before had read', () async {
        await open('c1');
        final held = api.held = Completer<void>();
        signIn();
        var answered = false;
        unawaited(
          channels
              .messages(ChannelMessagesQuery(channelId: 'c1', parentId: thread))
              .then((_) => answered = true, onError: (_) => answered = false),
        );
        await pumpEventQueue();
        held.completeError(TimeoutException('the page'));
        await pumpEventQueue();
        final again = channels.messages(
          ChannelMessagesQuery(channelId: 'c1', parentId: thread),
        );
        unawaited(
          again.then((_) => answered = true, onError: (_) => answered = false),
        );
        await pumpEventQueue();
        expect(answered, isFalse);
      });

      test(
        'shows what was posted after it was left while it was read',
        () async {
          final held = api.held = Completer<void>();
          final first = open('c1');
          await pumpEventQueue();
          final other = channels.open('c2');
          await pumpEventQueue();
          socket.channel(api.post('c1', 'missed', thread: thread));
          held.complete();
          await first;
          await other;
          await open('c1');
          await pumpEventQueue();
          expect(await open('c1'), contains('missed'));
        },
      );

      test('shows what was posted while another was open, though it was read '
          'again meanwhile', () async {
        await open('c1');
        await open('c2');
        // As after a renewed sign-in, or with other settings of the server.
        thread == null
            ? container.invalidate(channelMessagesProvider('c1'))
            : container.invalidate(threadMessagesProvider('c1', thread));
        container.read(channelsListProvider.notifier).onRoomsJoined();
        await pumpEventQueue();
        socket.channel(api.post('c1', 'missed', thread: thread));
        heard.clear();

        await open('c1');
        await pumpEventQueue();
        expect(changes().single.upserts.map((m) => m.id), ['missed']);
      });

      test('shows what was posted while it was left, and it was opened again '
          'before its page was there', () async {
        final page = api.held = Completer<void>();
        final first = open('c1');
        await pumpEventQueue();
        if (thread != null) {
          // The channel's own page is there, the thread's is not.
          api.held = Completer<void>();
          page.complete();
          await pumpEventQueue();
        }
        final other = channels.open('c2');
        await pumpEventQueue();
        socket.channel(api.post('c1', 'missed', thread: thread));
        final again = open('c1');
        await pumpEventQueue();
        api.held!.complete();
        await [first, other, again].wait;
        await pumpEventQueue();
        expect(changes().expand((c) => c.upserts).map((m) => m.id), ['missed']);
      });

      test(
        'keeps the older ones that are asked for while it is read again',
        () async {
          for (var i = 0; i < 70; i++) {
            api.post('c1', 'p$i', thread: thread);
          }
          await open('c1');
          await open('c2');
          socket.channel(api.post('c1', 'missed', thread: thread));
          final page = api.held = Completer<void>();
          await open('c1');
          await pumpEventQueue();
          api.held = null;
          final older = channels.messages(
            ChannelMessagesQuery(
              channelId: 'c1',
              parentId: thread,
              older: true,
            ),
          );
          await pumpEventQueue();
          page.complete();
          expect((await older).messages, hasLength(72));
          await pumpEventQueue();
          expect(await open('c1'), hasLength(72));
        },
      );

      test('asks for nothing more once the account is another', () async {
        api.held = Completer<void>();
        final before = expectLater(
          open('c1'),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
        await pumpEventQueue();
        final held = api.held!;
        api = _Posts()..post('c1', 'theirs', thread: thread);
        signIn();
        await pumpEventQueue();
        api.asked.clear();
        heard.clear();
        held.complete();
        await before;
        await pumpEventQueue();
        expect(api.asked, isEmpty);
        expect(changes(), isEmpty);
      });

      test('is not read again when it was listened to all along', () async {
        await open('c1');
        await pumpEventQueue();
        api.asked.clear();
        socket.channel(api.post('c1', 'heard', thread: thread));
        await pumpEventQueue();
        expect(await open('c1'), contains('heard'));
        await pumpEventQueue();
        expect(api.asked, isNot(contains(key)));
      });
    });
  }
}
