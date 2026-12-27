import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_http_transport.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A server may close a connection it finds idle, uvicorn after five seconds,
/// and dart:io doesn't see that: what is sent on it next is lost, and a message
/// or a file can't be sent again unasked.
void main() {
  final workers = WorkerManager(maxConcurrentTasks: 1);
  tearDownAll(workers.dispose);

  final clients = <String, Dio Function(String url)>{
    'Open WebUI': (url) => ApiService(
      serverConfig: ServerConfig(id: 's', name: 'Reef', url: url),
      workerManager: workers,
      authToken: 'token',
    ).dio,
    'LibreChat': (url) =>
        LibreChatHttpClient(server: LibreChatServer(baseUrl: url)).dio,
    'a Direct connection with its own trust': (url) =>
        const DirectHttpClientFactory().create(
          DirectConnectionProfile(
            id: 'shed',
            name: 'Shed',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: url,
            allowSelfSignedCertificates: true,
          ),
        ),
    'Hermes with its own trust': (url) {
      final dio = Dio(BaseOptions(baseUrl: url));
      configureHermesTransport(
        dio,
        HermesConfig(
          enabled: true,
          baseUrl: url,
          apiKey: 'synthetic-key',
          allowSelfSignedCertificates: true,
        ),
      );
      return dio;
    },
  };
  for (final MapEntry(key: name, value: client) in clients.entries) {
    test('$name: nothing is sent on a connection idle for four '
        'seconds', () async {
      final ports = <int>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        ports.add(request.connectionInfo!.remotePort);
        await request.drain<void>();
        await (request.response..write('{}')).close();
      });

      final idle = _Timers();
      await idle.run(() async {
        final dio = client('http://127.0.0.1:${server.port}');
        addTearDown(() => dio.close(force: true));
        Future<void> send() => dio.post<Object?>('/x', data: 'High water');
        await send();
        await send();
        check(
          because: 'one kept is used again',
          ports.toSet(),
        ).length.equals(1);
        idle.pass(const Duration(seconds: 4));
        await send();
        check(ports.toSet()).length.equals(2);
      });
    });
  }
}

/// Holds the timers of a second or more, so that time passes when told to.
final class _Timers {
  final _held = <_Held>[];

  Future<void> run(Future<void> Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration < const Duration(seconds: 1)) {
          return parent.createTimer(zone, duration, callback);
        }
        final held = _Held(duration, callback);
        _held.add(held);
        return held;
      },
    ),
  );

  void pass(Duration time) {
    for (final timer in [..._held]) {
      if (timer.isActive && timer.duration <= time) timer.fire();
    }
  }
}

final class _Held implements Timer {
  _Held(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;

  @override
  bool isActive = true;

  @override
  int get tick => isActive ? 0 : 1;

  @override
  void cancel() => isActive = false;

  void fire() {
    isActive = false;
    _callback();
  }
}
