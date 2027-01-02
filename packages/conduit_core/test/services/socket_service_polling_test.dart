import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:fake_async/fake_async.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';
import 'fake_engine_io_server.dart';

// Issue #848: an Open WebUI server with ENABLE_WEBSOCKET_SUPPORT=false serves
// Socket.IO over HTTP long-polling only.

ServerConfig _config(FakeEngineIoServer server) =>
    ServerConfig(id: 'polling-server', name: 'Polling server', url: server.url);

void main() {
  group('a server that allows only polling', () {
    late FakeEngineIoServer server;

    setUp(() async {
      server = await FakeEngineIoServer.start();
    });

    tearDown(() => server.close());

    test('is reached over HTTP long-polling, and its events arrive', () async {
      final service = SocketService(
        serverConfig: _config(server),
        authToken: 'token-1',
        allowWebsocketUpgrade: false,
      );
      addTearDown(service.dispose);
      final joined = server.nextReceived(
        // Sent asking for an answer, so with an acknowledgement id.
        (packet) => RegExp(r'^42\d*\["user-join"').hasMatch(packet),
      );

      check(await service.ensureConnected(timeout: const Duration(seconds: 5)))
          .isTrue();
      check(service.sessionId).equals(server.socketIoSid);
      check(service.currentTransport).equals('polling');
      check(server.upgradeRequests).isEmpty();
      check(await joined.timeout(const Duration(seconds: 5)))
          .contains('"token":"token-1"');

      final delivered = Completer<Map<String, dynamic>>();
      final subscription = service.addChatEventHandler(
        conversationId: 'chat-1',
        handler: (event, _) {
          if (!delivered.isCompleted) delivered.complete(event);
        },
      );
      addTearDown(subscription.dispose);
      server.push(
        '42["events",{"chat_id":"chat-1","message_id":"reply-1",'
        '"data":{"type":"chat:completion","data":{"content":"Hel"}}}]',
      );

      final event = await delivered.future.timeout(const Duration(seconds: 5));
      check(event['message_id']).equals('reply-1');
      check((event['data'] as Map)['type']).equals('chat:completion');
    });

    test('a sign-in asked for once more says whether the server took it', () async {
      final service = SocketService(
        serverConfig: _config(server),
        authToken: 'token-1',
        allowWebsocketUpgrade: false,
      );
      addTearDown(service.dispose);
      final joins = RegExp(r'^42(\d+)\["user-join"');
      final first = server.nextReceived(joins.hasMatch);
      await service.ensureConnected(timeout: const Duration(seconds: 5));
      await first;
      for (final (reply, taken) in [
        ('{"id":"user-ada"}', true),
        ('null', false),
        (null, null),
      ]) {
        final asked = server.nextReceived(joins.hasMatch);
        final said = service.confirmSignIn(
          timeout: reply == null ? Duration.zero : const Duration(seconds: 5),
        );
        final id = joins.firstMatch(await asked)!.group(1);
        if (reply != null) server.push('43$id[$reply]');
        check(because: '$reply', await said).equals(taken);
      }
    });

    // The server's function waits for ever for an answer that never leaves.
    for (final (answer, sent) in [
      (null, '[]'),
      (false, '[false]'),
      ('', '[""]'),
      ('North', '["North"]'),
      (const {'action': 'cancel'}, '[{"action":"cancel"}]'),
      (const ['North', 'South'], '["North","South"]'),
    ]) {
      test('gets the answer $answer to what it asked', () async {
        final service = SocketService(
          serverConfig: _config(server),
          authToken: 'token-1',
          allowWebsocketUpgrade: false,
        );
        addTearDown(service.dispose);
        check(
          await service.ensureConnected(timeout: const Duration(seconds: 5)),
        ).isTrue();
        final subscription = service.addChatEventHandler(
          conversationId: 'chat-1',
          handler: (_, ack) => ack!(answer),
        );
        addTearDown(subscription.dispose);
        final received = server.nextReceived(
          (packet) => packet.startsWith('43'),
        );
        server.push(
          '427["events",{"chat_id":"chat-1","message_id":"reply-1",'
          '"data":{"type":"input","data":{"title":"Which harbour?"}}}]',
        );
        check(
          await received.timeout(const Duration(seconds: 5)),
        ).equals('437$sent');
      });
    }

    test('is reached under the path it is served under', () async {
      final under = await FakeEngineIoServer.start(basePath: '/webui');
      addTearDown(under.close);
      final service = SocketService(
        serverConfig: _config(under),
        authToken: 'token-1',
        allowWebsocketUpgrade: false,
      );
      addTearDown(service.dispose);
      check(await service.ensureConnected(timeout: const Duration(seconds: 5)))
          .isTrue();
      check(service.sessionId).equals(under.socketIoSid);
    });

    test('a session the server forgets is replaced by a new one, signed in '
        'with the token renewed meanwhile', () async {
      final opened = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
      final renewed = sessionToken(
        user: 'user-1',
        session: 'session-a',
        exp: 2,
      );
      final service = SocketService(
        serverConfig: _config(server),
        authToken: opened,
        allowWebsocketUpgrade: false,
      );
      addTearDown(service.dispose);
      check(await service.ensureConnected(timeout: const Duration(seconds: 5)))
          .isTrue();
      final first = service.sessionId;
      service.updateAuthToken(renewed);
      final handshakes = server.requests.length;

      // A server restart: the next poll is refused as an unknown session.
      server.failNextPollWith = 400;
      final reconnected = service.healthStream.firstWhere(
        (health) => health.isConnected && service.sessionId != first,
      );
      server.push('2'); // Wakes the held poll so the refusal is served next.
      await reconnected.timeout(const Duration(seconds: 10));

      check(service.isConnected).isTrue();
      check(service.sessionId).isNotNull().not((it) => it.equals(first!));
      // The new connection's handshake and its CONNECT carry the renewal.
      final reconnection = server.requests
          .skip(handshakes)
          .skipWhile((r) => r.uri.queryParameters.containsKey('sid'));
      check(reconnection).isNotEmpty();
      check(
        reconnection.map((r) => r.authorization).toSet(),
      ).deepEquals({'Bearer $renewed'});
      check(
        server.received.where((packet) => packet.startsWith('40')).last,
      ).contains('"token":"$renewed"');
    });
  });

  test('a connection the server ends is made again, and what it missed is '
      'asked for', () async {
    final server = await FakeEngineIoServer.start();
    addTearDown(server.close);
    final service = SocketService(
      serverConfig: _config(server),
      allowWebsocketUpgrade: false,
    );
    addTearDown(service.dispose);
    check(await service.ensureConnected(timeout: const Duration(seconds: 5)))
        .isTrue();
    final first = service.sessionId;
    final announced = service.onReconnect.first;

    server.endSession();
    await announced.timeout(const Duration(seconds: 5));

    check(service.isConnected).isTrue();
    check(service.sessionId).isNotNull().not((it) => it.equals(first!));
  });

  group('a server that ends the connection', () {
    /// Connects a service whose sockets the test drives, one for each entry
    /// of the list.
    (SocketService, List<io.Socket>) connected({
      AppLifecyclePort? lifecycle,
      DateTime Function()? now,
    }) {
      final sockets = <io.Socket>[];
      final service = SocketService(
        serverConfig: const ServerConfig(
          id: 'ending',
          name: 'Ending',
          url: 'https://example.com',
        ),
        lifecycle: lifecycle ?? const StaticAppLifecycle(),
        now: now,
        socketFactory: (base, builder, _) {
          final socket = io.io(base, <String, dynamic>{
            'autoConnect': false,
            'forceNew': true,
            'reconnection': false,
          });
          sockets.add(socket);
          return socket;
        },
      );
      unawaited(service.connect());
      return (service, sockets);
    }

    void opens(io.Socket socket) => socket
      ..connected = true
      ..emitReserved('connect');
    void ends(io.Socket socket, [String reason = 'io server disconnect']) =>
        socket
          ..connected = false
          ..emitReserved('disconnect', reason);

    test('again and again is asked less and less often, until one lasts', () {
      fakeAsync((async) {
        var later = Duration.zero;
        final (service, sockets) = connected(
          now: () => clock.now().add(later),
        );
        for (final wait in [0, 1, 2, 4, 8, 16, 32, 60, 60]) {
          final before = sockets.length;
          opens(sockets.last);
          ends(sockets.last);
          if (wait > 0) {
            async.elapse(Duration(seconds: wait, milliseconds: -1));
            check(sockets).length.equals(before);
          }
          async.elapse(const Duration(milliseconds: 1));
          check(sockets).length.equals(before + 1);
        }
        opens(sockets.last);
        later = const Duration(minutes: 1);
        final before = sockets.length;
        ends(sockets.last);
        async.elapse(Duration.zero);
        check(sockets).length.equals(before + 1);
        service.dispose();
      });
    });

    test('is left alone where the app ended it, is away, or is gone', () {
      fakeAsync((async) {
        final lifecycle = FakeAppLifecycle();
        final (service, sockets) = connected(lifecycle: lifecycle);
        opens(sockets.last);
        ends(sockets.last, 'io client disconnect');
        async.elapse(const Duration(minutes: 5));
        check(sockets).length.equals(1);

        ends(sockets.last);
        lifecycle.emit(AppLifecyclePhase.paused);
        async.elapse(const Duration(minutes: 5));
        check(sockets).length.equals(1);

        lifecycle.emit(AppLifecyclePhase.resumed);
        check(sockets).length.equals(2);
        opens(sockets.last);
        ends(sockets.last);
        service.dispose();
        async.elapse(const Duration(minutes: 5));
        check(sockets).length.equals(2);
        check(async.pendingTimers).isEmpty();
      });
    });
  });

  group('the transports asked for', () {
    Map<String, dynamic> optionsFor({
      required bool websocketOnly,
      required bool allowWebsocketUpgrade,
    }) {
      late Map<String, dynamic> options;
      final service = SocketService(
        serverConfig: const ServerConfig(
          id: 'options',
          name: 'Options',
          url: 'https://example.com',
        ),
        websocketOnly: websocketOnly,
        allowWebsocketUpgrade: allowWebsocketUpgrade,
        socketFactory: (base, builder, _) {
          options = builder.build();
          return io.io(base, <String, dynamic>{
            'autoConnect': false,
            'forceNew': true,
            'reconnection': false,
          });
        },
      );
      addTearDown(service.dispose);
      unawaited(service.connect());
      return options;
    }

    test('are polling alone, with no upgrade, when the server allows only '
        'polling', () {
      final options = optionsFor(
        websocketOnly: false,
        allowWebsocketUpgrade: false,
      );
      check(options['transports'] as List).deepEquals(['polling']);
      check(options['upgrade']).equals(false);
      check(options['rememberUpgrade']).equals(false);
    });

    test('start on a WebSocket in polling mode on a native platform when the '
        'server allows one, since a polling session there cannot move', () {
      final options = optionsFor(
        websocketOnly: false,
        allowWebsocketUpgrade: true,
      );
      check(options['transports'] as List).deepEquals(['websocket']);
      check(options['upgrade']).equals(false);
    });

    test('are a WebSocket alone in WebSocket mode', () {
      final options = optionsFor(
        websocketOnly: true,
        allowWebsocketUpgrade: true,
      );
      check(options['transports'] as List).deepEquals(['websocket']);
    });
  });

  test(
    'polling mode falls back to polling where a WebSocket is refused',
    () async {
      // A server that allows WebSockets, behind a proxy that blocks them.
      final server = await FakeEngineIoServer.start();
      addTearDown(server.close);
      final service = SocketService(serverConfig: _config(server));
      addTearDown(service.dispose);

      check(await service.ensureConnected(timeout: const Duration(seconds: 5)))
          .isTrue();
      check(server.upgradeRequests).isNotEmpty();
      check(service.sessionId).equals(server.socketIoSid);
      check(service.currentTransport).equals('polling');
    },
  );

  test('a later service for the same server is not handed the earlier '
      "one's transports", () async {
    // On a fresh install the first socket starts in WebSocket mode, before the
    // server's policy (polling only) has loaded and the socket is replaced.
    final server = await FakeEngineIoServer.start();
    addTearDown(server.close);
    final first = SocketService(
      serverConfig: _config(server),
      websocketOnly: true,
    );
    await first.connect();
    first.dispose();

    final second = SocketService(
      serverConfig: _config(server),
      allowWebsocketUpgrade: false,
    );
    addTearDown(second.dispose);
    check(await second.ensureConnected(timeout: const Duration(seconds: 5)))
        .isTrue();
    check(second.currentTransport).equals('polling');
  });

  test('a server that redirects elsewhere is not followed by either '
      'transport, so its custom headers stay with it', () async {
    final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => elsewhere.close(force: true));
    final reachedElsewhere = <String?>[];
    elsewhere.listen((request) {
      reachedElsewhere.add(request.headers.value('x-api-key'));
      request.response.close();
    });
    final server = await FakeEngineIoServer.start();
    addTearDown(server.close);
    server.redirectTo = Uri.parse('http://127.0.0.1:${elsewhere.port}');

    final service = SocketService(
      serverConfig: _config(server)
          .copyWith(customHeaders: const {'X-Api-Key': 'synthetic-key'}),
      websocketOnly: true,
    );
    addTearDown(service.dispose);

    check(
      await service.ensureConnected(
        timeout: const Duration(milliseconds: 1500),
      ),
    ).isFalse();
    // The WebSocket was tried, then the polling fallback, and both refused
    // the redirect.
    check(server.requests.map((r) => r.transport)).contains('websocket');
    check(server.requests.map((r) => r.transport)).contains('polling');
    check(reachedElsewhere).isEmpty();
  });

  test('a polling fallback ends with the outage it was chosen in: back on '
      'the network, the next connection starts on a WebSocket', () async {
    // The server's policy is unknown, so polling may serve it.
    final transports = <List<Object?>>[];
    final sockets = <io.Socket>[];
    final service = SocketService(
      serverConfig: const ServerConfig(
        id: 'outage',
        name: 'Outage',
        url: 'https://example.com',
      ),
      websocketOnly: true,
      socketFactory: (base, builder, _) {
        transports.add(builder.build()['transports'] as List<Object?>);
        final socket = io.io(base, <String, dynamic>{
          'autoConnect': false,
          'forceNew': true,
          'reconnection': false,
        });
        sockets.add(socket);
        return socket;
      },
    );
    addTearDown(service.dispose);

    await service.connect();
    // The way to the server drops the WebSocket's connection before the
    // network's report says it went: polling is tried next.
    sockets.last.emitReserved(
      'connect_error',
      const HttpException('Connection closed before full header was received'),
    );
    check(transports).deepEquals([
      ['websocket'],
      ['polling'],
    ]);

    service.updateNetworkAvailability(false);
    service.updateNetworkAvailability(true);
    check(transports).length.equals(3);
    check(transports.last).deepEquals(['websocket']);
  });

  test('a polling fallback goes back to a WebSocket once the server is known '
      'to serve no polling', () async {
    // A first sign-in: the socket is up before the server's config is read.
    final transports = <List<Object?>>[];
    final sockets = <io.Socket>[];
    final service = SocketService(
      serverConfig: const ServerConfig(
        id: 'policy',
        name: 'Policy',
        url: 'https://example.com',
      ),
      websocketOnly: true,
      socketFactory: (base, builder, _) {
        transports.add(builder.build()['transports'] as List<Object?>);
        final socket = io.io(base, <String, dynamic>{
          'autoConnect': false,
          'forceNew': true,
          'reconnection': false,
        });
        sockets.add(socket);
        return socket;
      },
    );
    addTearDown(service.dispose);

    await service.connect();
    sockets.last.emitReserved(
      'connect_error',
      const HttpException('Connection closed before full header was received'),
    );
    check(transports.last).deepEquals(['polling']);

    service.allowPolling = false;
    // The polling attempt in flight ends as such a server ends it.
    sockets.last.emitReserved(
      'connect_error',
      const WebSocketException('Engine.IO polling handshake answered HTTP 400'),
    );
    check(transports).length.equals(3);
    check(transports.last).deepEquals(['websocket']);

    // A failed WebSocket attempt now stays on the WebSocket.
    sockets.last.emitReserved(
      'connect_error',
      const HttpException('Connection closed before full header was received'),
    );
    check(transports).length.equals(3);
  });

  group('a socket the server never completed a handshake for', () {
    // The server accepts the WebSocket and refuses polling, so neither the
    // first attempt nor the polling fallback after it can connect.
    for (final upgrade in [
      FakeWebSocketUpgrade.acceptThenDrop,
      FakeWebSocketUpgrade.handshakeWithoutConnect,
    ]) {
      test(
        'is not connected and has no session id (${upgrade.name})',
        () async {
          final server = await FakeEngineIoServer.start(
            webSocketUpgrade: upgrade,
            allowPolling: false,
          );
          addTearDown(server.close);
          final service = SocketService(
            serverConfig: _config(server),
            websocketOnly: true,
          );
          addTearDown(service.dispose);

          check(
            await service.ensureConnected(
              timeout: const Duration(milliseconds: 1500),
            ),
          ).isFalse();
          // The transport did open: the server accepted the upgrade.
          check(server.upgradeRequests).isNotEmpty();
          check(service.isConnected).isFalse();
          check(service.sessionId).isNull();
          check(service.currentHealth.isConnected).isFalse();
        },
      );
    }
  });
}
