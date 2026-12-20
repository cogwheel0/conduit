import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:drift/native.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:conduit_core/conduit_core.dart';

import '../support/openwebui_session_tokens.dart';

void main() {
  test('legacy ServerConfig apiKey is never used as an auth token', () async {
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
        apiKey: 'legacy-config-bearer',
      ),
      workerManager: workerManager,
    );
    final adapter = _RecordingAdapter();
    api.dio.httpClientAdapter = adapter;
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    await api.dio.get<void>('/api/config');
    check(
      adapter.requests.single.headers.keys.map(
        (header) => header.toLowerCase(),
      ),
    ).not((headers) => headers.contains('authorization'));

    api.updateAuthToken('owned-session-token');
    await api.dio.get<void>('/api/config');
    check(adapter.requests.last.headers['Authorization'])
        .equals('Bearer owned-session-token');
  });

  test(
    'credentialed API client never follows a cross-origin redirect',
    () async {
      final destination = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      var destinationRequests = 0;
      destination.listen((request) async {
        destinationRequests++;
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });

      final source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? sourceProxyCredential;
      String? sourceAuthorization;
      source.listen((request) async {
        sourceProxyCredential = request.headers.value('x-proxy-credential');
        sourceAuthorization = request.headers.value(
          HttpHeaders.authorizationHeader,
        );
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://${destination.address.host}:${destination.port}/collect',
        );
        await request.response.close();
      });

      final workerManager = WorkerManager(worker: const InlineWorkerPort());
      final api = ApiService(
        serverConfig: ServerConfig(
          id: 'redirect-source',
          name: 'Redirect source',
          url: 'http://${source.address.host}:${source.port}',
          customHeaders: const {'X-Proxy-Credential': 'proxy-secret'},
        ),
        workerManager: workerManager,
        authToken: 'session-secret',
      );
      addTearDown(() async {
        api.dispose();
        workerManager.dispose();
        await source.close(force: true);
        await destination.close(force: true);
      });

      await expectLater(
        api.dio.get<void>('/redirect'),
        throwsA(isA<DioException>()),
      );
      await Future<void>.delayed(Duration.zero);

      check(sourceProxyCredential).equals('proxy-secret');
      check(sourceAuthorization).equals('Bearer session-secret');
      check(destinationRequests).equals(0);
    },
  );

  test(
    'queued note and folder sync never follows a replacement session',
    () async {
      final workers = WorkerManager(worker: const InlineWorkerPort());
      addTearDown(workers.dispose);
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
        ),
        workerManager: workers,
        authToken: 'session-one',
      );
      addTearDown(api.dispose);
      final adapter = _RecordingAdapter();
      api.dio.httpClientAdapter = adapter;
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final client = ApiSyncApiClient(
        api,
        ownsDatabase: (candidate) => identical(candidate, db),
      ).ownedBy(db)!;
      api.updateAuthToken('session-two');
      for (final send in <Future<Object?> Function()>[
        () => client.getNoteListRaw(),
        () => client.getNoteRaw('n'),
        () => client.createNote(title: 'Field notes', data: {}),
        () => client.updateNote('n', {'title': 'New heading'}),
        () => client.deleteNote('n'),
        () => client.togglePinNote('n'),
        client.getFoldersRaw,
        () => client.createFolder(name: 'Sketches'),
        () => client.updateFolder('f', name: 'Drawings'),
        () => client.updateFolderParent('f', null),
        () => client.updateFolderExpanded('f', true),
        () => client.deleteFolder('f'),
      ]) {
        await expectLater(
          send(),
          throwsA(
            isA<DioException>().having(
              (e) => e.type,
              'type',
              DioExceptionType.cancel,
            ),
          ),
        );
      }
      expect(adapter.requests, isEmpty);
    },
  );

  test('logout uses POST and remains bound to its auth snapshot, through '
      'renewals of its session', () async {
    final first = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: first,
    );
    final adapter = _RecordingAdapter();
    api.dio.httpClientAdapter = adapter;
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    final original = api.captureAuthSnapshot();
    final epoch = api.authenticationEpoch;
    await api.logout(authSnapshot: original);
    final request = adapter.requests.single;
    check(request.method).equals('POST');
    check(request.path).equals('/api/v1/auths/signout');
    check(request.headers[HttpHeaders.authorizationHeader])
        .equals('Bearer $first');

    // A renewal is the same session: bound work goes on, with the new token.
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    api.updateAuthToken(renewed);
    check(api.authenticationEpoch).equals(epoch);
    await api.logout(authSnapshot: original);
    check(adapter.requests.last.headers[HttpHeaders.authorizationHeader])
        .equals('Bearer $renewed');
    // One read before the renewal and handed on late does not undo it.
    api.updateAuthToken(first);
    check(api.authToken).equals(renewed);

    api.updateAuthToken(
      sessionToken(user: 'user-1', session: 'session-b', exp: 2),
    );
    check(api.authenticationEpoch).not((it) => it.equals(epoch));
    await expectLater(
      api.logout(authSnapshot: original),
      throwsA(
        isA<DioException>().having(
          (error) => error.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    check(adapter.requests.length).equals(2);
  });

  test('a refusal of an earlier token of the session is answered by one '
      'try with its renewal, never reported as the session\'s', () async {
    String token(int exp) =>
        sessionToken(user: 'user-1', session: 'session-a', exp: exp);
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: token(1),
    );
    final reported = <AuthFailureKind>[];
    api.setAuthCallbacks(onAuthTokenInvalid: reported.add);
    // The server takes one bearer; a held one is refused once let go.
    var taken = '';
    final held = <String, Completer<void>>{};
    final sent = <String?>[];
    api.dio.httpClientAdapter = _GatedAdapter((options) async {
      final bearer = options.headers[HttpHeaders.authorizationHeader];
      sent.add(bearer as String?);
      final gate = held.remove(bearer);
      if (gate != null) {
        await gate.future;
        return 401;
      }
      return bearer == taken ? 200 : 401;
    });
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    Future<Response<dynamic>> renewedWhileOut(
      int from,
      int to,
      Future<Response<dynamic>> Function() request,
    ) async {
      final gate = held['Bearer ${token(from)}'] = Completer<void>();
      final out = request();
      await pumpEventQueue();
      api.updateAuthToken(token(to));
      taken = 'Bearer ${token(to)}';
      gate.complete();
      return out;
    }

    final failing = await renewedWhileOut(
      1,
      2,
      () => api.dio.get<dynamic>('/api/v1/auths/'),
    );
    check(failing.statusCode).equals(200);
    // A request that takes a refusal as its answer (a streamed chat's) is
    // tried once more the same way.
    final accepting = await renewedWhileOut(
      2,
      3,
      () => api.dio.get<dynamic>(
        '/api/v1/chats/',
        options: Options(validateStatus: (status) => status != null),
      ),
    );
    check(accepting.statusCode).equals(200);
    check(sent).deepEquals([
      for (final exp in [1, 2, 2, 3]) 'Bearer ${token(exp)}',
    ]);
    check(reported).isEmpty();

    // A refusal of the token in use is the session's, and is not tried again.
    taken = '';
    await check(api.dio.get<dynamic>('/api/v1/auths/')).throws<DioException>();
    check(sent).length.equals(5);
    check(reported).length.equals(1);
  });

  test('a refusal of the session\'s token in use is renewed and tried once '
      'more, also for a request that takes the refusal as its answer', () async {
    String token(int exp) =>
        sessionToken(user: 'user-1', session: 'session-a', exp: exp);
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: token(1),
    );
    var renewals = 0;
    String? next = token(2);
    api.setAuthCallbacks(
      renewSession: (stale) async {
        renewals++;
        final renewed = next;
        if (renewed != null) api.updateAuthToken(renewed);
        return renewed;
      },
    );
    var taken = 'Bearer ${token(2)}';
    final sent = <String?>[];
    api.dio.httpClientAdapter = _GatedAdapter((options) async {
      final bearer = options.headers[HttpHeaders.authorizationHeader];
      sent.add(bearer as String?);
      return bearer == taken ? 200 : 401;
    });
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
    final accepting = Options(validateStatus: (status) => status != null);

    final answered = await api.dio.post<dynamic>(
      '/api/chat/completions',
      data: {'stream': true},
      options: accepting,
    );
    check(answered.statusCode).equals(200);
    check(renewals).equals(1);
    check(sent).deepEquals(['Bearer ${token(1)}', 'Bearer ${token(2)}']);

    // Renewed, and refused again: the second refusal is the answer.
    next = token(3);
    taken = '';
    final again = await api.dio.post<dynamic>(
      '/api/chat/completions',
      data: {'stream': true},
      options: accepting,
    );
    check(again.statusCode).equals(401);
    check(renewals).equals(2);
    check(sent.skip(2)).deepEquals(['Bearer ${token(2)}', 'Bearer ${token(3)}']);

    // No renewal came: the refusal is handed back as it was.
    next = null;
    final unrenewed = await api.dio.post<dynamic>(
      '/api/chat/completions',
      data: {'stream': true},
      options: accepting,
    );
    check(unrenewed.statusCode).equals(401);
    check(renewals).equals(3);
    check(sent.skip(4)).deepEquals(['Bearer ${token(3)}']);
  });
}

final class _RecordingAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      '{}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _GatedAdapter implements HttpClientAdapter {
  _GatedAdapter(this.status);

  final Future<int> Function(RequestOptions options) status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    '{}',
    await status(options),
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}
