@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/server_picture_client.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

const _credentials = {
  'X-Gate-Secret': 'synthetic',
  'Cookie': 'gate=synthetic',
  'Authorization': 'Bearer synthetic',
  'User-Agent': 'Conduit',
};
const _start = 'http://home.example/api/v1/users/u1/profile/image';

void main() {
  /// Runs [body] with every connection, whatever host it is for, going to a
  /// stand-in that answers [routes]: an address to redirect to, or null for
  /// the picture. Gives what each address was asked with, in order.
  Future<List<List<Object>>> asked(
    Map<String, String?> routes,
    Future<void> Function() body, {
    HttpOverrides Function(HttpOverrides standIn)? overrides,
  }) async {
    final standIn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => standIn.close(force: true));
    final asked = <List<Object>>[];
    final schemes = <int, String>{};
    standIn.listen((request) async {
      final from = request.connectionInfo!.remotePort;
      final url = '${schemes[from]}://${request.headers.value('host')}'
          '${request.uri.path}';
      asked.add([
        url,
        {
          for (final name in _credentials.keys)
            if (request.headers.value(name) case final value?
                when value == _credentials[name])
              name: value,
        },
      ]);
      final to = routes[url];
      if (to == null) {
        request.response.add([1, 2, 3]);
      } else {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(HttpHeaders.locationHeader, to);
      }
      await request.response.close();
    });
    final base = _StandInOverrides(standIn.port, schemes);
    await HttpOverrides.runWithHttpOverrides(
      body,
      overrides?.call(base) ?? base,
    );
    return asked;
  }

  Future<http.Response> load(String url, {ServerConfig? server}) async {
    final client = ServerPictureClient(server: server);
    try {
      return await client.get(Uri.parse(url), headers: _credentials);
    } finally {
      client.close();
    }
  }

  test('a picture elsewhere loads without anything that is for the '
      'server', () async {
    for (final elsewhere in [
      'http://home.example:8080/a.png',
      'http://pictures.example/a.png',
      'https://pictures.example/a.png',
      'http://home.example.pictures.example/a.png',
    ]) {
      final requests = await asked({_start: elsewhere}, () async {
        check((await load(_start)).bodyBytes).deepEquals([1, 2, 3]);
      });
      check(because: elsewhere, requests).deepEquals([
        [_start, _credentials],
        [elsewhere, <String, String>{}],
      ]);
    }
  });

  test('on the server, and from its http to its https, a picture is asked '
      'for with all of it', () async {
    const moved = 'http://home.example/moved';
    const secure = 'https://home.example/moved';
    final requests = await asked({_start: '/moved', moved: secure}, () async {
      check((await load(_start)).statusCode).equals(200);
    });
    check(requests).deepEquals([
      [_start, _credentials],
      [moved, _credentials],
      [secure, _credentials],
    ]);
  });

  test('a way back to the server, or from its https to its http, carries '
      'nothing', () async {
    const away = 'http://pictures.example/back';
    const back = 'http://home.example/any';
    check(
      await asked({_start: away, away: back}, () => load(_start)),
    ).deepEquals([[_start, _credentials], [away, <String, String>{}], [back, <String, String>{}]]);

    const secure = 'https://home.example/a';
    check(
      await asked({secure: back}, () => load(secure)),
    ).deepEquals([[secure, _credentials], [back, <String, String>{}]]);
  });

  test('five redirects are followed, a sixth is not', () async {
    Map<String, String?> chain(int length) => {
      for (var i = 0; i < length; i++)
        'http://home.example/$i': i == length - 1 ? '/end' : '/${i + 1}',
    };
    check(
      await asked(chain(5), () => load('http://home.example/0')),
    ).length.equals(6);
    check(
      await asked(chain(6), () async {
        await check(load('http://home.example/0'))
            .throws<http.ClientException>();
      }),
    ).length.equals(6);
  });

  test('only a web address is followed', () async {
    for (final to in ['file:///etc/hosts', 'ftp://home.example/a']) {
      final requests = await asked({_start: to}, () async {
        await check(load(_start)).throws<http.ClientException>();
      });
      check(because: to, requests).length.equals(1);
    }
  });

  test("a redirect's address goes by its own Tailscale rule, not by the "
      "server's", () async {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      )
      ..setServerOverrides(const [
        (url: 'http://vault.example', routing: ServerTailscaleRouting.always),
      ]);
    HttpOverrides routed(HttpOverrides standIn) =>
        TailscaleHttpOverrides(router: router, previous: standIn);

    // Tailscale is off, so an Always address is refused, not asked.
    const vault = 'http://vault.example/a.png';
    final requests = await asked({_start: vault}, () async {
      final error = await load(_start).then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      check(error).isNotNull();
      check(tailscaleRefusalIn(error!)?.always).equals(true);
    }, overrides: routed);
    check(requests).deepEquals([[_start, _credentials]]);
  });
}

/// Connects every request to the stand-in, noting the scheme it was for.
final class _StandInOverrides extends HttpOverrides {
  _StandInOverrides(this._port, this._schemes);

  final int _port;
  final Map<int, String> _schemes;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async {
          final socket = await Socket.connect(
            InternetAddress.loopbackIPv4,
            _port,
          );
          _schemes[socket.port] = url.scheme;
          return ConnectionTask.fromSocket(Future.value(socket), () {});
        };
}
