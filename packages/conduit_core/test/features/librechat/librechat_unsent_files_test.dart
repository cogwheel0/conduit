import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_handoff_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_unsent_files.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = LibreChatServer(baseUrl: 'https://chat.example.com');
final _model = libreChatCatalog(
  startupConfig: const <String, dynamic>{},
  endpoints: const <String, dynamic>{
    'Ollama': {'order': 1, 'type': 'custom'},
  },
  models: const {
    'Ollama': ['llama3.2'],
  },
).single;

final class _MemoryStore implements LibreChatSessionStore {
  LibreChatSession? session;

  @override
  Future<LibreChatSession?> read() async => session;

  @override
  Future<void> write(LibreChatSession value) async => session = value;

  @override
  Future<void> clear() async => session = null;
}

/// Takes in what is sent, as a real connection does, before [server] answers.
final class _Adapter implements HttpClientAdapter {
  _Adapter(this.server);

  final FakeLibreChatServer server;

  /// Whether an upload gets no answer.
  bool unanswered = false;

  /// Whether http is sent on to https.
  bool sendsOn = false;

  /// How many files left for the server.
  int files = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await requestStream?.drain<void>();
    if (options.data is FormData) files++;
    if (sendsOn) {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': ['${options.uri.replace(scheme: 'https')}'],
        },
      );
    }
    if (unanswered && options.data is FormData) {
      throw DioException.receiveTimeout(
        timeout: Duration.zero,
        requestOptions: options,
      );
    }
    return server.fetch(options, null, cancelFuture);
  }

  @override
  void close({bool force = false}) {}
}

final _account = LibreChatAccount.forUser(
  _server,
  const LibreChatUser(id: 'u1'),
);
final _other = LibreChatAccount.forUser(_server, const LibreChatUser(id: 'u2'));

final _accountProvider = NotifierProvider<_Account, LibreChatAccount?>(
  _Account.new,
);

final class _Account extends Notifier<LibreChatAccount?> {
  @override
  LibreChatAccount? build() => _account;

  void set(LibreChatAccount? account) => state = account;
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => _model;
}

/// Whether the account's session is loaded.
final _sessionProvider = NotifierProvider<_Session, bool>(_Session.new);

final class _Session extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool loaded) => state = loaded;
}

final _uploads = Provider(
  (ref) => MediaUploadCoordinator(
    ref,
    convertImage: (_) async => null,
    encodeImage: (_) async => null,
    imageSize: (_) async => null,
    cacheImage: (_, _, _, _) {},
  ),
);

/// A message box with one file for a LibreChat model, and its server.
final class _Bench {
  _Bench(this.container, this.server, this.adapter, this.file);

  final ProviderContainer container;
  final _Adapter adapter;
  final FakeLibreChatServer server;
  final File file;

  /// The files each delete that reached the server named.
  final deletes = <List<Object?>>[];

  /// How many deletes the server fails first.
  int failing = 0;

  /// While set, an upload is answered once it completes.
  Completer<void>? held;

  /// Completes once the server has all of an upload.
  Completer<void> arrived = Completer<void>();

  MediaUploadCoordinator get media => container.read(_uploads);
  LibreChatUploadedFiles get records =>
      container.read(libreChatUploadedFilesProvider.notifier);
  AttachedFilesNotifier get tray =>
      container.read(attachedFilesProvider.notifier);

  Future<void> attach() async {
    tray.addFiles([
      LocalAttachment(file: file, displayName: 'Packing list.txt'),
    ]);
    await media.upload(filePath: file.path, fileName: 'Packing list.txt');
  }

