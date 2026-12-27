/// A file that failed in the message box, uploaded again in its place.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart'
    show kUploadOutcomeUnknownError;
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What a converted picture has in it here.
const _jpeg = 'the JPEG';

const _server = Model(id: 'server-model', name: 'Server');

final class _Selected extends SelectedModel {
  @override
  Model? build() => _server;
}

final class _Address extends Notifier<String> {
  @override
  String build() => 'http://chat.example';

  set now(String value) => state = value;
}

final _address = NotifierProvider<_Address, String>(_Address.new);

/// Open WebUI at http, sent on to https while it [redirects], and at https.
final class _Network implements HttpClientAdapter {
  bool redirects = false;

  /// What each upload ends with, the last for all that follow.
  List<Object> uploads = [200];

  /// The addresses a file went out to.
  final files = <Uri>[];

  /// The name each went out with, and whether as the JPEG made of it.
  final pictures = <(String?, bool)>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final file = options.data is FormData;
    if (file) files.add(options.uri);
    if (redirects && options.uri.isScheme('http')) {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': ['${options.uri.replace(scheme: 'https')}'],
        },
      );
    }
    Object answer = 200;
    if (file) {
      final sent = await requestStream!.expand((bytes) => bytes).toList();
      pictures.add((
        (options.data as FormData).files.single.value.filename,
        String.fromCharCodes(sent).contains(_jpeg),
      ));
      answer = uploads.length > 1 ? uploads.removeAt(0) : uploads.single;
    }
    if (answer is! int) {
      throw DioException(
        requestOptions: options,
        type: answer as DioExceptionType,
      );
    }
    return ResponseBody.fromString(
      answer == 200 ? '{"id":"file-1"}' : '{"detail":"no"}',
      answer,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final _coordinator = Provider(
  (ref) => MediaUploadCoordinator(
    ref,
    convertImage: (path) async {
      if (!path.endsWith('.heic')) return null;
      final folder = await Directory.systemTemp.createTemp('conduit_img_');
      final converted = File('${folder.path}/converted.jpg')
        ..writeAsStringSync(_jpeg);
      return converted.path;
    },
    encodeImage: (_) async => null,
    imageSize: (_) async => null,
    cacheImage: (_, _, _, _) {},
  ),
);

void main() {
  late _Network network;
  late ProviderContainer container;
  late Directory folder;

  setUp(() async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    network = _Network();
    folder = await Directory.systemTemp.createTemp('tray_retry_');
    addTearDown(() => folder.delete(recursive: true));
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        authTokenProvider3.overrideWithValue('token'),
        activeLibreChatAccountProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(_Selected.new),
        // As an address moves: the account stays, its client and its queue are
        // made anew.
        apiServiceProvider.overrideWith((ref) {
          final api = ApiService(
            serverConfig: ServerConfig(
              id: 'home',
              name: 'Harbour',
              url: ref.watch(_address),
            ),
            workerManager: WorkerManager(),
            authToken: 'token',
          );
          api.dio.httpClientAdapter = network;
          ref.onDispose(api.dispose);
          return api;
        }),
        attachmentUploadQueueProvider.overrideWith((ref) {
          final api = ref.watch(apiServiceProvider)!;
          final queue = AttachmentUploadQueue();
          ref.onDispose(queue.dispose);
          queue
              .initialize(
                onUpload: (path, name, {cancelToken}) =>
                    api.uploadFile(path, name, cancelToken: cancelToken),
                database: () => database,
              )
              .ignore();
          return queue;
        }),
      ],
    );
    addTearDown(container.dispose);
  });

  List<FileUploadState> tray() => container.read(attachedFilesProvider);

  /// Attaches [name], and waits until its upload is over.
  Future<FileUploadState> attach(String name) async {
    final file = File('${folder.path}/$name')..writeAsStringSync('High water');
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: name),
    ]);
    await container
        .read(_coordinator)
        .upload(filePath: file.path, fileName: name)
        .then<void>((_) {}, onError: (Object _) {});
    return tray().singleWhere((entry) => entry.fileName == name);
  }

  Future<void> retry(FileUploadState file) => container
      .read(_coordinator)
      .retryTrayAttachment(file)
      .then<void>((_) {}, onError: (Object _) {});

  bool offered(FileUploadState file) => offersUploadRetry(container.read, file);

  test('a file refused for http goes once the address has moved to https, '
      'in its place', () async {
    network.redirects = true;
    final failed = await attach('tides.txt');
    check(failed.error).equals(kHttpsOnlyError);
    check(offered(failed)).isTrue();
    check(network.files).isEmpty();
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(
        file: File('${folder.path}/later.txt')..writeAsStringSync('Low water'),
        displayName: 'later.txt',
      ),
    ]);

    // Still http: the file doesn't leave again, and is still offered.
    await retry(failed);
    check(tray().first.error).equals(kHttpsOnlyError);
    check(network.files).isEmpty();

    container.read(_address.notifier).now = 'https://chat.example';
    final again = tray().first;
    check(offered(again)).isTrue();
    final running = retry(again);
    check(tray().first)
      ..has((it) => it.status, 'status').equals(FileUploadStatus.pending)
      ..has((it) => it.error, 'error').isNull();
    await running;

    check(tray().map((entry) => entry.fileName))
        .deepEquals(['tides.txt', 'later.txt']);
    check(tray().first)
      ..has((it) => it.status, 'status').equals(FileUploadStatus.completed)
      ..has((it) => it.fileId, 'fileId').equals('file-1');
    check(network.files.map((uri) => uri.scheme)).deepEquals(['https']);
  });

  test(
    'a file that may have arrived goes a second time only when asked',
    () async {
      network.uploads = [DioExceptionType.receiveTimeout, 200];
      final failed = await attach('tides.txt');
      check(failed.status).equals(FileUploadStatus.failed);
      await container.read(attachmentUploadQueueProvider)!.processQueue();
      check(network.files).length.equals(1);

      check(offered(failed)).isTrue();
      // Pressed twice, it goes once: the second press finds it uploading.
      await Future.wait([retry(failed), retry(failed)]);
      check(network.files).length.equals(2);
      check(tray().single.status).equals(FileUploadStatus.completed);
    },
  );

  test('a file that failed in a chat left since is offered there again, and '
      'its new try goes on once the chat is left', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    void open(String id) {
      container.read(draftBoxesProvider).opening(_chat(id));
      container.read(activeConversationProvider.notifier).set(_chat(id));
      tray();
    }

    network.uploads = [DioExceptionType.receiveTimeout, 200];
    open('a');
    final failed = await attach('tides.txt');
    check(failed.error).equals(kUploadOutcomeUnknownError);
    open('b');
    check(tray()).isEmpty();

    open('a');
    check(offered(tray().single)).isTrue();
    final running = retry(tray().single);
    open('b');
    await running;
    check(tray()).isEmpty();
    check(network.files).length.equals(2);

    open('a');
    check(tray().single)
      ..has((it) => it.status, 'status').equals(FileUploadStatus.completed)
      ..has((it) => it.fileId, 'fileId').equals('file-1');
  });

  for (final status in [403, 413, 415]) {
    test('a file the server refuses with $status is asked about once and has '
        'no Retry', () async {
      network.uploads = [status];
      final failed = await attach('tides.txt');
      check(failed.status).equals(FileUploadStatus.failed);
      check(offered(failed)).isFalse();
      check(failed.serverReason).equals('no');
      await retry(failed);
      check(network.files).length.equals(1);
      check(tray()).deepEquals([failed]);

      // After a restart, too.
      final row = container.read(attachmentUploadQueueProvider)!.queue.single;
      container.invalidate(attachmentUploadQueueProvider);
      final restarted = container.read(attachmentUploadQueueProvider)!;
      await restarted.ready;
      check(restarted.wasRefused(row.id)).isTrue();
      check(restarted.serverReason(row.id)).equals('no');
    });
  }

  test('a file refused for the model chosen since is offered again with its '
      'own', () async {
    network.uploads = [DioExceptionType.receiveTimeout, 200];
    final failed = await attach('tides.txt');
    void choose(Model model) =>
        container.read(selectedModelProvider.notifier).set(model);
    choose(hermesSyntheticModel());
    await retry(failed);
    final refused = tray().single;
    check(refused.refusal).isNotNull();
    check(network.files).length.equals(1);
    check(offered(refused)).isFalse();

    choose(_server);
    check(offered(refused)).isTrue();
    await retry(refused);
    check(tray().single.fileId).equals('file-1');
  });

  test('a converted picture is converted again', () async {
    network.uploads = [DioExceptionType.receiveTimeout, 200];
    final failed = await attach('gull.heic');
    check(failed)
      ..has((it) => it.fileName, 'fileName').equals('gull.heic')
      ..has((it) => it.fileSize, 'fileSize').equals('High water'.length);
    await retry(failed);
    check(network.pictures)
        .deepEquals([('gull.jpg', true), ('gull.jpg', true)]);
    check(tray().single.status).equals(FileUploadStatus.completed);
  });

  test('a file taken off meanwhile is not uploaded', () async {
    network.uploads = [DioExceptionType.receiveTimeout, 200];
    final failed = await attach('tides.txt');
    container.read(attachedFilesProvider.notifier).removeFile(failed.file.path);
    await retry(failed);
    check(tray()).isEmpty();
    check(network.files).length.equals(1);
  });
}

Conversation _chat(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);
