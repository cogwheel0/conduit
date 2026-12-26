import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A server saved with http that sends each request on to https, while it
/// [redirects].
final class _Server implements HttpClientAdapter {
  bool redirects = true;

  /// Where it sends a request instead of on to the same address at https.
  String? signIn;

  /// How often a file's bytes went out, and to which addresses.
  final files = <Uri>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.data case FormData(files: [_, ...])) {
      await requestStream?.drain<void>();
      files.add(options.uri);
    }
    final sentOn = redirects && options.uri.isScheme('http');
    return ResponseBody.fromString(
      sentOn ? '' : '{"id":"file-1","text":"high water"}',
      sentOn ? 301 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (sentOn)
          'location': [signIn ?? '${options.uri.replace(scheme: 'https')}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Files for a server that takes them at its https address only.
void main() {
  late _Server server;
  late ApiService api;
  late File file;

  setUp(() async {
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

  test('the queue gives up after one try, and says why', () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    var tries = 0;
    var offline = true;
    var now = DateTime(2026);
    Future<AttachmentUploadQueue> open() async {
      final queue = AttachmentUploadQueue(now: () => now);
      addTearDown(queue.dispose);
      await queue.initialize(
        onUpload: (path, name, {cancelToken}) {
          tries++;
          if (offline) {
            throw DioException.connectionError(
              requestOptions: RequestOptions(path: path),
              reason: 'offline',
            );
          }
          return api.uploadFile(path, name, cancelToken: cancelToken);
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

    offline = false;
    final gaveUp = ended(queue.queue.single.lastError);
    now = now.add(const Duration(hours: 1));
    await queue.processQueue();
    await gaveUp;
    now = now.add(const Duration(hours: 1));
    await queue.processQueue();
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
