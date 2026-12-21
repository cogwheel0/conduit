import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/server_sign_in.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _Browser extends NullBrowserAuthPort {
  @override
  bool get isSupported => true;
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fixtures/$name.json').readAsStringSync())
        as Map<String, dynamic>;

void main() {
  final rules = _fixture('server_sign_in');
  for (final row in (rules['methods'] as List).cast<Map<String, dynamic>>()) {
    test(row['name'] as String, () {
      final raw = row['config'] as Map<String, dynamic>?;
      final config = raw == null ? null : BackendConfig.fromJson(raw);
      final choice = ServerSignIn(
        config: config,
        webViewSupported: row['webView'] == true,
        browser: browserSignInAvailabilityFor(
          port: row['browser'] == true
              ? _Browser()
              : const NullBrowserAuthPort(),
          backendConfig: config,
        ),
        browserConfigured: row['configured'] == true,
      );
      expect(choice.modes.map((mode) => mode.name), row['modes']);
      expect(choice.route.name, row['route']);
      expect(choice.initial.name, row['initial']);
      expect(choice.tokenRetired, row['tokenRetired'] ?? false);
    });
  }
  for (final row in (rules['discovery'] as List).cast<Map<String, dynamic>>()) {
    test('discovery leads to ${row['step']}', () {
      final step = serverDiscoveryStep(
        HealthCheckResult.values.byName(row['health'] as String),
        embedded: row['embedded'] == true,
        webViewSupported: row['webView'] == true,
      );
      expect(step.name, row['step']);
    });
  }
  final selection = _fixture('server_sign_in_selection');
  final selected = selection['selected'] as Map<String, dynamic>;
  for (final row in (selection['cases'] as List).cast<Map<String, dynamic>>()) {
    final change = row['change'] as Map<String, dynamic>;
    test(
      'sign-in client with ${change.keys.join(', ')} = ${change.values.first}',
      () {
        final actual = ServerConfig.fromJson({...selected, ...change});
        expect(
          authenticationServerMatchesSelection(
            actual,
            ServerConfig.fromJson(selected),
          ),
          row['matches'],
        );
      },
    );
  }

  // A sign-in page opened without the server's config asks it: the config,
  // or whether the server is there at all when it gives none to read.
  group('a sign-in page asking the server', () {
    test('reads its config', () async {
      final api = _Api();
      const config = BackendConfig(version: '0.14.3');
      when(api.verifyAndGetConfig).thenAnswer((_) async => config);
      final answer = await askSignInServer(api);
      expect(answer.config, same(config));
      expect(answer.reachable, isTrue);
      verifyNever(api.checkHealthWithProxyDetection);
    });

    for (final (health, reachable) in [
      (HealthCheckResult.healthy, true),
      (HealthCheckResult.proxyAuthRequired, true),
      (HealthCheckResult.notOpenWebUI, true),
      (HealthCheckResult.unreachable, false),
    ]) {
      test('gives no config it can read, and is ${health.name}: '
          '${reachable ? 'there' : 'out of reach'}', () async {
        final api = _Api();
        when(api.verifyAndGetConfig).thenAnswer((_) async => null);
        when(api.checkHealthWithProxyDetection).thenAnswer((_) async => health);
        final answer = await askSignInServer(api);
        expect(answer.config, isNull);
        expect(answer.reachable, reachable);
      });
    }
  });

  // The in-app SSO page: the server's own page on a server known to be
  // 0.14.2 or later, and today's page on any other.
  for (final (version, serverPage) in [
    ('0.14.3', true),
    ('0.14.2', true),
    ('0.14.1', false),
    (null, false),
  ]) {
    test('a server that said ${version ?? 'nothing'} signs in through '
        '${serverPage ? 'its own page' : 'the page the app reads'}', () {
      addTearDown(OpenWebUiServerVersions.debugReset);
      const url = 'https://chat.example';
      OpenWebUiServerVersions.heard(url, version);
      expect(OpenWebUiServerVersions.withSessions(url), serverPage);
    });
  }
}

class _Api extends Mock implements ApiService {}
