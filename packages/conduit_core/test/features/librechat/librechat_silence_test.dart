import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_turn_runner.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/connectivity_port.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

final class _Lifecycle implements AppLifecyclePort {
  final _changes = StreamController<AppLifecyclePhase>.broadcast(sync: true);
  @override
  AppLifecyclePhase? current = AppLifecyclePhase.resumed;
  @override
  Stream<AppLifecyclePhase> get changes => _changes.stream;
  void go(AppLifecyclePhase phase) => _changes.add(current = phase);
}

final class _Network implements ConnectivityPort {
  final _changes = StreamController<bool>.broadcast(sync: true);
  @override
  Future<bool> hasNetworkInterface() async => true;
  @override
  Stream<bool> get onChanged => _changes.stream;
  void change({bool online = true}) => _changes.add(online);
}

/// A reply whose stream says nothing: a long thought, or a dead connection.
void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late LibreChatHttpClient client;
  late _Lifecycle lifecycle;
  late _Network network;
  late List<StreamController<Uint8List>> streams;
  late List<LibreChatTurnUpdate> updates;
  late int asked;

  /// What the status route answers; null where the server can't be reached.
  late Map<String, Object?>? status;

  /// Runs once the status route has answered.
  void Function()? afterAnswer;

  setUp(() async {
    afterAnswer = null;
    fake = FakeLibreChatServer()..addUser();
    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    client = LibreChatHttpClient(
      server: server,
      adapter: fake,
      session: LibreChatSessionHandle(
        session: signedIn.session,
        store: InMemoryLibreChatSessionStore(),
        renew: auth.renew,
      ),
    );
    lifecycle = _Lifecycle();
    network = _Network();
    streams = [];
    updates = [];
    asked = 0;
    fake
      ..on('GET', '/api/agents/chat/stream/c1', (request, match) {
        if (status case {'active': false}) {
          return FakeLibreChatResponse.json(
            {'error': 'Stream not found'},
            statusCode: 404,
          );
        }
        streams.add(StreamController<Uint8List>());
        return FakeLibreChatResponse(
          200,
          contentType: 'text/event-stream',
          stream: streams.last.stream,
        );
      })
      ..on('GET', '/api/agents/chat/status/c1', (request, match) {
        asked++;
        final answer = status;
        if (answer == null) {
          throw const SocketException('Network is unreachable');
        }
        afterAnswer?.call();
        return FakeLibreChatResponse.json(answer);
      });
  });

  Map<String, Object?> writing(String text, {int createdAt = 7}) => {
    'active': true,
    'createdAt': createdAt,
    'resumeState': {
      'responseMessageId': 'r1',
      'aggregatedContent': [
        {'type': 'text', 'text': text},
      ],
    },
  };

  void send(Map<String, Object?> frame) =>
      streams.last.add(utf8.encode('data: ${jsonEncode(frame)}\n\n'));

  /// Follows a reply on fake time, with 'So far' written, and then [body].
  void following(
    void Function(FakeAsync async) body, {
    Future<void> Function(Duration)? sleep,
  }) => fakeAsync((async) {
    status = writing('So far');
    final cancel = CancelToken();
    LibreChatTurnRunner(
      LibreChatStreamClient(client),
      cancelToken: cancel,
      lifecycle: lifecycle,
      network: network,
      sleep: sleep,
    ).follow('c1', generationCreatedAt: 7).listen(updates.add);
    async.elapse(Duration.zero);
    send({
      'event': 'on_run_step',
      'data': {'id': 's1', 'runId': 'r1', 'index': 0},
    });
    send({
      'event': 'on_message_delta',
      'data': {
        'id': 's1',
        'delta': {
          'content': [
            {'type': 'text', 'text': 'So far'},
          ],
        },
      },
    });
    async.elapse(Duration.zero);
    check(streams).length.equals(1);
    body(async);
    // Nothing of the run is left once it is let go.
    cancel.cancel();
    async.elapse(Duration.zero);
    final before = asked;
    async.elapse(const Duration(hours: 1));
    check(asked).equals(before);
    check(async.pendingTimers).isEmpty();
  });

  const minute = Duration(minutes: 1);

  test('a long thought keeps its stream, asked about once a minute', () {
    following((async) {
      async.elapse(const Duration(seconds: 59));
      check(asked).equals(0);
      async.elapse(minute * 10);
      check(asked).equals(10);
      check(streams).length.equals(1);
      check(updates.whereType<LibreChatTurnFinished>()).isEmpty();
      check(updates.whereType<LibreChatTurnReach>()).isEmpty();
    });
  });

  test('a reply that speaks is never asked about', () {
    following((async) {
      for (var i = 0; i < 20; i++) {
        async.elapse(const Duration(seconds: 50));
        send({'event': 'on_context_usage', 'data': <String, Object?>{}});
        async.elapse(Duration.zero);
      }
      check(asked).equals(0);
    });
  });

  for (final (name, answer) in [
    ('ended', {'active': false}),
    ('made way for a newer one', writing('So far', createdAt: 8)),
  ]) {
    test('a reply that $name behind a dead connection is over, with no other '
        'stream', () {
      following((async) {
        status = answer;
        async.elapse(minute);
        check(asked).equals(1);
        check(streams).length.equals(1);
        check(updates.last).isA<LibreChatTurnFinished>()
          ..has((it) => it.frame, 'frame').isNull()
          // Nothing says how it ended, so no success is told.
          ..has((it) => it.lostTrack, 'lostTrack').isTrue();
      });
    });
  }

  for (final (name, lose) in [
    (
      'a silence',
      (FakeAsync async) {
        status = writing('So far, so good');
        async.elapse(minute);
      },
    ),
    (
      'every lost try',
      (FakeAsync async) {
        // The first stream, and the five that are opened after it.
        for (var i = 0; i < 6; i++) {
          streams.last.close();
          async.elapse(minute);
        }
      },
    ),
  ]) {
    test('a reply that ends after the server said it still writes it, asked '
        'after $name, is over without a word on how', () {
      following((async) {
        // Another turn took its place: its end can't be read any more.
        afterAnswer = () => fake.on(
          'GET',
          '/api/agents/chat/stream/c1',
          (_, _) => FakeLibreChatResponse.json(const {}, statusCode: 409),
        );
        lose(async);
        async.elapse(const Duration(seconds: 10));
        check(asked).equals(1);
        check(updates.last).isA<LibreChatTurnFinished>()
          ..has((it) => it.frame, 'frame').isNull()
          ..has((it) => it.lostTrack, 'lostTrack').isTrue();
      });
    });
  }

  for (final (name, answer) in [
    ('the server has written more', writing('So far, so good')),
    (
      'a question waits',
      {...writing('So far'), 'pendingAction': {'actionId': 'a1'}},
    ),
  ]) {
    test('a silent stream is opened again when $name', () {
      following((async) {
        status = answer;
        async.elapse(minute);
        check(asked).equals(1);
        check(streams).length.equals(2);
        check(streams.first.hasListener).isFalse();
        check(updates.whereType<LibreChatTurnFinished>()).isEmpty();
        check(
          fake.requests.last.uri.queryParameters,
        )['generationCreatedAt'].equals('7');
      });
    });
  }

  test('a chat opened on a running reply, whose end nobody saw, is not told '
      'how it ended', () {
    fakeAsync((async) {
      fake.on(
        'GET',
        '/api/agents/chat/stream/c1',
        (_, _) => FakeLibreChatResponse.json(const {}, statusCode: 409),
      );
      LibreChatTurnRunner(
        LibreChatStreamClient(client),
        lifecycle: lifecycle,
        network: network,
      )
          .follow(
            'c1',
            generationCreatedAt: 7,
            resume: true,
            status: writing('So far'),
          )
          .listen(updates.add);
      async.elapse(const Duration(seconds: 10));
      check(updates.last).isA<LibreChatTurnFinished>()
        ..has((it) => it.frame, 'frame').isNull()
        ..has((it) => it.lostTrack, 'lostTrack').isTrue();
    });
  });

  test('what only the status tells is shown, though no stream speaks', () {
    following((async) {
      status = writing('So far, so good');
      async.elapse(minute);
      check(
        updates.whereType<LibreChatTurnProgress>().last.parts.single['text'],
      ).equals('So far, so good');

      status = {...status!, 'pendingAction': {'actionId': 'a1'}};
      async.elapse(minute);
      check(updates.whereType<LibreChatTurnPaused>()).length.equals(1);
      check(streams).length.equals(3);

      // Shown now, so it is no news: the stream may stay.
      async.elapse(minute * 5);
      check(updates.whereType<LibreChatTurnPaused>()).length.equals(1);
      check(streams).length.equals(3);
    });
  });

  test('a turn stopped before its stream opens opens none', () {
    fakeAsync((async) {
      status = writing('So far');
      final cancel = CancelToken();
      LibreChatTurnRunner(
        LibreChatStreamClient(client),
        cancelToken: cancel,
        lifecycle: lifecycle,
        network: network,
      ).follow('c1', generationCreatedAt: 7, status: status).listen((update) {
        updates.add(update);
        cancel.cancel();
      });
      async.elapse(minute);
      check(updates).isNotEmpty();
      check(streams).isEmpty();
      check(async.pendingTimers).isEmpty();
    });
  });

  test('an answer about a stream that ended is not taken for the next, and '
      'no second question waits beside it', () {
    // Made in the fake time it is waited for in.
    late Completer<void> next;
    following(sleep: (_) => (next = Completer<void>()).future, (async) {
      final answer = Completer<void>();
      fake.on('GET', '/api/agents/chat/status/c1', (request, match) async {
        asked++;
        await answer.future;
        return FakeLibreChatResponse.json({'error': 'no'}, statusCode: 403);
      });
      async.elapse(minute * 3);
      check(asked).equals(1);
      // It drops, and the answer comes before it is opened again.
      unawaited(streams.last.close());
      async.elapse(Duration.zero);
      answer.complete();
      async.elapse(Duration.zero);
      next.complete();
      async.elapse(Duration.zero);
      check(streams).length.equals(2);
      unawaited(streams.last.close());
      async.elapse(Duration.zero);
      next.complete();
      async.elapse(Duration.zero);
      check(streams).length.equals(3);
      check(updates.whereType<LibreChatTurnFailed>()).isEmpty();
    });
  });

  test('a silent server is told once, and the reply picked up when it is '
      'back', () {
    following((async) {
      status = null;
      async.elapse(minute);
      check(
        updates.whereType<LibreChatTurnReach>().map((it) => it.reached),
      ).deepEquals([false]);
      check(updates.whereType<LibreChatTurnFinished>()).isEmpty();

      status = writing('So far, so good');
      async.elapse(const Duration(seconds: 8));
      send({'sync': true, 'resumeState': status!['resumeState']});
      async.elapse(Duration.zero);
      check(
        updates.whereType<LibreChatTurnReach>().map((it) => it.reached),
      ).deepEquals([false, true]);
      check(
        updates.whereType<LibreChatTurnProgress>().last.parts.single['text'],
      ).equals('So far, so good');
    });
  });

  test('a server that answers again is told, though the reply says nothing '
      'new', () {
    following((async) {
      status = null;
      async.elapse(minute);
      status = writing('So far');
      async.elapse(minute * 2);
      check(
        updates.whereType<LibreChatTurnReach>().map((it) => it.reached),
      ).deepEquals([false, true]);
      // And then its stream stays.
      final open = streams.length;
      async.elapse(minute * 5);
      check(streams).length.equals(open);
    });
  });

  test('a word that comes while the server is asked keeps the stream', () {
    following((async) {
      final answer = Completer<void>();
      fake.on('GET', '/api/agents/chat/status/c1', (request, match) async {
        await answer.future;
        return FakeLibreChatResponse.json(writing('So far, so good'));
      });
      async.elapse(minute);
      send({'event': 'on_context_usage', 'data': <String, Object?>{}});
      async.elapse(Duration.zero);
      answer.complete();
      async.elapse(Duration.zero);
      check(streams).length.equals(1);
    });
  });

  test('nothing is asked in the background, and at once on coming back', () {
    following((async) {
      async.elapse(const Duration(seconds: 10));
      lifecycle.go(AppLifecyclePhase.paused);
      async.elapse(minute * 30);
      check(asked).equals(0);

      status = {'active': false};
      lifecycle.go(AppLifecyclePhase.resumed);
      async.elapse(Duration.zero);
      check(asked).equals(1);
      check(updates.last).isA<LibreChatTurnFinished>();
    });
  });

  test('another network opens a silent stream anew, though the server has '
      'nothing new to say', () {
    following((async) {
      async.elapse(minute + const Duration(seconds: 10));
      check(asked).equals(1);
      network.change(online: false);
      async.elapse(const Duration(seconds: 10));
      check(streams).length.equals(1);

      network.change();
      async.elapse(const Duration(seconds: 1));
      check(streams).length.equals(2);
      check(streams.first.hasListener).isFalse();
      check(fake.requests.last.uri.queryParameters)
        ..['resume'].equals('true')
        ..['generationCreatedAt'].equals('7');
      check(asked).equals(1);
      check(updates.whereType<LibreChatTurnReach>()).isEmpty();
      // Once: the new stream may be silent as long as it likes.
      async.elapse(const Duration(seconds: 50));
      check(streams).length.equals(2);
    });
  });

  test('another network while words come opens the stream anew once they '
      'stop', () {
    following((async) {
      network.change();
      for (var i = 0; i < 10; i++) {
        send({'event': 'on_run_step', 'data': {'id': 's1', 'index': 0}});
        async.elapse(const Duration(seconds: 2));
      }
      check(streams).length.equals(1);
      async.elapse(const Duration(seconds: 6));
      check(streams).length.equals(2);
    });
  });

  test('another network counts though the server is being asked', () {
    following((async) {
      final answer = Completer<void>();
      fake.on('GET', '/api/agents/chat/status/c1', (request, match) async {
        asked++;
        await answer.future;
        return FakeLibreChatResponse.json(writing('So far'));
      });
      async.elapse(minute);
      check(asked).equals(1);
      network.change();
      async.elapse(const Duration(seconds: 1));
      check(streams).length.equals(2);
      // The answer was about the stream before.
      answer.complete();
      async.elapse(const Duration(seconds: 1));
      check(streams).length.equals(2);
      check(streams.last.hasListener).isTrue();
    });
  });

  test('another network just before, or in, the background counts on coming '
      'back', () {
    following((async) {
      for (final before in [true, false]) {
        final open = streams.length;
        if (before) network.change();
        lifecycle.go(AppLifecyclePhase.paused);
        if (!before) network.change();
        async.elapse(const Duration(seconds: 30));
        check(streams).length.equals(open);
        lifecycle.go(AppLifecyclePhase.resumed);
        async.elapse(const Duration(seconds: 2));
        check(streams).length.equals(open + 1);
      }
      check(asked).equals(0);
    });
  });

  test('a network joined after many others opens the stream as quickly', () {
    following((async) {
      for (var i = 2; i <= 9; i++) {
        network.change();
        async.elapse(const Duration(seconds: 6));
        check(streams).length.equals(i);
      }
      check(asked).equals(0);
    });
  });

  test('networks that come and go open the stream every few seconds at most',
      () {
    following((async) {
      for (var i = 0; i < 20; i++) {
        network.change();
        async.elapse(const Duration(seconds: 1));
      }
      check(streams).length.isLessOrEqual(5);
      check(updates.whereType<LibreChatTurnFinished>()).isEmpty();
    });
  });

  test('a proxy that says 404 for the lost reply does not end it', () {
    following((async) {
      fake
        ..on(
          'GET',
          '/api/agents/chat/stream/c1',
          (_, _) => throw const SocketException('Connection reset'),
        )
        ..on(
          'GET',
          '/api/agents/chat/status/c1',
          (_, _) => FakeLibreChatResponse.text(
            '<html>404 Not Found</html>',
            statusCode: 404,
          ),
        );
      unawaited(streams.last.close());
      async.elapse(minute * 5);
      check(updates.last)
          .isA<LibreChatTurnReach>()
          .has((it) => it.reached, 'reached')
          .isFalse();
    });
  });

  test('going back and forth asks no more than once a minute', () {
    following((async) {
      for (var i = 0; i < 12; i++) {
        lifecycle.go(AppLifecyclePhase.paused);
        async.elapse(const Duration(seconds: 5));
        lifecycle.go(AppLifecyclePhase.resumed);
        async.elapse(const Duration(seconds: 5));
      }
      check(asked).equals(2);
    });
  });
}
