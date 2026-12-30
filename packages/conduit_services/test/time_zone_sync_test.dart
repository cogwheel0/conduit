@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// The signed-in Open WebUI account's server is told this computer's time
/// zone once per sign-in of each account, as the web app tells it after
/// signing in and on every load.
void main() {
  _laterClientAndOverlap();
  test('the zone a window names is sent once for each sign-in of each '
      'account', () async {
    addTearDown(ConnectivityService.debugResetTrafficSignals);
    final robinServer = _Owui();
    final blakeServer = _Owui();
    ApiService client(String id, _Owui server) =>
        ApiService(
            serverConfig: ServerConfig(
              id: id,
              name: id,
              url: 'https://$id.example.test',
            ),
            workerManager: WorkerManager(),
          )
          ..dio.httpClientAdapter = server
          ..updateAuthToken('session');
    final robin = client('account-robin', robinServer);
    final blake = client('account-blake', blakeServer);

    var api = robin;
    var signedIn = true;
    var token = 'token-1';
    var user = const User(id: 'u1', username: 'robin', email: '', role: 'user');
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWith((ref) => signedIn),
        authTokenProvider3.overrideWith((ref) => token),
        currentUserProvider2.overrideWith((ref) => user),
      ],
    );
    addTearDown(container.dispose);
    // A change of account or session, flushed as the app's next read of the
    // session would flush it.
    void changed() {
      container
        ..invalidate(apiServiceProvider)
        ..invalidate(isAuthenticatedProvider2)
        ..invalidate(authTokenProvider3)
        ..invalidate(currentUserProvider2)
        ..read(openWebUiAuthSessionEpochProvider);
    }

    final system = SystemService(
      paths: testDaemonPaths,
      platform: 'macos',
      daemonVersion: '0.0.0-test',
      requestStop: (_) => fail('nothing stops here'),
    );
    Future<void> window(String? zone) => system.handshake(
      sessionId: 's',
      request: HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0',
        windowKind: WindowKind.main,
        locale: 'en',
        timeZone: zone,
      ),
    );

    // Signed in at launch, before any window: nothing to send yet.
    final sync = TimeZoneSync(container, system);
    addTearDown(sync.dispose);
    await window(null);
    var sent = robinServer.next();
    await window('Asia/Kolkata');
    check(await sent).equals('Asia/Kolkata');

    // Another window with the same zone sends nothing. Signing out and in
    // again sends it, even with the same token (an API key signs in as
    // itself).
    await window('Asia/Kolkata');
    signedIn = false;
    changed();
    await window('Asia/Kolkata');
    sent = robinServer.next();
    signedIn = true;
    changed();
    check(await sent).equals('Asia/Kolkata');

    // Another account in charge: its server is told once.
    final toBlake = blakeServer.next();
    api = blake;
    token = 'token-3';
    user = const User(id: 'u2', username: 'blake', email: '', role: 'user');
    changed();
    check(await toBlake).equals('Asia/Kolkata');

    // Back to the first account, still in the session it was told in:
    // nothing again, until the zone changes; each change is sent, a return
    // to an earlier zone too.
    api = robin;
    token = 'token-1';
    user = const User(id: 'u1', username: 'robin', email: '', role: 'user');
    changed();
    for (final zone in ['Europe/Paris', 'Europe/Lisbon', 'Europe/Paris']) {
      sent = robinServer.next();
      await window(zone);
      check(await sent).equals(zone);
    }

    // Signed out: nothing, whatever the zone; the next sign-in sends it.
    signedIn = false;
    changed();
    await window('Atlantic/Azores');
    sent = robinServer.next();
    signedIn = true;
    changed();
    check(await sent).equals('Atlantic/Azores');

    // Somebody else has the account at once: their first sign-in.
    sent = robinServer.next();
    user = const User(id: 'u3', username: 'wren', email: '', role: 'user');
    changed();
    check(await sent).equals('Atlantic/Azores');

    check(robinServer.zones).deepEquals([
      'Asia/Kolkata',
      'Asia/Kolkata',
      'Europe/Paris',
      'Europe/Lisbon',
      'Europe/Paris',
      'Atlantic/Azores',
      'Atlantic/Azores',
    ]);
    check(blakeServer.zones).deepEquals(['Asia/Kolkata']);
  });
}

