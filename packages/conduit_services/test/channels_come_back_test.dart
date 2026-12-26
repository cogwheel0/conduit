@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart'
    show channelsListProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/unanswered_reads.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart' show ConduitEventSpecs;
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An Open WebUI server that is away, fails, or has one channel.
final class _Server implements HttpClientAdapter {
  bool away = false;
  int status = 200;
  int channelReads = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final channels = options.uri.path.startsWith('/api/v1/channels');
    if (channels) channelReads++;
    if (away) throw const SocketException('No route to host');
    return ResponseBody.fromString(
      channels ? '[{"id":"c1","name":"garden-club"}]' : '{}',
      channels ? status : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The list of channels whose first read failed.
void main() {
  late _Server server;
  late ApiService api;
  late ProviderContainer container;
  late ChannelsService channels;
  late int changes;

  setUp(() {
    server = _Server();
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Home',
        url: 'https://openwebui.example.com',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final reads = UnansweredReads();
    container = ProviderContainer(
      observers: [reads],
      // As after the last one.
      retry: (_, _) => null,
      overrides: [
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(api),
        settledActiveAccountIdProvider.overrideWith(_SettledAccount.new),
        authTokenProvider3.overrideWith((ref) => 'token'),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'robin',
            email: 'robin@example.com',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) => <String, dynamic>{}),
      ],
    );
    addTearDown(container.dispose);
    reads.readAgainIn(container);
    changes = 0;
    final events = EventBus()
      ..tap((event, _, _) {
        if (event == ConduitEventSpecs.channelsChanged.name) changes++;
      });
    channels = ChannelsService(container, events: events);
  });

  Future<List<String>> names() async => [
    for (final channel in (await channels.list()).channels) channel.name,
  ];

  test('comes by itself once the server answers something else', () async {
    server.away = true;
    await expectLater(channels.list(), throwsA(anything));
    server
      ..away = false
      ..channelReads = 0;
    await api.getUserPermissions();
    await pumpEventQueue();
    expect(server.channelReads, 1);
    expect(container.read(channelsListProvider).value, hasLength(1));
    expect(await names(), ['garden-club']);
    expect(server.channelReads, 1);
  });

  test('is asked for anew by Try Again, whatever failed it', () async {
    for (final (away, status) in [(true, 200), (false, 500)]) {
      server
        ..away = away
        ..status = status;
      await expectLater(channels.list(), throwsA(anything));
      server.channelReads = 0;
      await expectLater(channels.list(), throwsA(anything));
      expect(server.channelReads, 1, reason: '$away $status');
    }
    server.status = 200;
    expect(await names(), ['garden-club']);
  });

  test('is asked for anew by Try Again over a list from before', () async {
    expect(await names(), ['garden-club']);
    server.status = 500;
    container.invalidate(channelsListProvider);
    await expectLater(channels.list(), throwsA(anything));
    expect(container.read(channelsListProvider).hasValue, isTrue);
    server.channelReads = changes = 0;
    await expectLater(channels.list(), throwsA(anything));
    await pumpEventQueue();
    expect(server.channelReads, 1);
    // A window asks again on each.
    expect(changes, 0);
    server.status = 200;
    expect(await names(), ['garden-club']);
    await pumpEventQueue();
    expect(changes, 1);
  });
}

class _SettledAccount extends SettledActiveAccountId {
  @override
  String? build() => 'account-robin';
}
