@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// `files.resolveLink` through the real client: the account's own server and
/// another host, both of which say what they were asked.
void main() {
  late HttpServer home;
  late HttpServer other;
  late List<String> askedHome;
  late List<String> askedOther;
  late void Function(HttpRequest request) answer;
  late Object epoch;
  late PrimaryAccountKind kind;
  late ApiService? client;
  late ({bool signedIn, bool loading, String? token}) auth;
  late ProviderContainer container;
  late FilesService files;

  String at(HttpServer server) => 'http://127.0.0.1:${server.port}';

  void record(HttpRequest request, Object body, [int status = 200]) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    unawaited(request.response.close());
  }

  setUp(() async {
    askedHome = [];
    askedOther = [];
    epoch = Object();
    kind = PrimaryAccountKind.openWebUi;
    answer = (request) => record(request, {
      'id': 'f-42',
      'filename': 'f-42_tides.pdf',
      'meta': {'name': 'Tide table.pdf', 'content_type': 'application/pdf'},
    });
    home = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => home.close(force: true));
    addTearDown(() => other.close(force: true));
    home.listen((request) {
      final session = request.headers.value('authorization');
      askedHome.add('${request.uri} $session');
      answer(request);
    });
    other.listen((request) {
      askedOther.add('${request.uri}');
      record(request, {'id': 'f-42', 'filename': 'theirs.pdf'});
    });

    final server = ServerConfig(id: 'garden', name: 'Garden', url: at(home));
    final workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    final api = ApiService(
      serverConfig: server,
      workerManager: workers,
      authToken: 'synthetic-token',
    );
    addTearDown(api.dispose);
    client = api;
    auth = (signedIn: true, loading: false, token: 'synthetic-token');
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) async => server),
        authTokenProvider3.overrideWith((ref) => auth.token),
        isAuthenticatedProvider2.overrideWith((ref) => auth.signedIn),
        isAuthLoadingProvider2.overrideWith((ref) => auth.loading),
        primaryAccountKindProvider.overrideWith((ref) => kind),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => [
            for (final (id, url) in [
              ('garden', 'https://garden.example.test/chat'),
              ('harbour', 'https://harbour.example.test'),
            ])
              OpenWebUiAccountEntry(
                account: OpenWebUiAccount(id: id, serverId: 'server-$id'),
                server: OpenWebUiServer(
                  id: 'server-$id',
                  name: id,
                  endpoints: [OpenWebUiEndpoint(id: 'route', url: url)],
                ),
                summary: const OpenWebUiAccountSummary(),
                isActive: id == 'garden',
                hasSession: true,
              ),
          ],
        ),
      ],
    );
    addTearDown(container.dispose);
    files = FilesService(container);
  });

  Future<ChatFileDto?> open(String url, {String account = 'garden'}) async =>
      (await files.resolveLink(FileLinkRef(url: url, accountId: account))).file;

  Matcher refused(String code) =>
      throwsA(isA<RpcError>().having((e) => e.code, 'code', code));

  const pdf = ChatFileDto(
    id: 'f-42',
    name: 'Tide table.pdf',
    contentType: 'application/pdf',
  );
  const asked = '/api/v1/files/f-42 Bearer synthetic-token';

  test('a link to a file on the account\'s server names that file, by its id '
      'alone', () async {
    for (final link in [
      '/api/v1/files/f-42/content?next=https://elsewhere.example.test',
      '${at(home)}/api/v1/files/f-42/content',
      // Another saved address: asked at the one in use.
      'https://garden.example.test/chat/api/v1/files/f-42',
    ]) {
      askedHome.clear();
      expect(await open(link), pdf, reason: link);
      expect(askedHome, [asked], reason: link);
    }
    answer = (request) => record(request, {'filename': 'heron.png'});
    expect(
      await open('/api/v1/files/f-42'),
      const ChatFileDto(id: 'f-42', name: 'heron.png', image: true),
      reason: 'a picture whose type the server never stored',
    );
  });

  test('any other link is asked of nobody', () async {
    for (final link in [
      '${at(other)}/api/v1/files/f-42/content',
      'https://harbour.example.test/api/v1/files/f-42/content',
      'https://garden.example.test/api/v1/files/f-42/content',
      '//harbour.example.test/api/v1/files/f-42',
      '/api/v1/files/../users/content',
      '/api/v1/knowledge/f-42',
      'https://example.com/tides',
    ]) {
      expect(await open(link), isNull, reason: link);
    }
    kind = PrimaryAccountKind.libreChat;
    container.invalidate(primaryAccountKindProvider);
    expect(await open('/api/v1/files/f-42'), isNull, reason: 'LibreChat');
    expect(askedHome, isEmpty);
    expect(askedOther, isEmpty);
  });

  test('the session goes nowhere the server sends the request on to', () async {
    answer = (request) {
      request.response
        ..statusCode = HttpStatus.found
        ..headers.set('location', '${at(other)}${request.uri}');
      unawaited(request.response.close());
    };
    await expectLater(
      open('/api/v1/files/f-42'),
      refused(ConduitErrorCodes.serverError),
    );
    expect(askedHome, [asked]);
    expect(askedOther, isEmpty);
  });

  test('a file that is gone or not the account\'s to read says so', () async {
    answer = (request) => record(request, {'detail': 'Not found'}, 404);
    await expectLater(
      open('/api/v1/files/f-42'),
      refused(ConduitErrorCodes.notFound),
    );
    // A proxy's own, while the server is away, says nothing of the file.
    answer = (request) => record(request, 'no such route', 404);
    await expectLater(
      open('/api/v1/files/f-42'),
      refused(ConduitErrorCodes.serverError),
    );
    await home.close(force: true);
    await expectLater(
      open('/api/v1/files/f-42'),
      refused(ConduitErrorCodes.connectionFailed),
    );
  });

  test('an account without a client has no connection', () async {
    await container.read(activeServerProvider.future);
    client = null;
    container.invalidate(apiServiceProvider);
    await expectLater(
      open('/api/v1/files/f-42'),
      refused(ConduitErrorCodes.connectionFailed),
    );
  });

  test('an account that is signed out, or being signed in, is asked for '
      'nothing', () async {
    for (final (:signedIn, :loading, :token, :asks) in [
      (signedIn: false, loading: false, token: null, asks: false),
      (signedIn: false, loading: true, token: 'synthetic-token', asks: false),
      // Refused, but kept for Retry: the server says what it makes of it.
      (signedIn: false, loading: false, token: 'synthetic-token', asks: true),
    ]) {
      auth = (signedIn: signedIn, loading: loading, token: token);
      container
        ..invalidate(isAuthenticatedProvider2)
        ..invalidate(isAuthLoadingProvider2)
        ..invalidate(authTokenProvider3);
      askedHome.clear();
      expect(await open('https://example.com/api/v1/files/f-42'), isNull);
      if (asks) {
        expect(await open('/api/v1/files/f-42'), pdf);
      } else {
        await expectLater(
          open('/api/v1/files/f-42'),
          refused(ConduitErrorCodes.sessionExpired),
        );
      }
      expect(askedHome, asks ? [asked] : isEmpty);
    }
  });

  test('a link of another account\'s message, or one read while the account '
      'changed, opens nothing', () async {
    for (final (link, account) in [
      ('/api/v1/files/f-42', 'harbour'),
      ('https://harbour.example.test/api/v1/files/f-42', 'harbour'),
      ('/api/v1/files/f-42', 'removed'),
    ]) {
      await expectLater(
        open(link, account: account),
        refused(ConduitErrorCodes.sessionExpired),
        reason: '$link of $account',
      );
    }
    // Any other site's is a link like any other there as well.
    for (final account in ['harbour', 'removed']) {
      expect(
        await open(
          'https://elsewhere.example.test/api/v1/files/f-42',
          account: account,
        ),
        isNull,
        reason: account,
      );
    }
    // The server in use is any other site's to an account that is gone.
    expect(
      await open('${at(home)}/api/v1/files/f-42', account: 'removed'),
      isNull,
    );
    expect(askedHome, isEmpty);

    void change() {
      epoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    }

    for (final (body, status) in [
      ({'id': 'f-42', 'filename': 'tides.pdf'}, 200),
      ({'detail': 'Not found'}, 404),
    ]) {
      answer = (request) {
        change();
        record(request, body, status);
      };
      await expectLater(
        open('/api/v1/files/f-42'),
        refused(ConduitErrorCodes.sessionExpired),
      );
    }
  });
}
