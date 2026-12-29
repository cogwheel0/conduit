@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    hide ChannelMessages, ChannelTypingUsers;
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'support/channel_fakes.dart';

const _server = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://owui.example.test',
);

DioException _refusal(String path, int status) {
  final request = RequestOptions(path: path);
  return DioException.badResponse(
    statusCode: status,
    requestOptions: request,
    response: Response(requestOptions: request, statusCode: status),
  );
}

/// Channels whose posts are pages of messages, or a thread's when named
/// `channel/thread`, newest first. Counts the pages asked for.
final class _Posts extends ApiService {
  _Posts() : super(serverConfig: _server, workerManager: WorkerManager());

  final posts = <String, List<Map<String, dynamic>>>{};
  final asked = <String>[];

  /// Holds the next pages until completed, or fails them.
  Completer<void>? held;

  /// The status the pages are refused with.
  int? refused;

  /// The threads' pages alone, as [refused].
  int? refusedThreads;

  /// Whether the channel's details are refused, too.
  bool refusedDetails = false;

  /// Holds the channel's details until completed.
  Completer<void>? heldDetails;

  /// Holds a message read by its id until completed.
  Completer<void>? heldMessage;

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
    final status = refused ?? (key.contains('/') ? refusedThreads : null);
    if (status != null) throw _refusal(key, status);
    return page;
  }

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    asked.add('$channelId as such');
    await heldDetails?.future;
    if (refusedDetails) throw _refusal(channelId, 403);
    return <String, dynamic>{'id': channelId, 'name': channelId};
  }

  @override
  Future<Map<String, dynamic>?> getChannelMessage(
    String channelId,
    String messageId,
  ) async {
    await heldMessage?.future;
    return posts[channelId]!.firstWhere((post) => post['id'] == messageId);
  }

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
      late bool authenticated;

      /// How soon a failed read is tried again: later than a test ends.
      late Duration again;

      List<Override> account() => [
        socketServiceProvider.overrideWithValue(socket),
        apiServiceProvider.overrideWithValue(api),
        isOnlineProvider.overrideWithValue(true),
        settledActiveAccountIdProvider.overrideWith(SettledAccount.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(authenticated),
        channelsListProvider.overrideWith(ListedChannels.new),
        userPermissionsProvider.overrideWith((ref) async => const {}),
      ];

      void signIn() => container.updateOverrides(account());

      setUp(() async {
        authenticated = false;
        again = const Duration(days: 1);
        api = _Posts()..post('c1', 'm1');
        if (thread != null) api.post('c1', 'r1', thread: thread);
        socket = FakeChannelSocket();
        container = ProviderContainer(
          retry: (count, error) => daemonProviderRetry(count, error) == null
              ? null
              : again,
          overrides: account(),
        );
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

      /// The ids of the messages the window was told of, new or gone.
      List<String> posted() => [
        for (final change in changes())
          for (final message in change.upserts) message.id,
      ];
      List<String> removed() => [
        for (final change in changes()) ...change.removed,
      ];

      test('shows what was posted while another was open', () async {
        final first = await open('c1');
        await open('c2');
        socket.channel(api.post('c1', 'missed', thread: thread));
        await pumpEventQueue();
        heard.clear();

        // What was known at once, then what was missed.
        final held = api.held = Completer<void>();
        check(await open('c1')).deepEquals(first);
        held.complete();
        await pumpEventQueue();
        check(changes()).single.has((c) => c.full, 'full').isFalse();
        check(posted()).deepEquals(['missed']);
        check(removed()).isEmpty();
        check(await open('c1')).deepEquals(['missed', ...first]);
      });

      test('keeps what was known when it cannot be read, and reads it the next '
          'time', () async {
        final first = await open('c1');
        await open('c2');
        api.post('c1', 'missed', thread: thread);
        final held = api.held = Completer<void>();
        check(await open('c1')).deepEquals(first);
        await pumpEventQueue();
        held.completeError(TimeoutException('the page'));
        await pumpEventQueue();
        api.held = null;

        check(await open('c1')).deepEquals(first);
        await pumpEventQueue();
        check(await open('c1')).deepEquals(['missed', ...first]);
      });

      test('says at once why it cannot be read, asks again when it is asked, '
          'and tells once it can', () async {
        Future<String?> failure() async {
          try {
            await channels.messages(
              ChannelMessagesQuery(channelId: 'c1', parentId: thread),
            );
            return null;
          } on RpcError catch (error) {
            return error.code;
          } on Object {
            return 'its own answer';
          }
        }

        for (final (error, code) in [
          (TimeoutException('the page'), ConduitErrorCodes.connectionFailed),
          (StateError('no list'), 'its own answer'),
        ]) {
          final held = api.held = Completer<void>();
          final failed = failure();
          await pumpEventQueue();
          final asked = api.asked.length;
          held.completeError(error);
          check(await failed).equals(code);
          check(api.asked).length.equals(asked);
        }

        // Tried again by itself: whoever was told of the failure hears of it.
        again = Duration.zero;
        final held = api.held = Completer<void>();
        final failed = failure();
        await pumpEventQueue();
        heard.clear();
        api.held = null;
        held.completeError(TimeoutException('the page'));
        check(await failed).equals(ConduitErrorCodes.connectionFailed);
        await pumpEventQueue();
        check(changes()).single.has((c) => c.full, 'full').isTrue();
        check(await failure()).isNull();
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
        check(answered).isFalse();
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
          check(await open('c1')).contains('missed');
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
        check(posted()).deepEquals(['missed']);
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
        check(posted()).deepEquals(['missed']);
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
          check((await older).messages).length.equals(72);
          await pumpEventQueue();
          check(await open('c1')).length.equals(72);
        },
      );

      test('gives the older ones that are asked for though it cannot be read '
          'again', () async {
        for (var i = 0; i < 70; i++) {
          api.post('c1', 'p$i', thread: thread);
        }
        await open('c1');
        await open('c2');
        final page = api.held = Completer<void>();
        await open('c1');
        await pumpEventQueue();
        api.held = null;
        List<ChannelMessageDto>? older;
        unawaited(
          channels
              .messages(
                ChannelMessagesQuery(
                  channelId: 'c1',
                  parentId: thread,
                  older: true,
                ),
              )
              .then((read) => older = read.messages),
        );
        await pumpEventQueue();
        page.completeError(TimeoutException('the page'));
        // Long before the page is tried again.
        await pumpEventQueue();
        check(older).isNotNull().length.equals(71);
      });

      test('says that the server refuses it also to who waits for older '
          'ones', () async {
        await open('c1');
        await open('c2');
        final page = api.held = Completer<void>();
        await open('c1');
        await pumpEventQueue();
        final older = check(
          channels.messages(
            ChannelMessagesQuery(
              channelId: 'c1',
              parentId: thread,
              older: true,
            ),
          ),
        ).throws<DioException>();
        await pumpEventQueue();
        api.held = null;
        page.completeError(_refusal('c1', 403));
        await older;
      });

      test('tells of no older ones as removed when it starts over from the '
          'newest page', () async {
        for (var i = 0; i < 70; i++) {
          api.post('c1', 'p$i', thread: thread);
        }
        await open('c1');
        await channels.messages(
          ChannelMessagesQuery(channelId: 'c1', parentId: thread, older: true),
        );
        await open('c2');
        socket.channel(api.post('c1', 'missed', thread: thread));
        heard.clear();
        check(await open('c1')).length.equals(71);
        await pumpEventQueue();
        check(removed()).isEmpty();
        check(changes()).single.has((c) => c.full, 'full').isTrue();
        check(await open('c1')).length.equals(50);
      });

      if (thread == null) {
        for (final (name, status, refuses) in [
          ('it is refused', 403, true),
          ('it is gone', 404, true),
          ('nothing where the read only failed', 500, false),
        ]) {
          test('says $name', () async {
            authenticated = true;
            signIn();
            await open('c1');
            await open('c2');
            final lists = container.read(channelsListProvider.notifier);
            final read = (lists as ListedChannels).refreshes;
            heard.clear();
            api.refused = status;
            check(await open('c1')).deepEquals(['m1']);
            await pumpEventQueue();
            // The window asks for all of it again, and is told.
            check([for (final change in changes()) change.full])
                .deepEquals([if (refuses) true]);
            check(lists.refreshes - read).equals(refuses ? 1 : 0);
            if (!refuses) return check(await open('c1')).deepEquals(['m1']);
            Future<void> notFound(Future<Object?> asked) =>
                check(asked).throws<RpcError>(
                  (error) => error
                      .has((it) => it.code, 'code')
                      .equals(ConduitErrorCodes.notFound),
                );
            const query = ChannelMessagesQuery(channelId: 'c1');
            await notFound(channels.messages(query));
            await notFound(channels.messages(query));
            api.refusedDetails = true;
            await notFound(channels.open('c1'));
            check(lists.refreshes - read).equals(1);
            // Let in again: its details end it, and the list has it back.
            api
              ..refused = null
              ..refusedDetails = false;
            await channels.open('c1');
            await pumpEventQueue();
            check(lists.refreshes - read).equals(2);
            check(await open('c1')).deepEquals(['m1']);
            await pumpEventQueue();
            check(lists.refreshes - read).equals(2);
            // And it can be refused once more.
            heard.clear();
            api.refusedDetails = true;
            await notFound(channels.open('c1'));
            await pumpEventQueue();
            check([for (final change in changes()) change.full])
                .deepEquals([true]);
            check(lists.refreshes - read).equals(3);
          });
        }

        test('a refusal is of the account that asked', () async {
          authenticated = true;
          signIn();
          await open('c1');
          final lists = container.read(channelsListProvider.notifier);
          final read = (lists as ListedChannels).refreshes;
          heard.clear();
          final held = api.heldDetails = Completer<void>();
          api.refusedDetails = true;
          final before = check(channels.open('c1')).throws<RpcError>(
            (error) => error
                .has((it) => it.code, 'code')
                .equals(ConduitErrorCodes.sessionExpired),
          );
          await pumpEventQueue();
          api = _Posts()..post('c1', 'theirs');
          signIn();
          held.complete();
          await before;
          await pumpEventQueue();
          check(container.read(channelRefusedProvider('c1'))).isFalse();
          // Their own messages are announced, which say if there are more.
          check(changes().where((change) => change.hasOlder == null)).isEmpty();
          final now = container.read(channelsListProvider.notifier);
          check((now as ListedChannels).refreshes - read).equals(0);
        });
      }

      test('gives out nothing kept once the server has refused it', () async {
        await open('c1');
        await open('c2');
        api.refused = 403;
        await open('c1');
        await pumpEventQueue();
        // Each time asked for once.
        int asked(String key) =>
            api.asked.where((other) => other == key).length;
        api.asked.clear();
        await check(open('c1')).throws<DioException>();
        check(asked('c1')).equals(1);
        api.refused = null;
        api.asked.clear();
        check(await open('c1')).isNotEmpty();
        check(asked('c1')).equals(1);
        if (thread != null) check(asked('c1/$thread')).equals(1);
      });

      test(
        'shows what was posted before the connection was in the rooms',
        () async {
          socket.signedInUserId = null;
          await open('c1');
          api.post('c1', 'missed', thread: thread);
          heard.clear();
          socket.signedInUserId = 'me';
          container.read(channelsListProvider.notifier).onRoomsJoined();
          await pumpEventQueue();
          check(posted()).deepEquals(['missed']);
        },
      );

      if (thread != null) {
        test('refused alone, it asks the channel once and says nothing of it',
            () async {
          authenticated = true;
          signIn();
          await open('c1');
          await open('c2');
          final lists = container.read(channelsListProvider.notifier);
          final read = (lists as ListedChannels).refreshes;
          heard.clear();
          api
            ..refusedThreads = 404
            ..asked.clear();
          List<Object?> told() => [
            for (final event in heard)
              if (event.event == ConduitEvents.channelsMessage)
                (event.payload['parentId'], event.payload['full']),
          ];
          // As the window does: told of all of it, it reads both again.
          var rounds = 0;
          do {
            heard.clear();
            rounds += 1;
            await open('c1').then<void>((_) {}, onError: (_) {});
            await pumpEventQueue();
          } while (told().isNotEmpty && rounds < 5);
          check(rounds).equals(1);
          check(lists.refreshes - read).equals(0);
          check(container.read(channelRefusedProvider('c1'))).isFalse();
          check(api.asked.where((key) => key == 'c1/m1')).length.equals(1);
          // As it was opened, and for the refusal.
          check(api.asked.where((key) => key == 'c1 as such')).length.equals(2);

          // With its channel, it is the channel that is refused.
          api.refusedDetails = true;
          await channels
              .messages(
                const ChannelMessagesQuery(channelId: 'c1', parentId: 'm1'),
              )
              .then<void>((_) {}, onError: (_) {});
          await pumpEventQueue();
          check(told()).deepEquals([(null, true)]);
          check(lists.refreshes - read).equals(1);
        });

        test(
          'is answered before what was missed follows, however long its first '
          'message takes',
          () async {
            // Older than the channel's page: read by its id.
            for (var i = 0; i < 60; i++) {
              api.post('c1', 'p$i');
            }
            await open('c1');
            await open('c2');
            socket.channel(api.post('c1', 'missed', thread: thread));
            heard.clear();
            final root = api.heldMessage = Completer<void>();
            final again = open('c1');
            await pumpEventQueue();
            check(posted()).isEmpty();
            root.complete();
            await again;
            await pumpEventQueue();
            check(posted()).deepEquals(['missed']);
          },
        );
      }

      test('asks for nothing more once the account is another', () async {
        api.held = Completer<void>();
        final before = check(open('c1')).throws<RpcError>(
          (error) => error
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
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
        check(api.asked).isEmpty();
        check(changes()).isEmpty();
      });

      test('is not read again when it was listened to all along', () async {
        await open('c1');
        await pumpEventQueue();
        api.asked.clear();
        socket.channel(api.post('c1', 'heard', thread: thread));
        await pumpEventQueue();
        check(await open('c1')).contains('heard');
        await pumpEventQueue();
        check(api.asked).not((it) => it.contains(key));
      });
    });
  }
}
