import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../features/auth/views/support/in_memory_http.dart';

Future<HealthCheckResult> _probe(int status) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write('{"detail":"Not Found"}');
    await request.response.close();
  });
  final api = ApiService(
    serverConfig: ServerConfig(
      id: 'health-status',
      name: 'Health status',
      url: 'http://${server.address.address}:${server.port}',
    ),
    workerManager: WorkerManager(),
  );
  addTearDown(api.dispose);
  return api.checkHealthWithProxyDetection(throwOnConnectionError: true);
}

void main() {
  // a reachable server without Open WebUI's /health route was reported
  // as temporarily unavailable instead of not being Open WebUI.
  test('a 404 on /health means the server is not Open WebUI', () async {
    check(await _probe(404)).equals(HealthCheckResult.notOpenWebUI);
  });

  test('a 503 on /health still means temporarily unavailable', () async {
    check(await _probe(503)).equals(HealthCheckResult.unhealthy);
  });

  // An http address that only leads to https is judged by what answers there.
  for (final (name, https, location, follows, result) in [
    ('Open WebUI', 'json', null, true, HealthCheckResult.healthy),
    ('not asked to follow', 'json', null, false, _proxy),
    ("a proxy's page", 'html', null, true, _proxy),
    ('a proxy that redirects', 'elsewhere', null, true, _proxy),
    ('a page of its own', 'json', 'https://chat.example/gate', true, _proxy),
    ('another host', 'json', 'https://gate.example/health', true, _proxy),
  ]) {
    test('http that leads to https: $name', () async {
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'redirects',
          name: 'Redirects',
          url: 'http://chat.example',
        ),
        workerManager: WorkerManager(),
      );
      addTearDown(api.dispose);
      final found = await HttpOverrides.runWithHttpOverrides(
        () => api.checkHealthWithProxyDetection(
          throwOnConnectionError: true,
          followsHttps: follows,
        ),
        _LeadsToHttps(https, location ?? 'https://chat.example/health'),
      );
      check(found).equals(result);
    });
  }
}

const _proxy = HealthCheckResult.proxyAuthRequired;

final class _LeadsToHttps extends InMemoryHttp {
  _LeadsToHttps(this.https, this.location);

  final String https;
  final String location;

  @override
  String? redirectOf(Uri url) => url.isScheme('http')
      ? location
      : https == 'elsewhere'
      ? 'https://gate.example/login'
      : null;

  @override
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers) async => (
    status: 200,
    type: https == 'html' ? 'text/html' : 'application/json',
    body: https == 'html' ? '<html></html>' : '{"status":true}',
  );
}
