@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_http_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart'
    show hermesDashboardUrl;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

/// Hermes answers `/api/status` to anybody, and all else only to somebody signed
/// in. The dashboard's address has a path of its own, or none.
void main() {
  for (final path in ['', '/quay']) {
    test('a session Hermes refused is none until Hermes takes one again, at '
        '"$path/"', () async {
      var ended = false;
      // A request for the profiles waits here for its refusal.
      Completer<void>? arrived, held;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response
          ..headers.contentType = ContentType.json;
        if (request.uri.path == '$path/api/status') {
          response.write('{"auth_required": true}');
        } else if (ended) {
          if (held case final refusal?) {
            held = null;
            arrived!.complete();
            await refusal.future;
          }
          response
            ..statusCode = HttpStatus.unauthorized
            ..write('{"error": "session_expired"}');
        } else {
          response.write('{"profiles": [{"name": "default"}], "data": {}}');
        }
        unawaited(response.close());
      });
      final address = 'http://127.0.0.1:${server.port}$path';
      final store = await DaemonHermesDashboardCookies.open(
        InMemorySecureKeyValueStore(),
      );
      Future<bool> signIn() => store.adopt(Uri.parse(address), const [
        HermesDashboardCookie(
          name: 'hermes_session_at',
          value: 'made-up',
          domain: '127.0.0.1',
        ),
      ], accessHeaders: const {});
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          mode: HermesBackendMode.desktopGateway,
          baseUrl: address,
          desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
        ),
        dashboardBridgeFactory: ({required root, required accessHeaders}) =>
            store.bridge(root: root, accessHeaders: accessHeaders),
      );
      addTearDown(service.close);
      final root = Uri.parse(address);
      final bridge = store.bridge(root: root, accessHeaders: const {});
      bool signedIn() => store.hasSession(address);
      Future<void> refused() => expectLater(
        service.listProfiles(),
        throwsA(
          isA<HermesDashboardSignInExpired>().having(
            (e) => e.signedOut,
            'signedOut',
            isTrue,
          ),
        ),
      );

      expect(await signIn(), isTrue);
      expect(signedIn(), isTrue);
      ended = true;
      await refused();
      expect(signedIn(), isFalse);
      // The status, read signed in, is answered all the same.
      expect(await service.healthDetailed(), {'auth_required': true});
      expect(signedIn(), isFalse);

      // Hermes renewed the session by itself.
      ended = false;
      await service.healthDetailed();
      expect(signedIn(), isFalse, reason: 'the status says nothing of it');
      expect(await service.listProfiles(), ['default']);
      expect(signedIn(), isTrue);

      // Somebody signed in again.
      ended = true;
      await refused();
      expect(signedIn(), isFalse);
      ended = false;
      expect(await signIn(), isTrue);
      expect(signedIn(), isTrue);

      // Any other path behind the gate says it as well.
      ended = true;
      await refused();
      ended = false;
      await bridge.request('GET', hermesDashboardUrl(root, '/api/mcp/servers'));
      expect(signedIn(), isTrue);

      // A refusal of the session before comes after a new sign-in.
      ended = true;
      arrived = Completer();
      final refusal = held = Completer();
      final late = bridge.request(
        'GET',
        hermesDashboardUrl(root, '/api/profiles'),
      );
      await arrived.future;
      ended = false;
      expect(await signIn(), isTrue);
      refusal.complete();
      expect((await late).status, HttpStatus.unauthorized);
      expect(signedIn(), isTrue);
    });
  }
}
