import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// What the app's own clients say of a file whose connection ends without an
/// answer: whether the server may have it.
void main() {
  // More than what the system holds for a connection.
  final bytes = Uint8List(8 * 1024 * 1024);

  ApiService openWebUi(String url) {
    final api = ApiService(
      serverConfig: ServerConfig(id: 'home', name: 'Harbour', url: url),
      workerManager: WorkerManager(),
      authToken: 'token',
    );
    addTearDown(api.dispose);
    return api;
  }

  final senders = <String, Future<Object?> Function(String url)>{
    'Open WebUI': (url) => openWebUi(url).uploadFileBytes('tides.bin', bytes),
    'Open WebUI, from disk,': (url) async {
      final folder = await Directory.systemTemp.createTemp('upload_outcome_');
      addTearDown(() => folder.delete(recursive: true));
      final file = await File('${folder.path}/tides.bin').writeAsBytes(bytes);
      return openWebUi(url).uploadFile(file.path, 'tides.bin');
    },
    'LibreChat': (url) {
      final client = LibreChatHttpClient(
        server: LibreChatServer(baseUrl: url),
        session: LibreChatSessionHandle(
          session: const LibreChatSession(
            accessToken: 'synthetic-old',
            user: LibreChatUser(id: 'lc-user'),
          ),
          store: InMemoryLibreChatSessionStore(),
          renew: (session) async =>
              session.copyWith(accessToken: 'synthetic-new'),
        ),
      );
      addTearDown(client.close);
      return LibreChatApiService(client).uploadFile(
        bytes: bytes,
        filename: 'tides.bin',
        fileId: 'file-1',
        endpoint: 'openAI',
      );
    },
  };

  /// A server that hangs up on a request, or with [whole] once it has got all.
  /// With [refuses] it takes the first request whole, and refuses its token.
  Future<String> hangsUp({required bool whole, bool refuses = false}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var refused = !refuses;
    server.listen((socket) {
      var tail = <int>[];
      final refusing = !refused;
      refused = true;
      socket.listen((data) {
        // A form ends so; the file is all zeros.
        tail = [...tail, ...data.skip(max(0, data.length - 4))];
        tail = tail.sublist(max(0, tail.length - 4));
        final end = String.fromCharCodes(tail) == '--\r\n';
        if (refusing) {
          if (!end) return;
          socket.write(
            'HTTP/1.1 401 Unauthorized\r\nconnection: close\r\n'
            'content-type: application/json\r\ncontent-length: 2\r\n\r\n{}',
          );
          socket.flush().then((_) => socket.close()).ignore();
        } else if (end || !whole) {
          socket.destroy();
        }
      }, onError: (Object _) {});
    });
    return 'http://127.0.0.1:${server.port}';
  }

  for (final (whole, kind) in [
    (false, UploadFailureKind.retryable),
    (true, UploadFailureKind.indeterminate),
  ]) {
    test(
      'a file sent again with a renewed token counts anew: '
      'hung up on ${whole ? 'after' : 'under way'}, it is ${kind.name}',
      () async {
        Object? failure;
        try {
          await senders['LibreChat']!(
            await hangsUp(whole: whole, refuses: true),
          );
        } catch (error) {
          failure = error;
        }
        check(classifyUploadFailure(failure!)).equals(kind);
      },
    );
  }

  for (final MapEntry(key: server, value: send) in senders.entries) {
    Future<UploadFailureKind> endOf(String url) async {
      try {
        await send(url);
      } catch (error) {
        return classifyUploadFailure(error);
      }
      throw StateError('It was answered.');
    }

    test('$server may have a file it got before it hung up', () async {
      check(await endOf(await hangsUp(whole: true)))
          .equals(UploadFailureKind.indeterminate);
    });

    // It goes again by itself: a phone changes networks under way.
    test('$server has no file it hung up on while that went out', () async {
      check(await endOf(await hangsUp(whole: false)))
          .equals(UploadFailureKind.retryable);
    });

    test('$server has nothing of a file when nobody answers there', () async {
      final gone = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final url = 'http://127.0.0.1:${gone.port}';
      await gone.close();
      check(await endOf(url)).equals(UploadFailureKind.offline);
    });
  }

  test('the queue sends a file that was cut off again by itself, as one of '
      'its tries', () async {
    final url = await hangsUp(whole: false);
    final folder = await Directory.systemTemp.createTemp('upload_outcome_');
    addTearDown(() => folder.delete(recursive: true));
    final file = await File('${folder.path}/tides.bin').writeAsBytes(bytes);
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final api = openWebUi(url);
    final queue = AttachmentUploadQueue();
    addTearDown(queue.dispose);
    await queue.initialize(
      onUpload: (path, name, {cancelToken}) =>
          api.uploadFile(path, name, cancelToken: cancelToken),
      database: () => database,
    );
    final putOff = queue.queueStream.firstWhere(
      (files) => files.any((file) => file.lastError != null),
    );
    await queue.enqueueOrJoin(
      filePath: file.path,
      fileName: 'tides.bin',
      fileSize: bytes.length,
    );
    await putOff;
    check(queue.queue.single)
      ..has((it) => it.status, 'status').equals(QueuedAttachmentStatus.pending)
      ..has((it) => it.retryCount, 'retryCount').equals(1)
      ..has((it) => it.nextRetryAt, 'nextRetryAt').isNotNull();
  });
}