/// A sign-in whose client arrives after its session, and two zones asked
/// for one after the other while the first is still out.
void _laterClientAndOverlap() {
  test('a client that arrives after the session is told; two zones for '
      'one account go one at a time, the last asked last', () async {
    addTearDown(ConnectivityService.debugResetTrafficSignals);
    final server = _Owui();
    final client =
        ApiService(
            serverConfig: const ServerConfig(
              id: 'account-robin',
              name: 'robin',
              url: 'https://robin.example.test',
            ),
            workerManager: WorkerManager(),
          )
          ..dio.httpClientAdapter = server
          ..updateAuthToken('session');
    ApiService? api;
    var signedIn = false;
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWith((ref) => signedIn),
        authTokenProvider3.overrideWith((ref) => 'token-1'),
        currentUserProvider2.overrideWith(
          (ref) =>
              const User(id: 'u1', username: 'robin', email: '', role: 'user'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final system = SystemService(
      paths: testDaemonPaths,
      platform: 'macos',
      daemonVersion: '0.0.0-test',
      requestStop: (_) => fail('nothing stops here'),
    );
    Future<void> window(String zone) => system.handshake(
      sessionId: 's',
      request: HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0',
        windowKind: WindowKind.main,
        locale: 'en',
        timeZone: zone,
      ),
    );
    final sync = TimeZoneSync(container, system);
    addTearDown(sync.dispose);
    await window('Asia/Tokyo');

    // Signed in, the session changes first; its client comes after.
    signedIn = true;
    container
      ..invalidate(isAuthenticatedProvider2)
      ..read(openWebUiAuthSessionEpochProvider);
    await window('Asia/Tokyo');
    var sent = server.next();
    api = client;
    container
      ..invalidate(apiServiceProvider)
      ..read(apiServiceProvider);
    check(await sent).equals('Asia/Tokyo');

    // A second zone while the first is out waits for its answer.
    server.gate = Completer<void>();
    sent = server.next();
    await window('Asia/Seoul');
    check(await sent).equals('Asia/Seoul');
    await server.arrived.future;
    final manila = server.next();
    await window('Asia/Manila');
    final marked = client.dio.get<Object?>('/api/v1/marker');
    await server.markerArrived.future;
    final gate = server.gate!;
    server.gate = null;
    gate.complete();
    check(await manila).equals('Asia/Manila');
    server.markerGate.complete();
    await marked;
    check(server.events.take(5)).deepEquals([
      'ask Asia/Tokyo',
      'answer Asia/Tokyo',
      'ask Asia/Seoul',
      'answer Asia/Seoul',
      'ask Asia/Manila',
    ]);

    // A send queued behind one still out goes on the account's client as it
    // is when it starts: the client replaced while it waits (a reconnect),
    // the zone reaches the new one, once.
    final replacement = _Owui();
    server.gate = Completer<void>();
    server.arrived = Completer<void>();
    sent = server.next();
    await window('Asia/Dhaka');
    check(await sent).equals('Asia/Dhaka');
    await server.arrived.future;
    await window('Asia/Kathmandu');
    api =
        ApiService(
            serverConfig: const ServerConfig(
              id: 'account-robin',
              name: 'robin',
              url: 'https://robin.example.test',
            ),
            workerManager: WorkerManager(),
          )
          ..dio.httpClientAdapter = replacement
          ..updateAuthToken('session');
    container
      ..invalidate(apiServiceProvider)
      ..read(apiServiceProvider);
    final onReplacement = replacement.next();
    final held = server.gate!;
    server.gate = null;
    held.complete();
    check(await onReplacement).equals('Asia/Kathmandu');
    check(replacement.zones).deepEquals(['Asia/Kathmandu']);
  });
}

/// Open WebUI's `/auths/update/timezone`, recording each zone sent.
final class _Owui implements HttpClientAdapter {
  final zones = <String>[];
  Completer<String>? _next;

  /// `ask <zone>` and `answer <zone>`, in the order they happened.
  final events = <String>[];

  /// While set, a request waits for it before it is answered; [arrived]
  /// completes when one is waiting.
  Completer<void>? gate;
  Completer<void> arrived = Completer<void>();

  /// A request made after another through the same client: once it has
  /// arrived, so would the earlier one have, were it not waiting.
  final markerArrived = Completer<void>();
  final markerGate = Completer<void>();

  /// The next zone sent.
  Future<String> next() => (_next = Completer<String>()).future;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    if (options.uri.path == '/api/v1/marker') {
      markerArrived.complete();
      await markerGate.future;
      return ResponseBody.fromString('{}', 200);
    }
    check(options.uri.path).equals('/api/v1/auths/update/timezone');
    final body = await requestStream!.expand((chunk) => chunk).toList();
    final zone = (jsonDecode(utf8.decode(body)) as Map)['timezone'] as String;
    zones.add(zone);
    events.add('ask $zone');
    _next?.complete(zone);
    _next = null;
    final waiting = gate;
    if (waiting != null) {
      if (!arrived.isCompleted) arrived.complete();
      await waiting.future;
    }
    events.add('answer $zone');
    return ResponseBody.fromString('{"status": true}', 200);
  }

  @override
  void close({bool force = false}) {}
}
