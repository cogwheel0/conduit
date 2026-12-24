@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _headers = {
  'X-Gate-Secret': 'open',
  'User-Agent': 'typed by hand',
  'Cookie': 'gate=pass; token=account-jwt; refresh_token=account-refresh',
};

void main() {
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  TerminalService serviceFor(
    String url, {
    Map<String, String> headers = _headers,
    bool selfSigned = false,
    String? certificate,
    String? key,
  }) {
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'home',
        name: 'Home',
        url: url,
        customHeaders: headers,
        allowSelfSignedCertificates: selfSigned,
        mtlsCertificateChainPem: certificate,
        mtlsPrivateKeyPem: key,
      ),
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    return TerminalService(api);
  }

  WebSocketChannel open(
    _Gate gate,
    TerminalService service, {
    TerminalServerKind kind = TerminalServerKind.system,
  }) => container.read(terminalChannelConnectorProvider)(
    Uri.parse('${gate.url.replaceFirst('http', 'ws')}/api/terminals/t1'),
    kind: kind,
    service: service,
  );

  test('an Open WebUI terminal opens behind a proxy that asks for the '
      "server's headers, without Open WebUI's own cookie", () async {
    final gate = await _Gate.start();

    final channel = open(gate, serviceFor(gate.url));
    await channel.ready;
    await channel.sink.close();

    final asked = gate.asked.single;
    check(asked['x-gate-secret']).isNotNull().deepEquals(['open']);
    check(asked['cookie']).isNotNull().deepEquals(['gate=pass']);
    check(asked['user-agent']).isNotNull().deepEquals([ConduitUserAgent.value]);
  });

  test("the next server's terminal goes with that server's headers", () async {
    final home = await _Gate.start();
    final away = await _Gate.start(secret: 'away');
    final first = open(home, serviceFor(home.url));
    await first.ready;

    final second = open(
      away,
      serviceFor(away.url, headers: const {'X-Gate-Secret': 'away'}),
    );
    await second.ready;

    check(away.asked.single['x-gate-secret'])
        .isNotNull()
        .deepEquals(['away']);
    check(away.asked.single['cookie']).isNull();
    await first.sink.close();
    await second.sink.close();
  });

  test("a direct terminal gets none of the server's headers", () async {
    final gate = await _Gate.start();

    final channel = open(
      gate,
      serviceFor(gate.url),
      kind: TerminalServerKind.direct,
    );
    await check(channel.ready).throws<WebSocketChannelException>();

    final asked = gate.asked.single;
    check(asked['x-gate-secret']).isNull();
    check(asked['cookie']).isNull();
    check(asked['user-agent']!.join()).not((it) => it.contains('Conduit'));
  });

  test('a redirect to another host is refused, and that host is never '
      'asked', () async {
    for (final kind in TerminalServerKind.values) {
      final elsewhere = await _Gate.start();
      final gate = await _Gate.start(redirect: '${elsewhere.url}/taken');

      await check(open(gate, serviceFor(gate.url), kind: kind).ready)
          .throws<WebSocketChannelException>();

      check(because: kind.name, gate.asked).length.equals(1);
      check(because: kind.name, elsewhere.asked).isEmpty();
    }
  });

  test('a refused handshake says with which status', () async {
    final gate = await _Gate.start(secret: 'another');
    for (final kind in TerminalServerKind.values) {
      final error = await open(gate, serviceFor(gate.url), kind: kind).ready
          .then<Object?>((_) => null, onError: (Object error) => error);
      check(because: kind.name, error)
          .isA<WebSocketChannelException>()
          .has((it) => it.inner, 'inner')
          .isA<WebSocketException>()
          .has((it) => it.httpStatusCode, 'status')
          .equals(HttpStatus.forbidden);
    }
  });

  test('a certificate that cannot be read leaves the terminals of the '
      'settings before it working', () async {
    final gate = await _Gate.start();
    final before = serviceFor(gate.url);
    final first = open(gate, before);
    await first.ready;
    addTearDown(first.sink.close);

    check(
      () => open(
        gate,
        serviceFor(gate.url, certificate: 'not a certificate', key: 'nor a key'),
      ),
    ).throws<StateError>();

    final second = open(gate, before);
    await second.ready;
    addTearDown(second.sink.close);
    check(gate.asked).length.equals(2);
  });

  test('a handshake no server answers ends with the app, whatever was opened '
      'since', () async {
    final stalled = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(stalled.close);
    var asked = 0;
    final gone = <Future<void>>[];
    final allAsked = Completer<void>();
    stalled.listen((socket) {
      addTearDown(socket.destroy);
      final done = Completer<void>();
      gone.add(done.future);
      socket.listen(
        (_) {
          if (++asked == 3) allAsked.complete();
        },
        onError: (Object _) {},
        onDone: done.complete,
      );
    });
    final failed = [
      for (final (kind, gate) in [
        (TerminalServerKind.system, 'one'),
        (TerminalServerKind.system, 'two'),
        (TerminalServerKind.direct, 'none'),
      ])
        check(
          container.read(terminalChannelConnectorProvider)(
            Uri.parse('ws://127.0.0.1:${stalled.port}/api/terminals/t1'),
            kind: kind,
            service: serviceFor(
              'http://127.0.0.1:${stalled.port}',
              headers: {'X-Gate-Secret': gate},
            ),
          ).ready,
        ).throws<WebSocketChannelException>(),
    ];
    await allAsked.future;

    container.dispose();

    await Future.wait(failed);
    await Future.wait(gone);
  });

  test("a terminal's socket goes by the server's certificate settings",
      () async {
    final (:context, :certificate, :key) = await _identity();
    final gate = await _Gate.start(tls: context);

    await check(open(gate, serviceFor(gate.url)).ready)
        .throws<WebSocketChannelException>();
    check(gate.asked).isEmpty();

    final channel = open(
      gate,
      serviceFor(
        gate.url,
        selfSigned: true,
        certificate: certificate,
        key: key,
      ),
    );
    await channel.ready;
    await channel.sink.close();
    check(gate.clientCertificates).deepEquals([true]);
  });
}

