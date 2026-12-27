import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/address_check_client.dart'
    show upgradeSchemeLessServerUrl;
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show probeServerHealth;
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

/// A server saved with http that sends each request on to https, while it
/// [redirects].
final class _Server implements HttpClientAdapter {
  bool redirects = true;
  int status = 301;

  /// What each request ends in instead of an answer.
  Exception Function(RequestOptions options)? failure;

  /// Where it sends a request instead of on to the same address at https.
  String? signIn;

  /// What it sends requests on to, their path behind it.
  String? https;

  final asked = <Uri>[];

  /// The paths it answers at http itself, whatever else it sends on.
  final direct = <String>{};

  /// Held back until told: the answers to reads, by their path.
  final held = <String, Completer<void>>{};

  /// How often a file's bytes went out, and to which addresses.
  final files = <Uri>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.uri);
    if (failure case final failure?) {
      await requestStream?.drain<void>();
      throw failure(options);
    }
    if (options.data case FormData(files: [_, ...])) {
      await requestStream?.drain<void>();
      files.add(options.uri);
    }
    final sentOn =
        redirects &&
        options.uri.isScheme('http') &&
        !direct.contains(options.uri.path);
    await held[options.uri.path]?.future;
    return ResponseBody.fromString(
      sentOn ? '' : '{"id":"file-1","text":"high water"}',
      sentOn ? status : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (sentOn)
          'location': [
            signIn ??
                (https == null
                    ? '${options.uri.replace(scheme: 'https')}'
                    : '$https${options.uri.path}'),
          ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Connects http to a server that sends each request on to https, where nobody
/// answers.
final class _RedirectsEverything extends HttpOverrides {
  _RedirectsEverything._(this._server);

  static Future<_RedirectsEverything> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final redirect = _RedirectsEverything._(server);
    server.listen((request) {
      redirect.asked++;
      final host = request.headers.value(HttpHeaders.hostHeader);
      request.response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(
          HttpHeaders.locationHeader,
          'https://$host${request.uri}',
        )
        ..close().ignore();
    });
    return redirect;
  }

  final HttpServer _server;
  int asked = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async => url.isScheme('http')
            ? Socket.startConnect(_server.address, _server.port)
            : throw const SocketException('synthetic');
}

/// Files for a server that takes them at its https address only.
void main() {
  late _Server server;
  late ApiService api;
  late File file;

  setUp(() async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    server = _Server();
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'home',
        name: 'Harbour',
        url: 'http://chat.example',
      ),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    api.dio.httpClientAdapter = server;
    addTearDown(api.dispose);
    final folder = await Directory.systemTemp.createTemp('upload_https_');
    addTearDown(() => folder.delete(recursive: true));
    file = await File('${folder.path}/tides.txt').writeAsString('High water');
  });

  final ways = <String, Future<Object?> Function()>{
    'a file': () => api.uploadFile(file.path, 'tides.txt'),
    'a file in memory': () => api.uploadFileBytes('tides.txt', [1, 2, 3]),
    'a recording to be written down': () =>
        api.transcribeSpeech(audioBytes: Uint8List(3)),
    'a file for a terminal of the server': () => api.dio.post<dynamic>(
      '/api/v1/terminals/t1/files/upload',
      data: FormData.fromMap({
        'file': MultipartFile.fromBytes([1]),
      }),
    ),
  };
  for (final MapEntry(key: what, value: send) in ways.entries) {
    test('$what does not leave once a read was sent on to https', () async {
      await api.getUserPermissions();
      final error = await _failureOf(send);
      check(failedForHttps(error)).isTrue();
      check(server.files).isEmpty();
    });

    test('$what leaves once when nothing was read before', () async {
      for (var time = 0; time < 2; time++) {
        check(failedForHttps(await _failureOf(send))).isTrue();
      }
      check(server.files).length.equals(1);
    });
  }

  // What the app may ask before anything else, each with a client of its own.
  final checks = <String, Future<Object?> Function()>{
    'the health check': () => api.checkHealth(),
    'the health check that looks for a proxy': () =>
        api.checkHealthWithProxyDetection(),
    'the check of a route': () => probeServerHealth(api.serverConfig),
    'the question before a password or a renewal': () =>
        _failureOf(api.refuseRenewalBeforeHttps),
    'the question where a typed address leads': () =>
        upgradeSchemeLessServerUrl(api.serverConfig.url),
  };
  for (final MapEntry(key: what, value: ask) in checks.entries) {
    test('a file does not leave once $what was sent on to https', () async {
      final before = HttpOverrides.current;
      final redirect = await _RedirectsEverything.start();
      HttpOverrides.global = redirect;
      addTearDown(() => HttpOverrides.global = before);
      await ask();
      check(redirect.asked + server.asked.length).isGreaterThan(0);

      check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
      check(server.files).isEmpty();
    });
  }

  LibreChatHttpClient libreChatClient([
    ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
  ]) {
    final client = LibreChatHttpClient(
      server: LibreChatServer(
        baseUrl: 'http://chat.example',
        tailscaleRouting: routing,
      ),
      adapter: server,
    );
    addTearDown(client.close);
    return client;
  }

  test('a file stays with another client of the same server: its account was '
      'saved again, or its routing changed', () async {
    final before = libreChatClient();
    await _failureOf(() => before.dio.get<dynamic>('/api/config'));
    before.close();
    for (final routing in ServerTailscaleRouting.values) {
      final after = LibreChatApiService(libreChatClient(routing));
      final error = await _failureOf(() => _upload(after));
      check(
        because: routing.name,
        classifyUploadFailure(error!),
      ).equals(UploadFailureKind.needsHttps);
    }
    check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
    check(server.files).isEmpty();
  });

  test('a file whose own address is sent on stays, though other addresses '
      'are answered at http', () async {
    server.direct.add('/api/v1/users/permissions');
    check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
    for (var time = 0; time < 2; time++) {
      await api.getUserPermissions();
      check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
    }
    // The first, before anything was known of the server.
    check(server.files).length.equals(1);
  });

  test('a file whose own address is answered at http goes, though others are '
      'sent on', () async {
    server.direct.add('/api/v1/files/');
    await api.getUserPermissions();
    check(await api.uploadFile(file.path, 'tides.txt')).equals('file-1');
    check(server.files.single)
        .equals(Uri.parse('http://chat.example/api/v1/files/'));
  });

  test('a file stays in whatever order the answers to earlier reads '
      'come', () async {
    for (var seed = 0; seed < 24; seed++) {
      HttpsOnlyOrigins.debugReset();
      final paths = [for (var i = 0; i < 5; i++) '/api/read-$i'];
      server.direct
        ..clear()
        ..addAll(paths.skip(1));
      for (final path in paths) {
        server.held[path] = Completer();
      }
      final reads = {
        for (final path in paths) path: api.dio.get<dynamic>(path),
      };
      for (final path in [...paths]..shuffle(Random(seed))) {
        server.held[path]!.complete();
        await reads[path];
      }
      check(
        because: 'seed $seed',
        failedForHttps(await _failureOf(ways['a file']!)),
      ).isTrue();
    }
    check(server.files).isEmpty();
  });

  test('a file stays, to be tried again, when the server can no longer be '
      'reached', () async {
    await api.getUserPermissions();
    final failures = <Exception Function(RequestOptions)>[
      (_) => const SocketException('No route to host'),
      (_) => const HttpException('Connection closed'),
      (options) => DioException.receiveTimeout(
        timeout: const Duration(seconds: 20),
        requestOptions: options,
      ),
    ];
    for (final failure in failures) {
      server.failure = failure;
      final error = await _failureOf(ways['a file']!);
      check(
        because: '$error',
        classifyUploadFailure(error!),
      ).equals(UploadFailureKind.offline);

      final libreChat = LibreChatApiService(libreChatClient());
      final refused = await _failureOf(() => _upload(libreChat));
      check(
        because: 'LibreChat: $error',
        classifyUploadFailure(refused!),
      ).equals(UploadFailureKind.offline);
    }
    check(server.files).isEmpty();
  });

  test('a file on its way to a LibreChat server when the answer stops coming '
      'is not sent again by itself', () async {
    server.failure = (options) => DioException.receiveTimeout(
      timeout: const Duration(minutes: 5),
      requestOptions: options,
    );
    final libreChat = LibreChatApiService(libreChatClient());
    final error = await _failureOf(() => _upload(libreChat));
    check(classifyUploadFailure(error!))
        .equals(UploadFailureKind.indeterminate);
  });

  group('a server at a port of its own', () {
    const http = 'http://chat.example:8080';
    late ApiService api;
    setUp(() {
      api = ApiService(
        serverConfig: const ServerConfig(id: 'home', name: 'Harbour', url: http),
        workerManager: WorkerManager(),
        authToken: 'token',
      );
      api.dio.httpClientAdapter = server;
      addTearDown(api.dispose);
    });

    for (final https in [
      'https://chat.example:8443',
      'https://chat.example:8080',
      'https://chat.example',
    ]) {
      test('that sends reads on to $https gets no file, and none of what '
          'they carried goes there', () async {
        server.https = https;
        await _failureOf(api.getUserPermissions);
        final libreChat = LibreChatHttpClient(
          server: const LibreChatServer(baseUrl: http),
          adapter: server,
        );
        addTearDown(libreChat.close);
        for (final send in <Future<Object?> Function()>[
          () => api.uploadFile(file.path, 'tides.txt'),
          () => _upload(LibreChatApiService(libreChat)),
        ]) {
          check(classifyUploadFailure((await _failureOf(send))!))
              .equals(UploadFailureKind.needsHttps);
        }
        check(server.files).isEmpty();
        check(server.asked.map((uri) => uri.origin).toSet())
            .deepEquals({http});
      });
    }

    test('gets one try of a file when nothing was read before', () async {
      server.https = 'https://chat.example:8443';
      check(
        failedForHttps(
          await _failureOf(() => api.uploadFile(file.path, 'tides.txt')),
        ),
      ).isTrue();
    });
  });

  for (final elsewhere in [
    'https://else.example',
    'https://chat.example/login?to=',
  ]) {
    test('a file is not asked about for a read sent on to $elsewhere', () async {
      server.https = elsewhere;
      await _failureOf(api.getUserPermissions);
      server.asked.clear();
      await _failureOf(ways['a file']!);
      check(server.files).length.equals(1);
      check(server.asked).length.equals(1);
    });
  }

  test('a file goes once the server answers at http itself', () async {
    await api.getUserPermissions();
    server.redirects = false;
    await api.getUserPermissions();
    check(await api.uploadFile(file.path, 'tides.txt')).equals('file-1');
    check(server.files).length.equals(1);
  });

  test(
    'a file stays after a redirect elsewhere, which is no answer at http',
    () async {
      await api.getUserPermissions();
      server.signIn = 'https://chat.example/login';
      await _failureOf(api.getUserPermissions);
      check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
      check(server.files).isEmpty();
    },
  );

  test('a file stays after another server sent a read on, too', () async {
    await api.getUserPermissions();
    await api.dio.get<dynamic>('http://pictures.example/heron.png');
    for (final address in ['', 'http://pictures.example']) {
      final error = await _failureOf(
        () => api.dio.post<dynamic>(
          '$address/api/v1/files/',
          data: FormData.fromMap({
            'file': MultipartFile.fromBytes([1]),
          }),
        ),
      );
      check(because: address, failedForHttps(error)).isTrue();
    }
    check(server.files).isEmpty();
  });

  test('a file stays after a read was sent on with 303, too', () async {
    server.status = 303;
    await api.getUserPermissions();
    check(failedForHttps(await _failureOf(ways['a file']!))).isTrue();
    check(server.files).isEmpty();
  });

  test(
    'a file answered with 303 has arrived, and holds back no other',
    () async {
      server.status = 303;
      for (var time = 0; time < 2; time++) {
        check(await api.uploadFile(file.path, 'tides.txt')).equals('file-1');
      }
      check(server.files).length.equals(2);
    },
  );

  test('a file for a LibreChat server stays, too', () async {
    final client = LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'http://chat.example'),
      adapter: server,
    );
    addTearDown(client.close);
    // This client follows no redirect to another origin, not even for a read.
    await _failureOf(() => client.dio.get<dynamic>('/api/config'));
    final libreChat = LibreChatApiService(client);
    final error = await _failureOf(() => _upload(libreChat));
    check(classifyUploadFailure(error!)).equals(UploadFailureKind.needsHttps);
    check(server.files).isEmpty();
  });

  test(
    'a file for a LibreChat server leaves once when nothing was read before',
    () async {
      final client = LibreChatHttpClient(
        server: const LibreChatServer(baseUrl: 'http://chat.example'),
        adapter: server,
      );
      addTearDown(client.close);
      final libreChat = LibreChatApiService(client);
      for (var time = 0; time < 2; time++) {
        final error = await _failureOf(() => _upload(libreChat));
        check(classifyUploadFailure(error!))
            .equals(UploadFailureKind.needsHttps);
      }
      check(server.files).length.equals(1);
    },
  );

  test('a form without a file is sent: a LibreChat server may read aloud at '
      'http', () async {
    final client = LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'http://chat.example'),
      adapter: server,
    );
    addTearDown(client.close);
    await _failureOf(() => client.dio.get<dynamic>('/api/config'));
    server.redirects = false;
    final spoken = await LibreChatApiService(client).synthesize('High water');
    check(spoken.bytes).isNotEmpty();
  });

  test('a redirect elsewhere is not taken for one to https', () {
    final options = RequestOptions(path: 'http://chat.example/api/v1/files/');
    for (final location in [
      'https://else.example/api/v1/files/',
      'https://chat.example/login',
    ]) {
      check(
        because: location,
        failedForHttps(
          DioException.badResponse(
            statusCode: 301,
            requestOptions: options,
            response: Response<void>(
              requestOptions: options,
              statusCode: 301,
              headers: Headers.fromMap({
                'location': [location],
              }),
            ),
          ),
        ),
      ).isFalse();
    }
  });

  test('the queue gives up after one try, and says why', () {
    onFakeTime(() async {
      final database = AppDatabase(NativeDatabase.memory());
      var tries = 0;
      var offline = true;
      Future<AttachmentUploadQueue> open() async {
        final queue = AttachmentUploadQueue(now: clock.now);
        await queue.initialize(
          onUpload: (path, name, {cancelToken}) {
            tries++;
            if (offline) {
              throw DioException.connectionError(
                requestOptions: RequestOptions(path: path),
                reason: 'offline',
              );
            }
            return api.uploadFileBytes(name, [1]);
          },
          database: () => database,
        );
        return queue;
      }

      final queue = await open();
      // Failed for good, or put off for another try.
      Future<void> ended(String? before) => queue.queueStream.firstWhere(
        (files) => files.any(
          (file) =>
              file.lastError != null &&
              file.lastError != before &&
              file.status != QueuedAttachmentStatus.uploading,
        ),
      );
      final putOff = ended(null);
      await queue.enqueueOrJoin(
        filePath: file.path,
        fileName: 'tides.txt',
        fileSize: 10,
      );
      // Added, a file is tried without being asked for: until that try ended.
      await putOff;
      check(queue.queue.single.nextRetryAt).isNotNull();

      // Its own timer tries it again, once.
      offline = false;
      await ended(queue.queue.single.lastError);
      await Future<void>.delayed(const Duration(minutes: 30));
      check(tries).equals(2);
      void says(AttachmentUploadQueue queue) => check(queue.queue.single)
        ..has((it) => it.status, 'status').equals(QueuedAttachmentStatus.failed)
        ..has((it) => it.lastError, 'lastError').equals(kHttpsOnlyError)
        ..has((it) => it.nextRetryAt, 'nextRetryAt').isNull();
      says(queue);

      // Started again, the app still knows why, and does not try again.
      queue.dispose();
      final reopened = await open();
      await reopened.processQueue();
      says(reopened);
      check(tries).equals(2);
      reopened.dispose();
      await database.close();
    });
  });
}

Future<Object?> _upload(LibreChatApiService libreChat) => libreChat.uploadFile(
  bytes: Uint8List.fromList([1]),
  filename: 'tides.txt',
  fileId: 'file-1',
  endpoint: 'openAI',
);

Future<Object?> _failureOf(Future<Object?> Function() send) async {
  try {
    await send();
    return null;
  } catch (error) {
    return error;
  }
}
