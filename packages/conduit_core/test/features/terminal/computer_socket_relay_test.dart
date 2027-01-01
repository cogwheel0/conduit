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
  final received = <Object?>[];
  final heldSockets = <Socket>[];
  var holdUpgrade = false;
  Completer<void>? upgradeHeld;
  Completer<void>? peerGone;
  var reject = false;
  Uri? redirect;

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
    received.clear();
    heldSockets.clear();
    holdUpgrade = false;
    upgradeHeld = null;
    peerGone = null;
    reject = false;
    redirect = null;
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
      if (redirect case final elsewhere?) {
        await request.response.redirect(elsewhere);
        return;
      }
      if (holdUpgrade) {
        // Never answered: its connection closing is the relay giving up.
        final held = await request.response.detachSocket(writeHeaders: false);
        heldSockets.add(held);
        upgradeHeld?.complete();
        held.listen(
          (_) {},
          onError: (_) {},
          onDone: () {
            if (peerGone case final gone? when !gone.isCompleted) {
              gone.complete();
            }
          },
        );
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      peers.add(socket);
      socket.listen(
        (message) {
          received.add(message);
          socket.add(message);
        },
        onError: (_) {},
        onDone: () {
          if (peerGone case final gone? when !gone.isCompleted) gone.complete();
        },
      );
    });
    relay = await start();
  });
  tearDown(() async {
    await relay.close();
    for (final socket in peers) {
      unawaited(socket.close());
    }
    for (final held in heldSockets) {
      held.destroy();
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

  test('a viewer whose upgrade completes as the relay closes ends for good, '
      'and nothing is asked upstream for it', () async {
    await relay.close();
    ComputerSocketRelay? closing;
    var closeOnUpgrade = true;
    // The relay closes just as its accept resumes with the upgraded socket:
    // after its sweep, before it registers the viewer.
    closing = await runZoned(
      () => start(),
      zoneSpecification: ZoneSpecification(
        runUnary: <R, T>(self, parent, zone, f, arg) {
          if (closeOnUpgrade && arg is WebSocket) {
            closeOnUpgrade = false;
            unawaited(closing!.close());
          }
          return parent.runUnary(zone, f, arg);
        },
      ),
    );
    relay = closing!;
    final socket = await connect(relay.streamUri);
    await socket.drain<void>().catchError((Object _) {});
    expect(socket.closeCode, ComputerSocketRelay.endedCloseCode);
    expect(requests, isEmpty);
  });

  test('a viewer that first comes to its relay after the relay closed is '
      'told its view ended, and nothing is asked upstream', () async {
    // A view ended before the viewer page opened its socket (Computer turned
    // off as the Mac's window was loading it).
    final ended = relay.streamUri;
    // Its grace held rather than started, to end it here.
    void Function()? graceEnds;
    await runZoned(
      () => relay.close(answerLate: true),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) {
          if (duration != ComputerSocketRelay.endedGrace) {
            return parent.createTimer(zone, duration, f);
          }
          graceEnds = f;
          return _HeldTimer();
        },
      ),
    );
    final socket = await connect(ended);
    await socket.drain<void>().catchError((Object _) {});
    expect(socket.closeCode, ComputerSocketRelay.endedCloseCode);
    expect(requests, isEmpty);
    // Only at its secret path and from the viewer's origin, as before.
    await expectLater(
      connect(ended.replace(path: '/not-the-secret/stream')),
      throwsA(isA<WebSocketException>()),
    );
    await expectLater(
      connect(ended, origin: 'http://elsewhere.example'),
      throwsA(isA<WebSocketException>()),
    );
    // Its grace over, the listener is gone: nobody answers any more. The connection is
    // refused, or breaks off where it was made just before. A refusal by a listener
    // that is still there would be a WebSocketException.
    graceEnds!();
    await pumpEventQueue();
    await expectLater(
      connect(ended),
      throwsA(anyOf(isA<SocketException>(), isA<HttpException>())),
    );
  });

  test('a redirect ends the viewer, and the host it names is never asked',
      () async {
    final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => elsewhere.close(force: true));
    final asked = <String?>[];
    elsewhere.listen((request) async {
      asked.add(request.headers.value('X-Proxy-Credential'));
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    });
    redirect = Uri.parse('http://127.0.0.1:${elsewhere.port}/taken');

    final socket = await connect(relay.streamUri);
    await socket.drain<void>();

    expect(socket.closeCode, 1011);
    expect(requests, hasLength(1));
    expect(asked, isEmpty);
  });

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
      // Ended for good: 4000 and above, the viewer page says the view is
      // unavailable rather than reconnecting (lostDelayMs in
      // tool/computer_viewer/protocol.js).
      expect(socket.closeCode, ComputerSocketRelay.endedCloseCode);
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
    // Read as Open WebUI reads it: escaped, spaced, or with a value only
    // Python's JSON takes, it is still auth.
    socket.add(r'{"type":"\u0061uth","token":"page-token"}');
    socket.add('{ "type" : "auth" }');
    socket.add('{"type":"auth","n":NaN}');
    // An escaped message that is not auth goes on as it is.
    socket.add(r'{"type":"k\u0065y"}');
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, r'{"type":"k\u0065y"}');
    socket.add('{"type":"key","code":"auth"}');
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, '{"type":"key","code":"auth"}');
    // Only the top-level type counts, last one first; a large escaped
    // message goes on whole.
    socket.add('{"type":"auth","type":"key","data":{"type":"auth"}}');
    expect(await frames.moveNext(), isTrue);
    expect(
      frames.current,
      '{"type":"auth","type":"key","data":{"type":"auth"}}',
    );
    final large = '{"type":"key","text":"${r'\"auth\"' * 200000}"}';
    socket.add(large);
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, large);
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
    socket.add(r'{"type":"\u0061uth","token":"page-token"}');
    socket.add('{"type":"frames"}');
    expect(await frames.moveNext(), isTrue);
    expect(frames.current, '{"type":"frames"}');
    await socket.close();
  });

  test('a viewer signing in after its session was renewed sends the renewed '
      "token, never another session's, audio too", () async {
    final opened = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    final another = sessionToken(user: 'user-1', session: 'session-b');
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
    // The relay writes the auth message as each viewer signs in, so a
    // renewal between two connections reaches the second; the viewer's own
    // goes nowhere.
    for (final (now, endpoint, expected) in [
      (opened, 'stream', opened),
      (renewed, 'stream', renewed),
      (renewed, 'audio', renewed),
      (another, 'stream', opened),
    ]) {
      live = now;
      final socket = await connect(
        relay.streamUri.replace(
          path: relay.streamUri.path.replaceFirst(
            RegExp(r'/stream$'),
            '/$endpoint',
          ),
        ),
      );
      final frames = StreamIterator(socket);
      socket.add(jsonEncode({'type': 'auth', 'token': opened}));
      expect(await frames.moveNext(), isTrue);
      expect(jsonDecode(frames.current as String), {
        'type': 'auth',
        'token': expected,
        'chat_id': 'chat-1',
      });
      socket.add('next');
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 'next');
      await socket.close();
    }
  });

  ComputerConnection signingIn() => ComputerConnection(
    surface: ComputerSurface.desktop,
    streamUri: Uri.parse(
      'ws://127.0.0.1:${backend.port}/nested/desktop/stream',
    ),
    token: 'synthetic-account-token',
  );

  // The relay signs in only for a viewer still there as the upstream opens:
  // one that goes meanwhile, or a relay closed meanwhile, gives the
  // upstream up at once, so nothing can be sent for it.
  test('a viewer gone, or a relay closed, before the upstream opens gives '
      'the upstream up', () async {
    for (final relayCloses in [false, true]) {
      await relay.close();
      relay = await ComputerSocketRelay.start(signingIn());
      holdUpgrade = true;
      final opening = upgradeHeld = Completer<void>();
      final gone = peerGone = Completer<void>();
      final socket = await connect(relay.streamUri);
      socket.add('a frame before it goes');
      await opening.future;
      if (relayCloses) {
        await relay.close();
      } else {
        await socket.close();
      }
      await gone.future;
      expect(received, isEmpty);
    }
  });

  // The bundled viewer sends a few small control messages before its stream
  // opens (its input waits for the stream): far more ends the viewer, counted
  // in UTF-8 bytes and including what the relay drops.
  test('a viewer that sends too much before the upstream opens is closed, '
      'and the upstream given up', () async {
    for (final (name, messages) in [
      ('80 KiB of small frames', List.filled(80, 'x' * 1024)),
      ('one frame of 66,000 UTF-8 bytes', ['\u4e2d' * 22000]),
      ('300 auth messages', List.filled(300, '{"type":"auth"}')),
    ]) {
      await relay.close();
      relay = await ComputerSocketRelay.start(signingIn());
      holdUpgrade = true;
      final opening = upgradeHeld = Completer<void>();
      final gone = peerGone = Completer<void>();
      final socket = await connect(relay.streamUri);
      await opening.future;
      messages.forEach(socket.add);
      await socket.drain<void>();
      expect(socket.closeCode, 1008, reason: name);
      await gone.future;
      expect(received, isEmpty, reason: name);
    }
  });

  // A viewer's input that arrives as the relay closes goes nowhere, quietly.
  test("viewer input arriving as the relay closes raises nothing", () async {
    final socket = await connect(relay.streamUri);
    final frames = StreamIterator(socket);
    socket.add('ready');
    expect(await frames.moveNext(), isTrue);
    for (var i = 0; i < 500; i++) {
      socket.add('input $i');
    }
    await relay.close();
    while (await frames.moveNext().catchError((_) => false)) {}
  });
}

/// A timer that never fires on its own: the test runs its callback by hand.
final class _HeldTimer implements Timer {
  var _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}
