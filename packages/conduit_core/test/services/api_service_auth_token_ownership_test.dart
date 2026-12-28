import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  test('what a refusal is filtered by is each token a request went out with, '
      'also the one before a renewal', () async {
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: 'token-first',
    );
    api.dio.httpClientAdapter = _RecordingAdapter();
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    await api.dio.get<void>('/api/v1/chats/');
    for (final token in ['token-unused', 'token-now']) {
      api.updateAuthToken(token);
    }
    check(api.sentSecrets.toSet()).deepEquals({'token-first', 'token-now'});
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

  test('a second try whose token ran out is renewed through another client, '
      'and goes out again as the same session', () async {
    String token(int exp) =>
        sessionToken(user: 'user-1', session: 'session-a', exp: exp);
    const server = ServerConfig(
      id: 'server',
      name: 'Server',
      url: 'https://server.example',
    );
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: server,
      workerManager: workerManager,
      authToken: token(1),
    );
    // As the app renews: over a client that is signed in as nobody.
    final renewing = ApiService(
      serverConfig: server,
      workerManager: workerManager,
    );
    addTearDown(() {
      api.dispose();
      renewing.dispose();
      workerManager.dispose();
    });
    const refresh = '/api/v1/auths/sessions/refresh';
    final sent = <String>[];
    final adapter = _AnsweringAdapter((options) {
      final bearer = options.headers[HttpHeaders.authorizationHeader];
      final path = options.uri.path;
      sent.add(path == '/one' ? '$path $bearer' : path);
      return switch (path) {
        '/api/config' => (
          200,
          '{"status":true,"version":"0.14.3",'
              '"features":{"enable_calendar":true}}',
        ),
        refresh => (200, '{}'),
        _ when bearer == 'Bearer ${token(2)}' => (200, 'true'),
        // Its token runs out before the second try.
        _ when sent.contains('/api/config') => (
          401,
          '{"detail":"Your session has expired or the token is invalid. '
              'Please sign in again."}',
        ),
        _ => (404, '"404 page not found"'),
      };
    });
    api.dio.httpClientAdapter = adapter;
    renewing.dio.httpClientAdapter = adapter;
    api.setAuthCallbacks(
      renewSession: (stale) async {
        await renewing.dio.post<dynamic>(refresh, data: const {});
        api.updateAuthToken(token(2));
        return token(2);
      },
    );

    final answer = await api.sureOf404(() => api.dio.get<dynamic>('/one'));

    check(answer.data).equals(true);
    check(sent).deepEquals([
      '/one Bearer ${token(1)}',
      '/api/config',
      '/one Bearer ${token(1)}',
      refresh,
      '/one Bearer ${token(2)}',
    ]);
  });

  test('server settings answered as to nobody are asked for again as the '
      'account, once its session is renewed', () async {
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
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
    var renewals = 0;
    String? next = token(2);
    api.setAuthCallbacks(
      renewSession: (stale) async {
        renewals++;
        if (next case final renewed?) api.updateAuthToken(renewed);
        return next;
      },
    );
    // As Open WebUI 0.14.3: a token that ran out is not refused here.
    final asked = <String>[];
    api.dio.httpClientAdapter = _ConfigAdapter((bearer) {
      asked.add(bearer);
      return bearer == 'Bearer ${token(2)}';
    });

    final config = await api.getBackendConfig(withAudio: false);
    check(config?.enableCalendar).equals(true);
    check(renewals).equals(1);
    check(asked).deepEquals(['Bearer ${token(1)}', 'Bearer ${token(2)}']);

    // Read as the account: nothing to renew.
    await api.getBackendConfig(withAudio: false);
    check(renewals).equals(1);

    // Nothing renews it: the answer stands, with what anybody is told.
    api.updateAuthToken(token(3));
    next = null;
    final bare = await api.getBackendConfig(withAudio: false);
    check(bare?.version).equals('0.14.3');
    check(bare?.enableCalendar).isNull();

    // A server before 0.14.2 has no session to renew.
    api.updateAuthToken(legacyToken(user: 'user-1'));
    await api.getBackendConfig(withAudio: false);
    check(renewals).equals(2);

    // The renewed token gets no more than the old one: this server says no
    // more to that session, which is not renewed for it again.
    asked.clear();
    api.updateAuthToken(token(4));
    next = token(5);
    await api.getBackendConfig(withAudio: false);
    check(asked).deepEquals(['Bearer ${token(4)}', 'Bearer ${token(5)}']);
    check(renewals).equals(3);
    api.updateAuthToken(token(6));
    next = token(7);
    await api.getBackendConfig(withAudio: false);
    check(renewals).equals(3);

    // Another sign-in is asked for anew.
    api.updateAuthToken(
      sessionToken(user: 'user-1', session: 'session-b', exp: 8),
    );
    next = sessionToken(user: 'user-1', session: 'session-b', exp: 9);
    await api.getBackendConfig(withAudio: false);
    check(renewals).equals(4);
  });

  test('a 401 that refuses something other than the token is neither '
      'renewed nor sent again, streamed or not, and is handed on whole',
      () async {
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
    api.setAuthCallbacks(
      renewSession: (stale) async {
        renewals++;
        api.updateAuthToken(token(9 + renewals));
        return token(9 + renewals);
      },
    );
    final held = <String, Completer<void>>{};
    final sent = <String>[];
    final adapter = _GatedAdapter((options) async {
      sent.add(options.path);
      await held.remove(options.path)?.future;
      return 401;
    })..refusal = 'Invalid or already used code.';
    api.dio.httpClientAdapter = adapter;
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
    final streamed = Options(
      responseType: ResponseType.stream,
      validateStatus: (status) => status != null && status < 600,
    );
    Future<String?> detailOf(ResponseBody body) async => (jsonDecode(
      utf8.decode(await body.stream.fold(<int>[], (a, b) => a..addAll(b))),
    ) as Map)['detail'] as String?;

    // With the token in use: a wrong code, a route for admins (Open WebUI
    // words it with 401), and a terminal's own refusal passed through.
    for (final refusal in [
      'You do not have permission to access this resource. Please contact '
          'your administrator for assistance.',
      'Not authenticated',
      adapter.refusal,
    ]) {
      adapter.refusal = refusal;
      await check(
        api.dio.post<dynamic>('/api/v1/auths/mfa/replace', data: {'c': '0'}),
      ).throws<DioException>();
    }
    final refused = await api.dio.post<ResponseBody>(
      '/api/chat/completions',
      data: {'stream': true},
      options: streamed,
    );
    check(refused.statusCode).equals(401);
    check(await detailOf(refused.data!)).equals(adapter.refusal);
    // With an earlier token of the session, renewed while it was out.
    final gate = held['/api/v1/auths/mfa/enroll/confirm'] = Completer<void>();
    final out = api.dio.post<dynamic>(
      '/api/v1/auths/mfa/enroll/confirm',
      data: {'code': '0'},
    );
    await pumpEventQueue();
    api.updateAuthToken(token(9));
    gate.complete();
    await check(out).throws<DioException>();

    check(renewals).equals(0);
    check(sent).deepEquals([
      for (var i = 0; i < 3; i++) '/api/v1/auths/mfa/replace',
      '/api/chat/completions',
      '/api/v1/auths/mfa/enroll/confirm',
    ]);

    // A streamed refusal of the token itself is renewed and sent once more.
    adapter.refusal = 'Invalid token';
    final again = await api.dio.post<ResponseBody>(
      '/api/chat/completions',
      data: {'stream': true},
      options: streamed,
    );
    check(renewals).equals(1);
    check(sent.skip(5)).length.equals(2);
    check(again.statusCode).equals(401);
    check(await detailOf(again.data!)).equals('Invalid token');
  });

  test('a streamed request whose client refuses a 401 (as the chat export '
      'and file content do) is renewed and sent once more when the token was '
      'refused, and handed back whole when something else was', () async {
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
    api.setAuthCallbacks(
      renewSession: (stale) async {
        renewals++;
        api.updateAuthToken(token(1 + renewals));
        return token(1 + renewals);
      },
    );
    var taken = 'Bearer ${token(2)}';
    final sent = <String>[];
    final adapter = _GatedAdapter((options) async {
      sent.add(options.path);
      return options.headers[HttpHeaders.authorizationHeader] == taken
          ? 200
          : 401;
    });
    api.dio.httpClientAdapter = adapter;
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    // Refused as Open WebUI refuses a token that ran out.
    await (await api.openChatLibraryExport()).drain<void>();
    check(renewals).equals(1);
    check(sent).deepEquals(['/api/v1/chats/all', '/api/v1/chats/all']);

    // Refused for something else: a file it cannot find.
    taken = '';
    adapter.refusal = "We could not find what you're looking for :/";
    final DioException failure;
    try {
      await api.dio.get<ResponseBody>(
        '/api/v1/files/file-1/content',
        options: Options(responseType: ResponseType.stream),
      );
      fail('a 401 was answered');
    } on DioException catch (e) {
      failure = e;
    }
    check(renewals).equals(1);
    check(sent).length.equals(3);
    final body = failure.response!.data as ResponseBody;
    final read = utf8.decode(
      await body.stream.fold(<int>[], (a, b) => a..addAll(b)),
    );
    check((jsonDecode(read) as Map)['detail']).equals(adapter.refusal);
  });

  test('a streamed refusal whose body fails part-way is handed back as '
      'what was read, then that failure', () async {
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: sessionToken(user: 'user-1', session: 'session-a', exp: 1),
    );
    api.setAuthCallbacks(renewSession: (stale) async => null);
    api.dio.httpClientAdapter = _BrokenRefusalAdapter();
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    final DioException failure;
    try {
      await api.dio.get<ResponseBody>(
        '/api/v1/files/file-1/content',
        options: Options(responseType: ResponseType.stream),
      );
      fail('a 401 was answered');
    } on DioException catch (e) {
      failure = e;
    }
    final read = <int>[];
    Object? broke;
    try {
      await for (final chunk in (failure.response!.data as ResponseBody)
          .stream) {
        read.addAll(chunk);
      }
    } catch (e) {
      broke = e;
    }
    check(utf8.decode(read)).equals('{"detail":');
    check(broke).isA<StateError>()
        .has((e) => e.message, 'message')
        .equals('connection reset');
  });

  for (final chunks in [66, 1]) {
    test('a streamed refusal longer than a token refusal can be, in $chunks '
        'chunks, is handed back as an ordinary refusal, unread past its first '
        '4 KiB, and whole', () async {
      final workerManager = WorkerManager(worker: const InlineWorkerPort());
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://server.example',
        ),
        workerManager: workerManager,
        authToken: sessionToken(user: 'user-1', session: 'session-a', exp: 1),
      );
      var renewals = 0;
      api.setAuthCallbacks(
        renewSession: (stale) async {
          renewals++;
          return null;
        },
      );
      final adapter = _LongRefusalAdapter(chunks: chunks);
      api.dio.httpClientAdapter = adapter;
      addTearDown(() {
        api.dispose();
        workerManager.dispose();
      });

      final DioException failure;
      try {
        await api.dio.get<ResponseBody>(
          '/api/v1/files/file-1/content',
          options: Options(responseType: ResponseType.stream),
        );
        fail('a 401 was answered');
      } on DioException catch (e) {
        failure = e;
      }
      check(failure.response?.statusCode).equals(401);
      check(renewals).equals(0);
      if (chunks > 1) check(adapter.pulled).isLessThan(adapter.chunks);

      final read = <List<int>>[];
      final stream = (failure.response!.data as ResponseBody).stream;
      await for (final chunk in stream) {
        read.add(chunk);
      }
      // The bytes read to judge it come first, the rest of their chunk next.
      check(read.first.length).equals(4096);
      check(
        utf8.decode([for (final chunk in read) ...chunk]),
      ).equals(_LongRefusalAdapter.body);
      check(adapter.pulled).equals(adapter.chunks);
    });
  }

  group('a streamed refusal longer than a token refusal can be', () {
    late WorkerManager workerManager;
    late ApiService api;

    ApiService client(_LongRefusalAdapter adapter) {
      workerManager = WorkerManager(worker: const InlineWorkerPort());
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://server.example',
        ),
        workerManager: workerManager,
        authToken: sessionToken(user: 'user-1', session: 'session-a', exp: 1),
      )..dio.httpClientAdapter = adapter;
      addTearDown(() {
        api.dispose();
        workerManager.dispose();
      });
      return api;
    }

    test('for a file\'s content: its connection is closed, not left '
        'waiting for a read', () async {
      final adapter = _LongRefusalAdapter();
      await check(client(adapter).getFileContent('file-1'))
          .throws<DioException>();
      await adapter.ended.future;
      check(adapter.closed).isTrue();
      check(adapter.pulled).isLessThan(adapter.chunks);
    });

    test('for the chat export: its connection is closed, not read on or '
        'left waiting for a read, a caller\'s token left as it was', () async {
      final adapter = _LongRefusalAdapter();
      final callers = CancelToken();
      await check(client(adapter).openChatLibraryExport(cancelToken: callers))
          .throws<DioException>();
      await adapter.ended.future;
      check(adapter.closed).isTrue();
      check(adapter.pulled).isLessThan(adapter.chunks);
      check(callers.isCancelled).isFalse();
    });
  });
}

