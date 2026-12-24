/// A server set to Always is never reached outside Tailscale (#1864): what
/// was already open to it over the ordinary network ends, whatever kind of
/// connection it is.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_direct_connections.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';

void main() {
  late HttpServer server;
  late HttpServer neighbour;
  late TailscaleRouter router;
  late HttpClient client;

  Uri at(HttpServer server, String path, {String scheme = 'http'}) => Uri(
    scheme: scheme,
    host: '127.0.0.1',
    port: server.port,
    path: path,
  );

  /// Answers forever at /stream, echoes at /socket, never reads /upload.
  Future<HttpServer> serve() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path == '/socket') {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen(socket.add, onError: (_) {});
      } else if (request.uri.path == '/stream') {
        request.response
          ..bufferOutput = false
          ..write('begun');
      } else if (request.uri.path == '/whole') {
        unawaited(request.response.close());
      }
    }, onError: (_) {});
    return server;
  }

  void save(ServerTailscaleRouting routing) => router.setServerOverrides([
    (url: '${at(server, '')}', routing: routing),
    (url: '${at(neighbour, '')}', routing: ServerTailscaleRouting.auto),
  ]);

  HttpClient made({ServerTailscaleRouting? naming}) {
    final client = TailscaleHttpOverrides(router: router).createHttpClient(null);
    addTearDown(() => client.close(force: true));
    if (naming != null) {
      applyTailscaleProxyToHttpClient(
        client,
        router: router,
        explicitOverride: naming,
      );
    }
    return client;
  }

  setUp(() async {
    server = await serve();
    neighbour = await serve();
    router = TailscaleRouter();
    addTearDown(router.reset);
    save(ServerTailscaleRouting.auto);
    client = made();
  });

  /// A response that has begun; completes when it breaks off.
  Future<({Future<void> ended})> streaming(HttpClient client, Uri uri) async {
    final response = await (await client.getUrl(uri)).close();
    final begun = Completer<void>();
    final ended = Completer<void>();
    void end([Object? _]) {
      if (!ended.isCompleted) ended.complete();
    }

    response.listen(
      (_) {
        if (!begun.isCompleted) begun.complete();
      },
      onError: end,
      onDone: end,
    );
    await begun.future;
    return (ended: ended.future);
  }

  test('ends an answer, a socket, an upload and a connection being made, and '
      'leaves another server\'s alone', () async {
    final answer = await streaming(client, at(server, '/stream'));
    final socket = await WebSocket.connect(
      '${at(server, '/socket', scheme: 'ws')}',
      customClient: client,
    );
    final socketEnded = socket.listen((_) {}).asFuture<void>();
    final upload = await client.postUrl(at(server, '/upload'));
    final uploaded = upload
        .addStream(
          Stream.periodic(Duration.zero, (_) => List.filled(1 << 16, 0)),
        )
        .then((_) => upload.close());
    // Its TLS handshake gets no answer.
    final mute = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(mute.close);
    final reached = Completer<void>();
    mute.listen((socket) {
      socket
        ..done.ignore()
        ..listen((_) {}, onError: (_) {});
      reached.complete();
    });
    final connecting = client.getUrl(
      Uri.parse('https://127.0.0.1:${mute.port}/'),
    );
    await reached.future;

    final other = await WebSocket.connect(
      '${at(neighbour, '/socket', scheme: 'ws')}',
      customClient: client,
    );
    addTearDown(other.close);
    final echoes = StreamIterator<dynamic>(other);

    final connectingFails = check(connecting).throws<SocketException>();
    final uploadFails = check(uploaded).throws<Object>();
    router.setServerOverrides([
      (url: '${at(server, '')}', routing: ServerTailscaleRouting.always),
      (
        url: 'https://127.0.0.1:${mute.port}',
        routing: ServerTailscaleRouting.always,
      ),
      (url: '${at(neighbour, '')}', routing: ServerTailscaleRouting.auto),
    ]);
    await Future.wait([
      answer.ended,
      socketEnded,
      uploadFails,
      connectingFails,
    ]);

    other.add('ping');
    await echoes.moveNext();
    check(echoes.current).equals('ping');
  });

  test('a client made while the server was on Direct only reaches it no more; '
      'one made since, to check an edit, does', () async {
    save(ServerTailscaleRouting.never);
    final old = made(naming: ServerTailscaleRouting.never);
    final answer = await streaming(old, at(server, '/stream'));
    save(ServerTailscaleRouting.always);
    await answer.ended;
    await check(old.getUrl(at(server, '/whole'))).throws<SocketException>();

    final checking = made(naming: ServerTailscaleRouting.never);
    final request = await checking.getUrl(at(server, '/whole'));
    await (await request.close()).drain<void>();
  });

  test('a server on Direct only at the same address keeps its own way',
      () async {
    save(ServerTailscaleRouting.never);
    final own = made(naming: ServerTailscaleRouting.never);
    router.setServerOverrides([
      (url: '${at(server, '')}', routing: ServerTailscaleRouting.never),
      (url: '${at(server, '')}', routing: ServerTailscaleRouting.always),
    ]);
    final request = await own.getUrl(at(server, '/whole'));
    await (await request.close()).drain<void>();
  });

  /// Two entries, A and B, at one address, each absent, on Automatic, on
  /// Direct only or on Always, and every change from one such pair to another
  /// in one go: 256.
  group('two servers at one address:', () {
    const always = ServerTailscaleRouting.always;
    const never = ServerTailscaleRouting.never;
    const auto = ServerTailscaleRouting.auto;
    const kinds = [null, auto, never, always];
    final pairs = [
      for (final a in kinds)
        for (final b in kinds) [a, b],
    ];
    void saveBoth(List<ServerTailscaleRouting?> pair) =>
        router.setServerOverrides([
          for (final routing in pair)
            if (routing != null) (url: '${at(server, '')}', routing: routing),
        ]);

    /// Whether [entry] may go direct at the address of [pair]. An entry that
    /// is gone may not beside one on Always.
    bool mayGoDirect(
      ServerTailscaleRouting? entry,
      List<ServerTailscaleRouting?> pair,
    ) => entry == never || (entry != always && !pair.contains(always));

    test('what may not go direct any more ends, and what no change touches '
        'stays', () async {
      final stillOpen = <String>[];
      final cut = <String>[];
      final cutForAnother = <String>{};
      for (final before in pairs) {
        for (final after in pairs) {
          // The connection of A, of B, or of a client that names no routing.
          for (final owner in [0, 1, null]) {
            final was = owner == null ? null : before[owner];
            if (owner != null && was == null) continue;
            if (!mayGoDirect(was, before)) continue;
            saveBoth(before);
            late Socket socket;
            final client = made(naming: was)
              ..connectionFactory = (uri, _, _) async {
                final task = await Socket.startConnect(uri.host, uri.port);
                socket = await task.socket;
                return task;
              };
            final request = await client.getUrl(at(server, '/whole'));
            await (await request.close()).drain<void>();

            saveBoth(after);
            var open = true;
            try {
              socket.address;
            } on SocketException {
              open = false;
            }
            final name =
                '${[for (final it in before) it?.name]} -> '
                '${[for (final it in after) it?.name]}, '
                '${const ['A', 'B', 'no routing named'][owner ?? 2]}';
            final may = mayGoDirect(owner == null ? null : after[owner], after);
            if (!may && open) stillOpen.add(name);
            if (may && !open) {
              // Beside one on Always, a connection does not say whose it is.
              final unchanged =
                  !after.contains(always) || '$before' == '$after';
              unchanged ? cut.add(name) : cutForAnother.add(name);
            }
            client.close(force: true);
          }
        }
      }
      // One of Always and one of Direct only that change places at once look
      // the same before and after, as the router is not told which is which.
      check(stillOpen).unorderedEquals([
        '[always, never] -> [never, always], B',
        '[never, always] -> [always, never], A',
      ]);
      check(cut).isEmpty();
      check(cutForAnother).isNotEmpty();
    });

    for (final (name, after) in [
      ('set to Always', [always, always]),
      ('removed', [null, always]),
    ]) {
      test('the client of a Direct only one $name goes direct no more',
          () async {
        saveBoth([never, always]);
        final own = made(naming: never);
        saveBoth(after);
        await check(own.getUrl(at(server, '/whole'))).throws<SocketException>();
      });
    }
  });

  test('a connection the system answers for with an error is over, and does '
      'not keep a new one from being made', () async {
    final open = TailscaleDirectConnections();
    Future<ConnectionTask<Socket>> connect(String host) => open.open(
      Uri.http(host),
      () async => ConnectionTask.fromSocket(Future.value(_GoneSocket()), () {}),
    );
    await (await connect('first.example')).socket;
    await (await connect('second.example')).socket;
    check(open.where((_) => true)).isEmpty();
  });

  test('a WebSocket to an address without a port goes to the default '
      'one', () async {
    final tried = <Uri>[];
    client.connectionFactory = (uri, _, _) {
      tried.add(uri);
      throw const SocketException('not tried');
    };
    for (final scheme in ['ws', 'wss']) {
      await check(
        WebSocket.connect('$scheme://127.0.0.1/socket', customClient: client),
      ).throws<SocketException>();
    }
    check(tried.map((uri) => uri.port)).deepEquals([80, 443]);
  });
}

/// A socket whose peer is gone, asked before Dart has noticed: Linux answers
/// with this error, macOS as if it were there.
final class _GoneSocket extends Stream<Uint8List> implements Socket {
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw const OSError('Transport endpoint is not connected', 107);

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => throw UnimplementedError();
}
