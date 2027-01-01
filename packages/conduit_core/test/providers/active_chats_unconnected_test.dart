import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show newTemporaryChatId;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _server = ServerConfig(
  id: 'test',
  name: 'Test',
  url: 'http://localhost:0',
);

class _Socket implements SocketService {
  @override
  bool isConnected = false;

  /// Takes an event as the server sends it.
  late SocketChatEventHandler tell;

  @override
  ServerConfig get serverConfig => _server;

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    tell = handler;
    return SocketEventSubscription(() {}, handlerId: 'test');
  }

  @override
  Stream<void> get onReconnect => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  /// The chats the server runs a task in; null when it can't be reached.
  Set<String>? running = {};
  final asked = <String>[];

  /// The chats somebody's answer runs in, as the chat list has it.
  Set<String> runningForAnyone = {};
  final activityAsked = <String>[];

  @override
  Future<ChatActivity> checkChatActivity(
    List<String> chatIds, {
    Set<String> waiting = const {},
  }) async {
    activityAsked.addAll(chatIds);
    return (
      active: runningForAnyone.intersection(chatIds.toSet()),
      pendingApproval: <String>{},
    );
  }

  /// The status the server refuses a chat's question with.
  final refused = <String, int>{};

  /// Runs while an answer is on its way.
  void Function()? meanwhile;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    asked.add(chatId);
    final now = running;
    meanwhile?.call();
    if (now == null) throw StateError('unreachable');
    if (refused[chatId] case final status?) {
      final request = RequestOptions(path: '/runs');
      throw DioException.badResponse(
        statusCode: status,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: status),
      );
    }
    return [if (now.contains(chatId)) 'task-$chatId'];
  }
}

class _NoChats extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _Lifecycle implements AppLifecyclePort {
  @override
  AppLifecyclePhase current = AppLifecyclePhase.resumed;

  @override
  Stream<AppLifecyclePhase> get changes => const Stream.empty();
}