/// A 401 that opens as a token refusal and runs on far past one, a chunk a
/// turn of the event loop as a network gives them, each counted as it is
/// pulled. Dio reads ahead into its own stream until that stream's reader
/// pauses it.
final class _LongRefusalAdapter implements HttpClientAdapter {
  _LongRefusalAdapter({this.chunks = 66});

  final int chunks;
  static final body =
      '{"detail":"Invalid token","pad":"${'x' * 1024 * 64}"}';

  var pulled = 0;

  /// The body ended, read to its end or called off.
  var closed = false;
  final ended = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = utf8.encode(body);
    final size = (bytes.length / chunks).ceil();
    Stream<Uint8List> stream() async* {
      try {
        for (var at = 0; at < bytes.length; at += size) {
          await Future<void>(() {});
          pulled++;
          yield Uint8List.fromList(
            bytes.sublist(at, (at + size).clamp(0, bytes.length)),
          );
        }
      } finally {
        closed = true;
        if (!ended.isCompleted) ended.complete();
      }
    }

    return ResponseBody(
      stream(),
      401,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A 401 whose body breaks off after its first bytes.
final class _BrokenRefusalAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Stream<Uint8List> body() async* {
      yield Uint8List.fromList(utf8.encode('{"detail":'));
      throw StateError('connection reset');
    }

    return ResponseBody(
      body(),
      401,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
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

/// Answers each request with a status and JSON.
class _AnsweringAdapter implements HttpClientAdapter {
  _AnsweringAdapter(this.answer);

  final (int, String) Function(RequestOptions options) answer;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final (status, body) = answer(options);
    return ResponseBody.fromString(
      body,
      status,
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

  /// What a 401 says: by default, Open WebUI's words for a token that has
  /// run out (as the local 0.14.2 and 0.14.3 servers answered).
  String refusal = '401 Unauthorized';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final code = await status(options);
    return ResponseBody.fromString(
      code == 401 ? jsonEncode({'detail': refusal}) : '{}',
      code,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// `/api/config` as Open WebUI answers it: with what an account is told only
/// where [knows] takes the bearer.
class _ConfigAdapter implements HttpClientAdapter {
  _ConfigAdapter(this.knows);

  final bool Function(String bearer) knows;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final account = knows(
      options.headers[HttpHeaders.authorizationHeader] as String,
    );
    return ResponseBody.fromString(
      jsonEncode({
        'status': true,
        'version': '0.14.3',
        'features': {
          'auth': true,
          'enable_websocket': true,
          if (account) ...{'enable_calendar': true, 'enable_automations': true},
        },
      }),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
