import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _thread = '/channels/c-42?thread=m-7';
const _inUse = ServerConfig(
  id: 'robin',
  name: 'Garden',
  url: 'http://192.0.2.10:3000',
);

void main() {
  late _Server server;
  late Object session;
  late ProviderContainer container;

  ProviderContainer open({
    PrimaryAccountKind kind = PrimaryAccountKind.openWebUi,
  }) {
    final api = ApiService(
      serverConfig: _inUse,
      workerManager: WorkerManager(),
      authToken: 'token-a',
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => _inUse),
        primaryAccountKindProvider.overrideWithValue(kind),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => [
            _account('robin', [_inUse.url, 'https://garden.example.test']),
            _account('juniper', ['https://other.example.test']),
          ],
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() {
    server = _Server();
    session = Object();
    container = open();
  });

  test('a channel, and a thread by another address of the server, open once '
      'the server has given them', () async {
    expect(await readChannelLink(container, '/channels/c-42'), (
      channelId: 'c-42',
      threadId: null,
    ));
    expect(
      await readChannelLink(container, 'https://garden.example.test$_thread'),
      (channelId: 'c-42', threadId: 'm-7'),
    );
    expect(server.asked, [
      'GET /api/v1/channels/c-42',
      'GET /api/v1/channels/c-42/messages/m-7',
    ]);
  });

  test("another account's server, a web page and a LibreChat account ask "
      'nothing', () async {
    for (final link in [
      'https://other.example.test/channels/c-42',
      'https://garden.example.test/channels/c-42/encrypted',
      'https://garden.example.test/blog',
    ]) {
      expect(await readChannelLink(container, link), isNull, reason: link);
    }
    final libreChat = open(kind: PrimaryAccountKind.libreChat);
    expect(await readChannelLink(libreChat, '/channels/c-42'), isNull);
    expect(server.asked, isEmpty);
  });

  for (final status in [400, 401, 403, 404]) {
    test('a $status is a channel or message the account cannot see', () async {
      server.status = status;
      for (final link in ['/channels/c-42', _thread]) {
        await expectLater(
          readChannelLink(container, link),
          throwsA(isA<ChannelLinkUnavailableException>()),
          reason: link,
        );
      }
    });
  }

  test('a server that cannot say leaves it to the channel page', () async {
    const link = (channelId: 'c-42', threadId: 'm-7');
    server.status = 502;
    expect(await readChannelLink(container, _thread), link);
    server.offline = true;
    expect(await readChannelLink(container, _thread), link);
  });

  for (final status in [200, 404]) {
    test('another account in charge by the time of a $status', () async {
      server
        ..status = status
        ..whileReading = () {
          session = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
        };
      await expectLater(
        readChannelLink(container, _thread),
        throwsA(isA<OpenWebUiAccountChangedException>()),
      );
    });
  }
}

OpenWebUiAccountEntry _account(String id, List<String> addresses) =>
    OpenWebUiAccountEntry(
      account: OpenWebUiAccount(id: id, serverId: 'server-$id'),
      server: OpenWebUiServer(
        id: 'server-$id',
        name: id,
        endpoints: [
          for (final (i, url) in addresses.indexed)
            OpenWebUiEndpoint(id: 'endpoint-$i', url: url),
        ],
      ),
      summary: const OpenWebUiAccountSummary(),
      isActive: id == _inUse.id,
      hasSession: true,
    );

final class _Server implements HttpClientAdapter {
  int status = 200;
  bool offline = false;
  void Function()? whileReading;
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.method} ${options.uri.path}');
    whileReading?.call();
    if (offline) throw const SocketException('offline');
    return ResponseBody.fromString(
      jsonEncode(
        status == 200
            ? {'id': options.uri.pathSegments.last, 'channel_id': 'c-42'}
            : {'detail': 'refused'},
      ),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
