import 'dart:async';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'core.dart';

/// A client of an RPC session over [turns], and the models and calls beside
/// it, as a window or a native page has one.
Future<json_rpc.Peer> windowClientOf(
  CoreRuntime runtime,
  EventBus events,
  TurnsService turns,
) async {
  final app = runtime.container;
  final modelsService = ModelsService(app, events: events);
  final calls = CallsService(
    app,
    events: events,
    turns: turns,
    ports: runtime.calls,
  );
  addTearDown(calls.dispose);
  return windowClientOver(
    events,
    () => CoreServices(turns: turns, models: modelsService, calls: calls),
  );
}

/// A client of an RPC session over [services] alone.
Future<json_rpc.Peer> windowClientOver(
  EventBus events,
  CoreServices Function() services,
) async {
  final pipe = StreamChannelController<String>(sync: true);
  final session = RpcSession(
    sessionId: 'page',
    channel: pipe.local,
    system: SystemService(
      paths: testDaemonPaths,
      platform: 'ios',
      daemonVersion: '0.0.0-test',
      requestStop: (_) => fail('nothing here stops the host'),
    ),
    events: events,
    services: services,
  );
  unawaited(session.listen());
  final client = json_rpc.Peer(pipe.foreign);
  unawaited(client.listen());
  addTearDown(() async {
    await client.close();
    await session.close();
  });
  await client.sendRequest(
    ConduitMethods.systemHandshake,
    HandshakeRequest(
      protocolVersion: kConduitProtocolVersion,
      clientName: 'test',
      clientVersion: '0.0.0',
      windowKind: WindowKind.headless,
      locale: 'en',
    ).toJson(),
  );
  return client;
}
