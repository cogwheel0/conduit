import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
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

import '../../support/on_fake_time.dart';

const _thread = '/channels/c-42?thread=m-7';
const _inUse = ServerConfig(
  id: 'robin',
  name: 'Garden',
  url: 'http://192.0.2.10:3000',
);
const _another = ServerConfig(
  id: 'juniper',
  name: 'Library',
  url: 'https://other.example.test',
);

void main() {
  late _Server server;
  late Object session;
  late ProviderContainer container;

  // The client, none while the account's server is read again.
  late ApiService? client;
  late Completer<ServerConfig?> serverRead;
  late bool signedIn;
  late bool signingOut;
  late String? token;
  late bool channelsAllowed;
  late int permissionsAsked;

  ApiService clientFor(ServerConfig config) {
    final api = ApiService(
      serverConfig: config,
      workerManager: WorkerManager(),
      authToken: 'token-a',
    )..dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    return api;
  }

  ProviderContainer open({
    PrimaryAccountKind kind = PrimaryAccountKind.openWebUi,
  }) {
    client = clientFor(_inUse);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) => serverRead.future),
        isAuthenticatedProvider2.overrideWith((ref) => signedIn),
        isAuthLoadingProvider2.overrideWith((ref) => signingOut),
        authTokenProvider3.overrideWith((ref) => token),
        userPermissionsProvider.overrideWith((ref) async {
          permissionsAsked++;
          return {
            'features': {'channels': channelsAllowed},
          };
        }),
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

  setUp(() async {
    server = _Server();
    session = Object();
    serverRead = Completer()..complete(_inUse);
    signedIn = true;
    signingOut = false;
    token = 'token-a';
    channelsAllowed = true;
    permissionsAsked = 0;
    container = open();
    await container.read(activeServerProvider.future);
  });

  /// As a new route, new proxy cookies or [next], another account's server, do;
  /// gives what brings the next one.
  void Function() loseClient({ServerConfig next = _inUse}) {
    client = null;
    serverRead = Completer();
    container
      ..invalidate(apiServiceProvider)
      ..invalidate(activeServerProvider);
    return () {
      client = clientFor(next);
      container.invalidate(apiServiceProvider);
      serverRead.complete(next);
    };
  }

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

  for (final link in [_thread, 'https://garden.example.test$_thread']) {
    test(
      '$link, clicked while the connection is made again, waits for it',
      () => onFakeTime(() async {
        final bringBack = loseClient();
        final reading = readChannelLink(container, link);
        await pumpEventQueue();
        expect(server.asked, isEmpty);
        bringBack();

        expect(await reading, (channelId: 'c-42', threadId: 'm-7'));
        expect(server.asked, ['GET /api/v1/channels/c-42/messages/m-7']);
      }),
    );
  }

  for (final link in [_thread, 'https://garden.example.test$_thread']) {
    test(
      '$link, clicked while another account takes charge, is not asked of '
      "that account's server",
      () => onFakeTime(() async {
        // The session is the next account's before its server has been read.
        session = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        final bringNext = loseClient(next: _another);
        final reading = expectLater(
          readChannelLink(container, link),
          throwsA(isA<OpenWebUiAccountChangedException>()),
        );
        await pumpEventQueue();
        bringNext();

        await reading;
        expect(server.asked, isEmpty);
      }),
    );
  }

  test(
    "a link to no server of the account's does not wait for the connection",
    () async {
      loseClient();
      expect(
        await readChannelLink(
          container,
          'https://chat.example.test/channels/1/2',
        ),
        isNull,
      );
    },
  );

  test('no account asks nothing: its links open as any other', () async {
    signedIn = false;
    token = null;
    container
      ..invalidate(isAuthenticatedProvider2)
      ..invalidate(authTokenProvider3);
    expect(await readChannelLink(container, _thread), isNull);
    expect(server.asked, isEmpty);
  });

  test('an account whose session was refused, and is kept for Retry, leaves it '
      'to the channel page', () async {
    signedIn = false;
    container.invalidate(isAuthenticatedProvider2);
    expect(await readChannelLink(container, _thread), (
      channelId: 'c-42',
      threadId: 'm-7',
    ));
    expect(server.asked, isEmpty);
  });

  test('an account being signed out is asked nothing, and no channel is '
      'called missing', () async {
    signedIn = false;
    signingOut = true;
    container
      ..invalidate(isAuthenticatedProvider2)
      ..invalidate(isAuthLoadingProvider2);
    await expectLater(
      readChannelLink(container, _thread),
      throwsA(isA<OpenWebUiAccountChangedException>()),
    );
    expect(
      await readChannelLink(
        container,
        'https://chat.example.test/channels/1/2',
      ),
      isNull,
    );
    expect(server.asked, isEmpty);
  });

  for (final status in [401, 403, 404]) {
    test(
      "a sign-in proxy's page with a $status is not the server's answer",
      () async {
        server
          ..status = status
          ..page = true;
        expect(await readChannelLink(container, _thread), (
          channelId: 'c-42',
          threadId: 'm-7',
        ));
      },
    );
  }

  // A 401 is one for an account without channels only.
  for (final (status, channels, refused) in const [
    (400, true, true),
    (401, false, true),
    (401, true, false),
    (403, true, true),
    (404, true, true),
  ]) {
    test('a $status, with channels ${channels ? '' : 'not '}allowed, is '
        '${refused ? '' : 'not '}a channel or message the account cannot '
        'see', () async {
      server.status = status;
      // Not read before: the link waits for them.
      channelsAllowed = channels;
      for (final link in ['/channels/c-42', _thread]) {
        final read = readChannelLink(container, link);
        refused
            ? await expectLater(
                read,
                throwsA(isA<ChannelLinkUnavailableException>()),
                reason: link,
              )
            : expect((await read)?.channelId, 'c-42', reason: link);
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

  test("a proxy's 401 opens the channel page without asking for the "
      'permissions', () async {
    server
      ..status = 401
      ..page = true;
    expect((await readChannelLink(container, _thread))?.channelId, 'c-42');
    expect(permissionsAsked, 0);
  });

  for (final status in [200, 401, 404]) {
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
      expect(permissionsAsked, 0);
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

  /// Whether a proxy in front answers, with a page of its own.
  bool page = false;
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
        Headers.contentTypeHeader: [
          page ? 'text/html; charset=utf-8' : Headers.jsonContentType,
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