  static Conversation chat(String id) => withChatStorageProvenance(
    Conversation(
      id: id,
      title: 'Synthetic',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
    ChatStorageKind.libreChat,
  );

  void open(String id) {
    final chat = _Bench.chat(id);
    container.read(draftBoxesProvider).opening(chat);
    container.read(activeConversationProvider.notifier).set(chat);
    container.read(attachedFilesProvider);
  }

  Future<void> settle() => pumpEventQueue();
}

Future<_Bench> _bench([LibreChatServer server = _server]) async {
  final fake = FakeLibreChatServer()..addUser();
  final adapter = _Adapter(fake);
  final auth = LibreChatAuthService(server, adapter: adapter);
  addTearDown(auth.close);
  final signedIn = await auth.signIn(
    email: 'dev@example.com',
    password: 'devpassword',
  ) as LibreChatSignedIn;
  final handle = LibreChatSessionHandle(
    session: signedIn.session,
    store: _MemoryStore(),
    renew: auth.renew,
  );
  addTearDown(handle.dispose);
  final client = LibreChatHttpClient(
    server: server,
    session: handle,
    adapter: adapter,
  );
  addTearDown(client.close);
  final directory = await Directory.systemTemp.createTemp('conduit_unsent_');
  addTearDown(() => directory.delete(recursive: true));
  final file = File('${directory.path}/list.txt');
  await file.writeAsString('Kite, string');
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(null),
      appDatabaseProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      selectedModelProvider.overrideWith(_Selected.new),
      libreChatApiServiceProvider.overrideWith(
        (ref) =>
            ref.watch(_sessionProvider) ? LibreChatApiService(client) : null,
      ),
      activeLibreChatAccountProvider.overrideWith(
        (ref) => ref.watch(_accountProvider),
      ),
    ],
  );
  addTearDown(container.dispose);
  container.listen(libreChatUploadedFilesProvider, (_, _) {});
  final bench = _Bench(container, fake, adapter, file);
  var uploads = 0;
  fake
    ..on('POST', '/api/files', (request, match) async {
      final id = 'srv-${++uploads}';
      if (!bench.arrived.isCompleted) bench.arrived.complete();
      await bench.held?.future;
      return FakeLibreChatResponse.json({
        'file_id': id,
        'filepath': '/uploads/user1/$id.txt',
        'filename': 'Packing list.txt',
        'source': 'local',
        'type': 'text/plain',
      });
    })
    ..on('DELETE', '/api/files', (request, match) {
      bench.deletes.add([
        for (final file in (request.data as Map)['files'] as List)
          ((file as Map)['file_id'], file['filepath']),
      ]);
      return bench.failing-- > 0
          ? FakeLibreChatResponse.json({'message': 'busy'}, statusCode: 500)
          : FakeLibreChatResponse.json({'message': 'Files deleted'});
    });
  return bench;
}

const _first = ('srv-1', '/uploads/user1/srv-1.txt');

