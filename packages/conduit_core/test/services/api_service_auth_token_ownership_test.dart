import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:drift/native.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:conduit_core/conduit_core.dart';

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

  test('logout uses POST and remains bound to its auth snapshot', () async {
    final workerManager = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example',
      ),
      workerManager: workerManager,
      authToken: 'original-session',
    );
    final adapter = _RecordingAdapter();
    api.dio.httpClientAdapter = adapter;
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    final original = api.captureAuthSnapshot();
    await api.logout(authSnapshot: original);
    final request = adapter.requests.single;
    check(request.method).equals('POST');
    check(request.path).equals('/api/v1/auths/signout');
    check(request.headers[HttpHeaders.authorizationHeader])
        .equals('Bearer original-session');

    api.updateAuthToken('newer-session');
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
    check(adapter.requests.length).equals(1);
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