/// A server behind a proxy that lets a WebSocket through only with its
/// secret header, on loopback.
final class _Gate {
  _Gate._(this.url);

  final String url;

  /// The headers of each request, and whether it named a client certificate.
  final asked = <Map<String, List<String>>>[];
  final clientCertificates = <bool>[];

  static Future<_Gate> start({
    String secret = 'open',
    String? redirect,
    SecurityContext? tls,
  }) async {
    final address = InternetAddress.loopbackIPv4;
    final server = tls == null
        ? await HttpServer.bind(address, 0)
        : await HttpServer.bindSecure(
            address,
            0,
            tls,
            requestClientCertificate: true,
          );
    final gate = _Gate._(
      '${tls == null ? 'http' : 'https'}://127.0.0.1:${server.port}',
    );
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final headers = <String, List<String>>{};
      request.headers.forEach((name, values) => headers[name] = [...values]);
      gate.asked.add(headers);
      gate.clientCertificates.add(request.certificate != null);
      if (redirect != null) {
        await request.response.redirect(Uri.parse(redirect));
      } else if (request.headers.value('x-gate-secret') != secret) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      } else {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((_) {});
      }
    }, onError: (Object _) {});
    return gate;
  }
}

/// A throwaway certificate, made for this run, which the server shows and
/// takes from a client.
Future<({SecurityContext context, String certificate, String key})>
_identity() async {
  final folder = await Directory.systemTemp.createTemp('terminal-tls-');
  addTearDown(() => folder.delete(recursive: true));
  final certificate = '${folder.path}/box.crt';
  final key = '${folder.path}/box.key';
  final made = await Process.run('openssl', [
    ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1'],
    ...['-keyout', key, '-out', certificate, '-subj', '/CN=synthetic'],
  ]);
  check(because: 'openssl makes the certificate', made.exitCode).equals(0);
  return (
    context: SecurityContext()
      ..useCertificateChain(certificate)
      ..usePrivateKey(key)
      ..setTrustedCertificates(certificate),
    certificate: await File(certificate).readAsString(),
    key: await File(key).readAsString(),
  );
}
