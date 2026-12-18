import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:test/test.dart';

import '../../support/openwebui_session_tokens.dart';

void main() {
  late HttpServer backend;
  late ComputerSocketRelay relay;
  final peers = <WebSocket>[];
  final requests = <({String path, String? cookie, String? proxy})>[];
  var reject = false;

  Future<ComputerSocketRelay> start({
    ComputerSurface surface = ComputerSurface.browser,
    Map<String, String> cookies = const {'CF_Authorization': 'synthetic-proxy'},
    bool audio = false,
  }) => ComputerSocketRelay.start(
    ComputerConnection(
      surface: surface,
      streamUri: Uri.parse(
        'ws://127.0.0.1:${backend.port}/nested/${surface.name}/stream',
      ),
      proxyCookies: cookies,
      proxyHeaders: {'X-Proxy-Credential': 'synthetic-header'},
      audioAvailable: audio,
    ),
  );

  Future<WebSocket> connect(
    Uri uri, {
    String? origin = ComputerSocketRelay.viewerOrigin,
  }) => WebSocket.connect(
    uri.toString(),
    headers: {
      'origin': ?origin,
      // A WebView's unrelated cookies must never reach the backend.
      HttpHeaders.cookieHeader: 'unrelated=must-not-forward',
    },
  );

  setUp(() async {
    peers.clear();
    requests.clear();
    reject = false;
    backend = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    backend.listen((request) async {
      requests.add((
        path: request.uri.path,
        cookie: request.headers.value(HttpHeaders.cookieHeader),
        proxy: request.headers.value('X-Proxy-Credential'),
      ));
      if (reject) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      peers.add(socket);
      socket.listen(socket.add, onError: (_) {});
    });
    relay = await start();
  });
  tearDown(() async {
    await relay.close();
    for (final socket in peers) {
      unawaited(socket.close());
    }
    await backend.close(force: true);
  });

  test(
    'forwards text and binary frames with only the selected proxy cookies',
    () async {
      final socket = await connect(relay.streamUri);
      final frames = StreamIterator(socket);
      socket.add('synthetic input');
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 'synthetic input');
      socket.add([0, 1, 127, 255]);
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, [0, 1, 127, 255]);
      expect(requests.single, (
        path: '/nested/browser/stream',
        cookie: 'CF_Authorization=synthetic-proxy',
        proxy: 'synthetic-header',
      ));
      await frames.cancel();
      await socket.close();
    },
  );

  test(
    'rejects missing or wrong origin, capability, endpoint, and query',
    () async {
      for (final origin in <String?>[null, 'https://untrusted.example']) {
        await expectLater(
          connect(relay.streamUri, origin: origin),
          throwsA(isA<WebSocketException>()),
        );
      }
      for (final uri in [
        relay.streamUri.replace(path: '/wrong/stream'),
        relay.streamUri.replace(path: '${relay.streamUri.path}/other'),
        relay.streamUri.replace(
          path: relay.streamUri.path.replaceAll('/stream', '/audio'),
        ),
        relay.streamUri.replace(query: 'target=untrusted'),
      ]) {
        await expectLater(connect(uri), throwsA(isA<WebSocketException>()));
      }
      expect(requests, isEmpty);
    },
  );

  test(
    'browser VNC and advertised desktop audio preserve the fixed upstream path',
    () async {
      var socket = await connect(
        relay.streamUri.replace(
          path: relay.streamUri.path.replaceAll('/stream', '/vnc'),
        ),
      );
      socket.add('vnc');
      expect(await socket.first, 'vnc');
      await socket.close();
      expect(requests.last.path, '/nested/browser/vnc');
      await relay.close();
      relay = await start(surface: ComputerSurface.desktop, audio: true);
      socket = await connect(
        relay.streamUri.replace(
          path: relay.streamUri.path.replaceAll('/stream', '/audio'),
        ),
      );
      final audio = StreamIterator(socket);
      expect(await audio.moveNext(), isTrue);
      expect(jsonDecode(audio.current as String)['type'], 'auth');
      socket.add('audio');
      expect(await audio.moveNext(), isTrue);
      expect(audio.current, 'audio');
      await socket.close();
      expect(requests.last.path, '/nested/desktop/audio');
      await expectLater(
        connect(
          relay.streamUri.replace(
            path: relay.streamUri.path.replaceAll('/stream', '/vnc'),
          ),
        ),
        throwsA(isA<WebSocketException>()),
      );
    },
  );

  test('proxy denial and backend permanent close reach the viewer', () async {
    reject = true;
    var socket = await connect(relay.streamUri);
    await socket.drain<void>();
    expect(socket.closeCode, 4003);
    reject = false;
    socket = await connect(relay.streamUri);
    final frames = StreamIterator(socket);
    socket.add('ready');
    await frames.moveNext();
    unawaited(peers.last.close(4001));
    expect(await frames.moveNext(), isFalse);
    expect(socket.closeCode, 4001);
  });

  test(
    'disposal closes both peers and a new viewer inherits no cookies',
    () async {
      final socket = await connect(relay.streamUri);
      final frames = StreamIterator(socket);
      socket.add('ready');
      await frames.moveNext();
      final oldUri = relay.streamUri;
      await relay.close();
      expect(await frames.moveNext(), isFalse);
      await expectLater(connect(oldUri), throwsA(isA<SocketException>()));
      relay = await start(cookies: {});
      final next = await connect(relay.streamUri);
      next.add('new viewer');
      expect(await next.first, 'new viewer');
      expect(requests.last.cookie, isNull);
      await next.close();
    },
  );

  ComputerConnection desktop({String? modelId, bool audio = false}) =>
      ComputerConnection(
        surface: ComputerSurface.desktop,
        streamUri: Uri.parse(
          'ws://127.0.0.1:${backend.port}/nested/desktop/stream',
        ),
        token: 'synthetic-account-token',
        chatId: 'chat-1',
        modelId: modelId,
        audioAvailable: audio,
      );

  test('a desktop socket opens with the relay\'s own auth message, and the '
      'viewer\'s auth messages go nowhere', () async {
    await relay.close();
    relay = await ComputerSocketRelay.start(desktop(modelId: 'nova-chat'));
    final socket = await connect(relay.streamUri);
    final frames = StreamIterator(socket);
    // The server reads the first message as the auth message; the viewer
    // holds no token, so the relay writes it from what it was given.
    expect(await frames.moveNext(), isTrue);
    expect(jsonDecode(frames.current as String), {
      'type': 'auth',
      'token': 'synthetic-account-token',
      'chat_id': 'chat-1',
      'model_id': 'nova-chat',
    });
    // What the page sends as auth never goes on, whatever it names; anything
    // else goes on as it is, an auth-looking word included.
    socket.add(
      '{"type":"auth","token":"page-token","model_id":"other",'
      '"instance_user_id":"someone"}',
    );
    socket.add('{"type":"key","code":"auth"}');
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, '{"type":"key","code":"auth"}');
    socket.add([1, 2, 3]);
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, [1, 2, 3]);
    await socket.close();
  });

  test(
    'a desktop socket opened again authenticates again, audio too',
    () async {
      await relay.close();
      relay = await ComputerSocketRelay.start(desktop(audio: true));
      for (final endpoint in ['stream', 'stream', 'audio']) {
        final socket = await connect(
          relay.streamUri.replace(
            path: relay.streamUri.path.replaceFirst(
              RegExp(r'/stream$'),
              '/$endpoint',
            ),
          ),
        );
        expect(jsonDecode(await socket.first as String), {
          'type': 'auth',
          'token': 'synthetic-account-token',
          'chat_id': 'chat-1',
        });
        await socket.close();
      }
      expect(requests.map((r) => r.path.split('/').last), [
        'stream',
        'stream',
        'audio',
      ]);
    },
  );

  test('a browser socket gets no auth message, and passes on none', () async {
    final socket = await connect(relay.streamUri);
    final frames = StreamIterator(socket);
    socket.add('{"type":"auth","token":"page-token"}');
    socket.add('{"type":"frames"}');
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, '{"type":"frames"}');
    await socket.close();
  });

  test('a viewer signing in after its session was renewed sends the renewed '
      "token, never another session's", () async {
    final opened = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    final another = sessionToken(user: 'user-1', session: 'session-b');
    var live = renewed;
    await relay.close();
    relay = await ComputerSocketRelay.start(
      ComputerConnection(
        surface: ComputerSurface.desktop,
        streamUri: Uri.parse(
          'ws://127.0.0.1:${backend.port}/nested/desktop/stream',
        ),
        token: opened,
        renewedToken: () => live,
      ),
    );
    // The relay writes the auth message as each viewer signs in; the
    // viewer's own goes nowhere.
    for (final (now, expected) in [(renewed, renewed), (another, opened)]) {
      live = now;
      final socket = await connect(relay.streamUri);
      final frames = StreamIterator(socket);
      socket.add(jsonEncode({'type': 'auth', 'token': opened}));
      expect(await frames.moveNext(), isTrue);
      expect(jsonDecode(frames.current as String), {
        'type': 'auth',
        'token': expected,
        'chat_id': '',
      });
      socket.add('next');
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 'next');
      await socket.close();
    }
  });

  test('a renewal between two connections of a desktop stream reaches the '
      "second connection's auth, and its audio's", () async {
    final opened = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    var live = opened;
    await relay.close();
    relay = await ComputerSocketRelay.start(
      ComputerConnection(
        surface: ComputerSurface.desktop,
        streamUri: Uri.parse(
          'ws://127.0.0.1:${backend.port}/nested/desktop/stream',
        ),
        token: opened,
        renewedToken: () => live,
        chatId: 'chat-1',
        audioAvailable: true,
      ),
    );
    Future<Object?> firstAuth(String endpoint) async {
      final socket = await connect(
        relay.streamUri.replace(
          path: relay.streamUri.path.replaceFirst(
            RegExp(r'/stream$'),
            '/$endpoint',
          ),
        ),
      );
      final auth = jsonDecode(await socket.first as String);
      await socket.close();
      return auth;
    }

    expect(await firstAuth('stream'), {
      'type': 'auth',
      'token': opened,
      'chat_id': 'chat-1',
    });
    live = renewed;
    for (final endpoint in ['stream', 'audio']) {
      expect(await firstAuth(endpoint), {
        'type': 'auth',
        'token': renewed,
        'chat_id': 'chat-1',
      });
    }
  });
}