void main() {
  late _Socket socket;
  late _Api api;
  late _Lifecycle lifecycle;

  setUp(() {
    socket = _Socket();
    api = _Api();
    lifecycle = _Lifecycle();
  });

  /// The app with chat `c1` marked as its request marks it, once the server
  /// took the job.
  Future<({Set<String> Function() marked, ActiveChatIds chats})> answering({
    bool socketThere = true,
  }) async {
    final container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socketThere ? socket : null),
        apiServiceProvider.overrideWithValue(api),
        appLifecycleProvider.overrideWithValue(lifecycle),
        conversationsProvider.overrideWith(_NoChats.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(activeChatsSyncProvider, (_, _) {});
    await Future<void>.delayed(const Duration(seconds: 1));
    final chats = container.read(activeChatIdsProvider.notifier);
    api.running = {'c1'};
    chats.setActive('c1');
    return (marked: () => container.read(activeChatIdsProvider), chats: chats);
  }

  Future<void> pass(int seconds) =>
      Future<void>.delayed(Duration(seconds: seconds));

  for (final socketThere in [true, false]) {
    test('without a live connection (${socketThere ? 'refused' : 'none'}), a '
        'chat is answering until the server runs nothing in it', () {
      onFakeTime(() async {
        final app = await answering(socketThere: socketThere);
        await pass(60);
        check(app.marked()).deepEquals({'c1'});

        // Stopped or done: no event says so.
        api.running = {};
        await pass(4);
        check(app.marked()).isEmpty();

        final asked = api.asked.length;
        await pass(60);
        check(api.asked).length.equals(asked);
      });
    });
  }

  test('with one, the server says it and is not asked', () {
    onFakeTime(() async {
      socket.isConnected = true;
      final app = await answering();
      api.running = {};
      await pass(60);
      check(api.asked).isEmpty();
      check(app.marked()).deepEquals({'c1'});

      // The connection goes while the chat answers.
      socket.isConnected = false;
      await pass(4);
      check(app.marked()).isEmpty();
    });
  });

  test('with one, a chat whose answer ended here is asked for until nobody\'s '
      'runs in it, also past a new list', () {
    onFakeTime(() async {
      socket.isConnected = true;
      final app = await answering();
      app.chats
        ..setActive('c2')
        ..answerEnded('c1')
        ..answerEnded('unmarked');
      // Another person's runs on, which this account's tasks don't show.
      api
        ..running = {}
        ..runningForAnyone = {'c1'};
      await pass(20);
      check(app.marked()).deepEquals({'c1', 'c2'});
      app.chats.setAll({'c1', 'c2'});
      api.runningForAnyone = {};
      final asked = api.activityAsked.length;
      check(asked).isLessThan(4);
      await pass(31);
      check(app.marked()).deepEquals({'c2'});
      check(api.asked).isEmpty();
      check(api.activityAsked.toSet()).deepEquals({'c1'});
      check(app.chats.endedHere).isEmpty();
    });
  });

  test('the server\'s word that nothing runs in a chat is told, also when its '
      'mark went with the answer, and a mark that is only cleared is not', () {
    onFakeTime(() async {
      socket.isConnected = true;
      final app = await answering();
      final idle = <String>[];
      app.chats.idle.listen(idle.add);

      // The list says that no answer runs, while the server still makes the
      // title and the follow-ups.
      app.chats.answerEnded('c1');
      await pass(4);
      check(app.marked()).isEmpty();
      check(idle).deepEquals(['c1']);
      await pass(45);
      check(idle).deepEquals(['c1']);
      socket.tell({
        'chat_id': 'c1',
        'data': {
          'type': 'chat:active',
          'data': {'active': false},
        },
      }, null);
      check(idle).deepEquals(['c1', 'c1']);

      // A new list without it says so too, an account change does not.
      app.chats
        ..setActive('c2')
        ..setAll({}, since: app.chats.mark());
      check(idle.removeLast()).equals('c2');
      app.chats
        ..setActive('c2')
        ..clear(app.chats.mark())
        ..setActive('c2')
        ..setAll({});
      check(app.marked()).isEmpty();
      check(idle).deepEquals(['c1', 'c1']);
    });
  });

  test('without one for a while, a chat whose answer ended here is still asked '
      'for until nobody\'s runs in it', () {
    onFakeTime(() async {
      socket.isConnected = true;
      final app = await answering();
      app.chats.answerEnded('c1');
      api
        ..running = {}
        ..runningForAnyone = {'c1'};
      await pass(4);
      for (final connected in [false, true]) {
        socket.isConnected = connected;
        await pass(31);
        check(app.marked()).deepEquals({'c1'});
        check(app.chats.endedHere).deepEquals({'c1'});
      }
      api.runningForAnyone = {};
      await pass(31);
      check(app.marked()).isEmpty();
      check(api.asked).isEmpty();
    });
  });

  test('a server out of reach says nothing of the answer', () {
    onFakeTime(() async {
      final app = await answering();
      api.running = null;
      await pass(60);
      check(app.marked()).deepEquals({'c1'});
      check(api.asked.length).isLessThan(8);
      api.running = {};
      await pass(31);
      check(app.marked()).isEmpty();
    });
  });

  // 404 is a proxy's, or that of a server without the route.
  for (final status in [404, 500]) {
    test('a chat refused with $status keeps its mark, and no other from being '
        'asked for', () {
      onFakeTime(() async {
        final app = await answering();
        app.chats.setActive('c2');
        api
          ..refused['c1'] = status
          ..running = {'c2'};
        await pass(4);
        check(app.marked()).deepEquals({'c1', 'c2'});
        // It is asked for as soon as before.
        api.running = {};
        await pass(4);
        check(app.marked()).deepEquals({'c1'});
        // Alone, it is asked for ever less often.
        final asked = api.asked.length;
        await pass(60);
        check(api.asked.length - asked).isLessThan(8);
      });
    });
  }

  test('a server behind a proxy that can\'t reach it is asked about one chat '
      'at a time', () {
    onFakeTime(() async {
      final app = await answering();
      app.chats.setActive('c2');
      api.refused.addAll({'c1': 502, 'c2': 502});
      await pass(4);
      check(api.asked).deepEquals(['c1']);
      check(app.marked()).deepEquals({'c1', 'c2'});
    });
  });

  test('a temporary chat is asked for by its session\'s id, one that is not on '
      'the server yet is not', () {
    onFakeTime(() async {
      final app = await answering();
      final temporary = newTemporaryChatId('session-1');
      app.chats
        ..setActive('local:0b7e3a52-55c1-4c1e-8f0a-2f6f1f6f9d11')
        ..setActive(temporary);
      api.running = {temporary};
      await pass(4);
      check(app.marked()).contains(temporary);
      api.running = {};
      await pass(20);
      check(api.asked.toSet()).deepEquals({'c1', temporary});
      check(app.marked())
          .deepEquals({'local:0b7e3a52-55c1-4c1e-8f0a-2f6f1f6f9d11'});
    });
  });

  test('what ended while nothing was heard is asked for once more as the live '
      'connection comes', () {
    onFakeTime(() async {
      final app = await answering();
      api.running = null;
      await pass(20);
      socket.isConnected = true;
      api.running = {'c1'};
      await pass(31);
      check(app.marked()).deepEquals({'c1'});

      // From here on the connection says it.
      final asked = api.asked.length;
      await pass(60);
      check(api.asked).length.equals(asked);
    });
    onFakeTime(() async {
      socket.isConnected = false;
      final app = await answering();
      api.running = null;
      await pass(20);
      socket.isConnected = true;
      api.running = {};
      await pass(31);
      check(app.marked()).isEmpty();
    });
  });

  test('an answer begun meanwhile keeps its mark', () {
    onFakeTime(() async {
      final app = await answering();
      api.running = {};
      api.meanwhile = () {
        api
          ..meanwhile = null
          ..running = {'c1'};
        app.chats.setActive('c1');
      };
      await pass(20);
      check(app.marked()).deepEquals({'c1'});
    });
  });

  test('nothing is asked while the app is in the background', () {
    onFakeTime(() async {
      final app = await answering();
      lifecycle.current = AppLifecyclePhase.paused;
      api.running = {};
      await pass(60);
      check(api.asked).isEmpty();
      lifecycle.current = AppLifecyclePhase.resumed;
      await pass(4);
      check(app.marked()).isEmpty();
    });
  });
}
