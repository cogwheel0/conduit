@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/testing.dart' show FakeAppLifecycle;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

/// The phone's native list of Hermes chats, as the app starts it: a connection
/// saved by an earlier run, its secrets read from the keychain, and the
/// in-process host with all of its services.
void main() {
  late FakeHermesGateway gateway;
  late CoreRuntime runtime;
  late json_rpc.Peer phone;
  late List<String> heard;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('hermes-rows');
    addTearDown(() => dir.deleteSync(recursive: true));
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    var pinned = false;
    gateway.rest['PATCH /api/sessions/stored-1'] = (_, sent) {
      pinned = (sent! as Map)['pinned'] == true;
      return (200, {'ok': true});
    };
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': [
          if (uri.queryParameters['archived'] != 'only')
            {'id': 'stored-1', 'title': 'Ferry times', 'pinned': pinned},
        ],
      },
    );
    final preferences = InMemoryKeyValueStore();
    final secrets = InMemorySecureKeyValueStore();
    Future<CoreRuntime> start() => startTestCore(
      dir,
      preferences: preferences,
      secureStore: secrets,
      lifecycle: FakeAppLifecycle(),
    );
    final earlier = await start();
    final admin = HermesAdminService(earlier.container);
    final saved = await admin.saveConnection(
      HermesConnectionEdit(
        name: 'Harbour',
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    await admin.activate(saved.savedId!);
    admin.dispose();
    await earlier.dispose();

    runtime = await start();
    addTearDown(runtime.dispose);
    final host = InProcessProtocolHost(
      container: runtime.container,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing stops this host'),
      ),
      window: await WindowPorts.open(),
      sendBytes: (_) async {},
    );
    addTearDown(host.dispose);
    final pipe = StreamChannelController<String>(sync: true);
    final session = host.open(
      'phone',
      send: (message) async => pipe.local.sink.add(message),
    );
    pipe.local.stream.listen(session.receive);
    phone = json_rpc.Peer(pipe.foreign);
    addTearDown(phone.close);
    heard = <String>[];
    registerEventSink(phone, onEvent: (e) => heard.add(e.event));
    unawaited(phone.listen());
    await phone.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.main,
        locale: 'en',
      ).toJson(),
    );
  });

  Future<HermesSessionDto> row() async => HermesSessions.fromJson(
    await phone.sendRequest(ConduitMethods.hermesSessions)
        as Map<String, dynamic>,
  ).sessions.single;

  /// [row]'s chat pinned or not, as its menu asks; whether it is then.
  Future<bool> pin(HermesSessionDto row, bool pinned) async {
    final lists = HermesSessions.fromJson(
      await phone.sendRequest(
        ConduitMethods.hermesSessionsUpdate,
        HermesSessionUpdate(
          id: row.id,
          pinned: pinned,
          connection: row.connection,
        ).toJson(),
      ) as Map<String, dynamic>,
    );
    return lists.sessions.single.pinned;
  }

  test('a chat listed after a start can be changed, also once the client has '
      'been built again for the same connection', () async {
    final listed = await row();
    expect(await pin(listed, true), isTrue);

    // As when another client of the connection renewed its tokens.
    runtime.container.invalidate(hermesApiServiceProvider);
    await pumpEventQueue();
    expect(await pin(listed, false), isFalse);
    expect((await row()).connection, listed.connection);
  });

  test('a client built again is told, as what else names the connection '
      'names another now', () async {
    await row();
    await pumpEventQueue();
    heard.clear();
    runtime.container
      ..invalidate(hermesApiServiceProvider)
      ..read(hermesApiServiceProvider);
    await pumpEventQueue();
    expect(heard, contains(ConduitEvents.hermesChanged));
  });
}
