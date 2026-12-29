@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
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
      final kept = _HeldStore();
      final store = await DaemonHermesDashboardCookies.open(kept);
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
      Future<({int status, String body})> profiles() =>
          bridge.request('GET', hermesDashboardUrl(root, '/api/profiles'));
      bool signedIn() => store.hasSession(address);
      Future<void> refused() => check(service.listProfiles())
          .throws<HermesDashboardSignInExpired>(
            (it) => it.has((e) => e.signedOut, 'signedOut').isTrue(),
          );

      check(await signIn()).isTrue();
      check(signedIn()).isTrue();
      ended = true;
      await refused();
      check(signedIn()).isFalse();
      // The status, read signed in, is answered all the same.
      check(await service.healthDetailed()).deepEquals({'auth_required': true});
      check(signedIn()).isFalse();

      // Hermes renewed the session by itself.
      ended = false;
      await service.healthDetailed();
      check(because: 'the status says nothing of it', signedIn()).isFalse();
      check(await service.listProfiles()).deepEquals(['default']);
      check(signedIn()).isTrue();

      // Somebody signed in again.
      ended = true;
      await refused();
      check(signedIn()).isFalse();
      ended = false;
      check(await signIn()).isTrue();
      check(signedIn()).isTrue();

      // Any other path behind the gate says it as well.
      ended = true;
      await refused();
      ended = false;
      await bridge.request('GET', hermesDashboardUrl(root, '/api/mcp/servers'));
      check(signedIn()).isTrue();

      // A refusal of the session before comes after a new sign-in.
      ended = true;
      arrived = Completer();
      final refusal = held = Completer();
      final late = profiles();
      await arrived.future;
      ended = false;
      check(await signIn()).isTrue();
      refusal.complete();
      check((await late).status).equals(HttpStatus.unauthorized);
      check(signedIn()).isTrue();

      // A refusal while the new sign-in is being saved is of that one.
      final saving = kept.holdNext();
      final signing = signIn();
      await saving.begun.future;
      ended = true;
      check((await profiles()).status).equals(HttpStatus.unauthorized);
      check(signedIn()).isFalse();
      saving.end.complete();
      check(await signing).isTrue();
      check(signedIn()).isFalse();

      // A sign-in that can't be saved leaves the one before, whose refusal
      // still counts.
      ended = false;
      check(await signIn()).isTrue();
      ended = true;
      arrived = Completer();
      final refusalOfKept = held = Completer();
      final lateOfKept = profiles();
      await arrived.future;
      ended = false;
      final failing = kept.holdNext();
      final notSaved = check(signIn()).throws<StateError>();
      await failing.begun.future;
      failing.end.completeError(StateError('synthetic'));
      await notSaved;
      check(signedIn()).isTrue();
      refusalOfKept.complete();
      check((await lateOfKept).status).equals(HttpStatus.unauthorized);
      check(signedIn()).isFalse();
    });
  }
}

/// A store whose next write waits, and ends as it is told.
final class _HeldStore extends InMemorySecureKeyValueStore {
  ({Completer<void> begun, Completer<void> end})? _next;

  ({Completer<void> begun, Completer<void> end}) holdNext() =>
      _next = (begun: Completer(), end: Completer());

  @override
  Future<void> write({required String key, required String? value}) async {
    if (_next case final held?) {
      _next = null;
      held.begun.complete();
      await held.end.future;
    }
    await super.write(key: key, value: value);
  }
}