/// A file that is on a LibreChat server for a message, and leaves it.
void main() {
  test('one that may be there says so, and goes again only when asked', () async {
    final bench = await _bench();
    bench.adapter.unanswered = true;
    await check(bench.attach()).throws<LibreChatApiException>();
    final failed = bench.container.read(attachedFilesProvider).single;
    check(uploadOutcomeUnknown(failed.error)).isTrue();
    check(failed.retriesUpload).isTrue();
    bench.adapter.unanswered = false;
    await bench.media.retryTrayAttachment(failed);
    check(bench.container.read(attachedFilesProvider).single.fileId)
        .equals('srv-1');
  });

  test('one refused for the http address of the server says so, and does not '
      'leave while that is so', () async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    final bench = await _bench(
      const LibreChatServer(baseUrl: 'http://chat.example.com'),
    );
    FileUploadState file() =>
        bench.container.read(attachedFilesProvider).single;
    bench.adapter.sendsOn = true;
    await check(bench.attach()).throws<LibreChatApiException>();
    for (var press = 0; press < 2; press++) {
      check(file().error).equals(kHttpsOnlyError);
      check(file().retriesUpload).isTrue();
      check(bench.adapter.files).equals(0);
      await bench.media
          .retryTrayAttachment(file())
          .then<void>((_) {}, onError: (Object _) {});
    }

    bench.adapter.sendsOn = false;
    await bench.media.retryTrayAttachment(file());
    check(bench.adapter.files).equals(1);
    check(file().fileId).equals('srv-1');
  });

  test('taken out before sending, it is deleted there, by what the server '
      'called it', () async {
    final bench = await _bench();
    await bench.attach();
    await bench.media.removeAttachment(bench.file.path);
    await bench.settle();
    expect(bench.deletes, [
      [_first],
    ]);
    expect(bench.records.has('srv-1'), isFalse);
  });

  test('taken out once the server has all of it, it is deleted when the '
      'server has answered, and the next file does not wait', () async {
    final bench = await _bench();
    final held = bench.held = Completer<void>();
    final upload = bench.attach().catchError((Object _) {});
    await bench.arrived.future;
    await bench.media.removeAttachment(bench.file.path);
    await upload;
    expect(bench.deletes, isEmpty);

    held.complete();
    await bench.settle();
    expect(bench.deletes, [
      [_first],
    ]);
  });

  test('taken out while its answer is still to come, it is deleted also when '
      'another file was attached from the same path meanwhile', () async {
    final bench = await _bench();
    final held = bench.held = Completer<void>();
    final upload = bench.attach().catchError((Object _) {});
    await bench.arrived.future;
    await bench.media.removeAttachment(bench.file.path);
    await upload;
    bench.held = null;
    await bench.attach();

    held.complete();
    await bench.settle();
    expect(bench.deletes, [
      [_first],
    ]);
    expect(bench.container.read(attachedFilesProvider).single.fileId, 'srv-2');
  });

  // The tray is emptied, or left behind, while the message lives on.
  for (final (what, leave) in <(String, FutureOr<void> Function(_Bench bench))>[
    ('a new chat is opened', (b) => startNewChat(b.container)),
    (
      'a handoff opens a chat',
      (b) => openChatHandoff(b.container, _model, 'Which gate?'),
    ),
    (
      'another chat is opened',
      (b) => b.open('other'),
    ),
    (
      'the account changes',
      (b) => b.media.retireAttachmentOwnership(
        b.media.captureAttachmentOwnership(),
      ),
    ),
    (
      'its message waits in the queue, is taken out, and comes back',
      (b) {
        final file = b.container.read(attachedFilesProvider).single;
        final queue = b.container.read(queuedDraftAttachmentsProvider.notifier);
        final held = QueuedDraftAttachment(
          id: 'q1',
          queueId: 'queue',
          upload: file,
        );
        queue.adopt([held]);
        b.tray.releaseIdentical([file]);
        queue.removeUpload(file);
        queue.adopt([held]);
      },
    ),
    (
      'a send takes it',
      (b) {
        final sent = b.media.captureSentAttachments();
        b.records.recordsFor(['srv-1']);
        return b.media.retireAttachmentOwnership(sent);
      },
    ),
  ]) {
    test('it stays there when $what', () async {
      final bench = await _bench();
      await bench.attach();
      await leave(bench);
      await bench.settle();
      expect(bench.deletes, isEmpty);
    });
  }

  for (final deleted in [false, true]) {
    test('left with its chat it stays there, and goes once '
        '${deleted ? 'that chat is deleted' : 'it is taken out back in it'}',
        () async {
      final bench = await _bench();
      bench.open('packing');
      await bench.attach();
      bench.open('other');
      await bench.settle();
      expect(bench.container.read(attachedFilesProvider), isEmpty);
      expect(bench.deletes, isEmpty);

      if (deleted) {
        bench.container.read(draftBoxesProvider).forget(conversationScopedId(_Bench.chat('packing')));
      } else {
        bench.open('packing');
        await bench.media.removeAttachment(bench.file.path);
      }
      await bench.settle();
      expect(bench.deletes, [
        [_first],
      ]);
    });
  }

  test('the same file in two chats: only the copy of the one it is taken out '
      'of is deleted', () async {
    final bench = await _bench();
    bench.open('packing');
    await bench.attach();
    bench.open('other');
    await bench.attach();
    await bench.media.removeAttachment(bench.file.path);
    await bench.settle();
    expect(bench.deletes, [
      [('srv-2', '/uploads/user1/srv-2.txt')],
    ]);

    // Its file is still there to be sent, or tried again.
    expect(await bench.file.exists(), isTrue);
    bench.open('packing');
    expect(bench.container.read(attachedFilesProvider).single.fileId, 'srv-1');
  });

  test('the same file in two chats: taken out of one while its upload runs, '
      'that upload is given up', () async {
    final bench = await _bench();
    bench.open('packing');
    await bench.attach();
    bench.open('other');
    final held = bench.held = Completer<void>();
    bench.arrived = Completer<void>();
    final upload = bench.attach().catchError((Object _) {});
    await bench.arrived.future;
    await bench.media.removeAttachment(bench.file.path);
    await upload;
    held.complete();
    await bench.settle();
    expect(bench.deletes, [
      [('srv-2', '/uploads/user1/srv-2.txt')],
    ]);
    expect(await bench.file.exists(), isTrue);
  });

  test('it stays there when a send may have used it: taken out while the send '
      'runs, or after one whose end nobody heard', () async {
    final bench = await _bench();
    await bench.attach();
    final sent = bench.media.captureSentAttachments();
    await bench.media.removeAttachment(bench.file.path);
    await bench.media.releaseSentAttachments(sent);
    await bench.settle();
    expect(bench.deletes, isEmpty);

    await bench.attach();
    bench.records.recordsFor(['srv-2']);
    await bench.media.removeAttachment(bench.file.path);
    await bench.settle();
    expect(bench.deletes, isEmpty);
  });

  test('it stays there while a queued message has it, too', () async {
    final bench = await _bench();
    await bench.attach();
    bench.container.read(queuedDraftAttachmentsProvider.notifier).adopt([
      QueuedDraftAttachment(
        id: 'q1',
        queueId: 'queue',
        upload: bench.container.read(attachedFilesProvider).single,
      ),
    ]);
    await bench.media.removeAttachment(bench.file.path);
    await bench.settle();
    expect(bench.deletes, isEmpty);
  });

  test('one that was picked from the server is never deleted', () async {
    final bench = await _bench();
    bench.records.record({
      'file_id': 'picked',
      'filepath': '/uploads/user1/picked.txt',
    });
    bench.tray.addRemoteFile(
      FileInfo(
        id: 'picked',
        filename: 'Tides.txt',
        originalFilename: 'Tides.txt',
        size: 12,
        mimeType: 'text/plain',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    final picked = bench.container.read(attachedFilesProvider).single;
    await bench.media.removeAttachment(picked.file.path);
    await bench.container.read(libreChatUnsentFilesProvider).delete('picked');
    await bench.settle();
    expect(bench.deletes, isEmpty);
  });

  test('one that was attached again from the server stays there', () async {
    final bench = await _bench();
    await bench.attach();
    bench.records.record({
      'file_id': 'srv-1',
      'filepath': '/uploads/user1/srv-1.txt',
    });
    await bench.media.removeAttachment(bench.file.path);
    await bench.settle();
    expect(bench.deletes, isEmpty);
  });

  test('a delete that fails is tried again, a few times', () async {
    final bench = await _bench();
    await bench.attach();
    bench.failing = 5;
    fakeAsync((time) {
      bench.container.read(libreChatUnsentFilesProvider).delete('srv-1');
      time.elapse(const Duration(seconds: 1));
      expect(bench.deletes, hasLength(1));
      time.elapse(const Duration(minutes: 5));
    });
    expect(bench.deletes, [
      for (var i = 0; i < 3; i++) [_first],
    ]);
  });

  test('a session that is being loaded is waited for as a failed delete '
      'is', () async {
    final bench = await _bench();
    await bench.attach();
    final session = bench.container.read(_sessionProvider.notifier);
    fakeAsync((time) {
      session.set(false);
      bench.container.read(libreChatUnsentFilesProvider).delete('srv-1');
      time.elapse(const Duration(seconds: 1));
      session.set(true);
      time.elapse(const Duration(minutes: 5));
    });
    expect(bench.deletes, [
      [_first],
    ]);
  });

  test('another account in use never deletes it', () async {
    final bench = await _bench();
    await bench.attach();
    bench.failing = 1;
    fakeAsync((time) {
      bench.container.read(libreChatUnsentFilesProvider).delete('srv-1');
      time.elapse(const Duration(seconds: 1));
      expect(bench.deletes, hasLength(1));
      bench.container.read(_accountProvider.notifier).set(_other);
      time.elapse(const Duration(minutes: 5));
    });
    expect(bench.deletes, hasLength(1));
  });
}
