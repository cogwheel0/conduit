/// A file queued with its message goes where it was attached for, or nowhere,
/// however the model is changed before Retry.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Every backend a file can be attached for.
enum _For { openWebUi, libreChat, direct, apple, hermes }

final class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

final class _Account extends Notifier<String?> {
  @override
  String? build() => 'first';

  set now(String? value) => state = value;
}

/// The account in use, on whichever server.
final _account = NotifierProvider<_Account, String?>(_Account.new);

final class _MemoryStore implements LibreChatSessionStore {
  @override
  Future<LibreChatSession?> read() async => null;

  @override
  Future<void> write(LibreChatSession value) async {}

  @override
  Future<void> clear() async {}
}

final _coordinator = Provider(
  (ref) => MediaUploadCoordinator(
    ref,
    convertImage: (_) async => null,
    encodeImage: (_) async => null,
    imageSize: (_) async => null,
    cacheImage: (_, _, _, _) {},
  ),
);

final class _Rig {
  _Rig(this.container, this.models, this.file, this.sent);

  final ProviderContainer container;
  final Map<_For, Model> models;
  final File file;

  /// The backends whose server was given the file, in order.
  final List<_For> sent;

  static Future<_Rig> open() async {
    final sent = <_For>[];
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final uploads = AttachmentUploadQueue();
    await uploads.initialize(
      onUpload: (_, _, {cancelToken}) async {
        sent.add(_For.openWebUi);
        return 'openwebui-file';
      },
      database: () => database,
    );
    addTearDown(uploads.dispose);

    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final fake = FakeLibreChatServer()..addUser();
    for (final route in ['/api/files/images', '/api/files']) {
      fake.on('POST', route, (_, _) {
        sent.add(_For.libreChat);
        return FakeLibreChatResponse.json({
          'file_id': 'librechat-file',
          'filepath': '/images/tides.png',
          'filename': 'tides.png',
          'type': 'image/png',
        });
      });
    }
    final auth = LibreChatAuthService(server, adapter: fake);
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
      adapter: fake,
    );
    addTearDown(client.close);

    final registry = DirectModelRegistry();
    Model direct(DirectConnectionProfile profile) => registry
        .replaceProfileModels(profile, [DirectRemoteModel(id: 'tides')])
        .single;
    final models = {
      _For.openWebUi: const Model(id: 'server-model', name: 'Server'),
      _For.libreChat: libreChatCatalog(
        startupConfig: const <String, dynamic>{},
        endpoints: const <String, dynamic>{
          'Ollama': {'order': 1, 'type': 'custom'},
        },
        models: const {
          'Ollama': ['llama3.2'],
        },
      ).single,
      _For.direct: direct(
        DirectConnectionProfile(
          id: 'harbour',
          name: 'Harbour',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://localhost:11434',
        ),
      ),
      _For.apple: direct(
        DirectConnectionProfile(
          id: kApplePccProfileId,
          name: 'Apple',
          adapterKey: kApplePccAdapterKey,
          baseUrl: kApplePccBaseUrl,
        ),
      ),
      _For.hermes: hermesSyntheticModel(),
    };

    final directory = await Directory.systemTemp.createTemp('queued_retry_');
    addTearDown(() => directory.delete(recursive: true));
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        authTokenProvider3.overrideWith((ref) => ref.watch(_account)),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => switch (ref.watch(_account)) {
            final id? => LibreChatAccount(id: id, server: server, userId: id),
            null => null,
          },
        ),
        selectedModelProvider.overrideWith(_Selected.new),
        directModelRegistryProvider.overrideWithValue(registry),
        libreChatApiServiceProvider.overrideWithValue(
          LibreChatApiService(client),
        ),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(),
        ),
        attachmentUploadQueueProvider.overrideWithValue(uploads),
      ],
    );
    addTearDown(container.dispose);
    return _Rig(container, models, File('${directory.path}/tides.png'), sent);
  }

  void choose(_For to) =>
      container.read(selectedModelProvider.notifier).set(models[to]!);

  void use(String? account) => container.read(_account.notifier).now = account;

  /// Attaches a picture that can't be taken, as it is gone or its model reads
  /// none, and queues it.
  Future<void> attachFailing() async {
    final tray = container.read(attachedFilesProvider.notifier);
    file.writeAsStringSync('');
    tray.addFiles([LocalAttachment(file: file, displayName: 'tides.png')]);
    file.deleteSync();
    await container
        .read(_coordinator)
        .upload(filePath: file.path, fileName: 'tides.png')
        .then<void>((_) {}, onError: (Object _) {});
    final held = container.read(attachedFilesProvider).single;
    check(held.status).equals(FileUploadStatus.failed);
    container.read(queuedDraftAttachmentsProvider.notifier).adopt([
      QueuedDraftAttachment(id: 'file', queueId: 'queue', upload: held),
    ]);
    tray.releaseIdentical([held]);
    file.writeAsBytesSync([1, 2, 3]);
  }

  /// Attaches the file for [to] and queues it as [id] while its upload runs,
  /// which it answers with.
  Future<void> attachRunning(_For to, String id) {
    choose(to);
    final tray = container.read(attachedFilesProvider.notifier)
      ..addFiles([LocalAttachment(file: file, displayName: 'tides.txt')]);
    final upload = container
        .read(_coordinator)
        .upload(filePath: file.path, fileName: 'tides.txt')
        .then<void>((_) {}, onError: (Object _) {});
    final held = container.read(attachedFilesProvider).single;
    container.read(queuedDraftAttachmentsProvider.notifier).adopt([
      QueuedDraftAttachment(id: id, queueId: 'queue', upload: held),
    ]);
    tray.releaseIdentical([held]);
    return upload;
  }

  QueuedDraftAttachment get queued =>
      container.read(queuedDraftAttachmentsProvider).single;

  QueuedDraftAttachment entry(String id) => container
      .read(queuedDraftAttachmentsProvider)
      .singleWhere((entry) => entry.id == id);

  Future<void> retry([String id = 'file']) => container
      .read(_coordinator)
      .retryQueuedAttachment(queueId: 'queue', id: id)
      .then<void>((_) {}, onError: (Object _) {});
}

void main() {
  const uploaded = {_For.openWebUi, _For.libreChat};

  for (final attached in _For.values) {
    test('a file attached for ${attached.name} is never sent to another place '
        'by Retry', () async {
      for (final chosen in _For.values) {
        if (chosen == attached) continue;
        final rig = await _Rig.open();
        rig.choose(attached);
        await rig.attachFailing();
        check(rig.queued.retriesUpload).equals(uploaded.contains(attached));

        rig.choose(chosen);
        await rig.retry();

        final file = rig.queued.upload;
        check(because: 'then ${chosen.name}', rig.sent).isEmpty();
        check(file.status).equals(FileUploadStatus.failed);
        check(file.fileId).isNull();
        if (!uploaded.contains(attached)) continue;
        // It says why, and goes once its model is chosen again.
        check(file.refusal).equals(
          const FileRefusal(
            FileRefusalReason.attachedForAnotherModel,
            name: 'tides.png',
          ),
        );
        rig.choose(attached);
        await rig.retry();
        check(rig.sent).deepEquals([attached]);
        check(rig.queued.upload.status).equals(FileUploadStatus.completed);
      }
    });
  }

  for (final place in uploaded) {
    test('a file attached under one account is not sent to the next '
        '(${place.name})', () async {
      final rig = await _Rig.open();
      rig.choose(place);
      await rig.attachFailing();
      rig.use('second');
      await rig.retry();
      check(rig.sent).isEmpty();
      check(rig.queued.upload.refusal?.reason)
          .equals(FileRefusalReason.attachedForAnotherModel);
    });

    test('a file attached before its account was known goes to the one its '
        'message is tried again under, and no other (${place.name})', () async {
      final rig = await _Rig.open();
      rig.choose(place);
      rig.use(null);
      await rig.attachFailing();
      rig.use('first');
      rig.file.deleteSync();
      await rig.retry();
      check(rig.queued.upload.refusal).isNull();

      rig.file.writeAsBytesSync([1, 2, 3]);
      rig.use('second');
      await rig.retry();
      check(rig.sent).isEmpty();
      rig.use('first');
      await rig.retry();
      check(rig.sent).deepEquals([place]);
    });
  }

  // Both messages hold the same file. The second waits for the first one's
  // upload, whose news is not its own.
  for (final (first, second) in [
    (_For.openWebUi, _For.direct),
    (_For.direct, _For.openWebUi),
  ]) {
    for (final fails in [false, true]) {
      test('a file attached for ${second.name} while it goes to ${first.name}, '
          'which ${fails ? 'fails' : 'works'}, keeps its own place', () async {
        final rig = await _Rig.open();
        rig.file.writeAsStringSync('High water at six.');
        final uploads = [rig.attachRunning(first, 'first')];
        uploads.add(rig.attachRunning(second, 'second'));
        if (fails) rig.file.deleteSync();
        rig.choose(_For.openWebUi);
        await rig.retry('second');
        await uploads.wait;
        await pumpEventQueue();
        if (fails) rig.file.writeAsStringSync('High water at six.');

        final sent = [
          if (first == _For.openWebUi && !fails) _For.openWebUi,
        ];
        check(rig.sent).deepEquals(sent);
        final waited = rig.entry('second');
        check(waited.upload.status).equals(FileUploadStatus.failed);
        check(waited.upload.fileId).isNull();
        check(waited.retriesUpload).equals(uploaded.contains(second));

        await rig.retry('second');
        check(rig.sent).deepEquals([
          ...sent,
          if (second == _For.openWebUi) _For.openWebUi,
        ]);
      });
    }
  }

  test('two files of the tray at one path keep their own places', () {
    final rig = ProviderContainer(
      overrides: [
        attachedFilesProvider.overrideWith(
          () => AttachedFilesNotifier(followsChats: false),
        ),
      ],
    );
    addTearDown(rig.dispose);
    FileUploadState at(AttachmentDestination to, FileUploadStatus status) =>
        FileUploadState(
          file: File('/synthetic/tides.txt'),
          fileName: 'tides.txt',
          fileSize: 1,
          progress: 0,
          status: status,
          attachedFor: AttachedFor(to),
        );
    final tray = rig.read(attachedFilesProvider.notifier);
    final server = at(
      AttachmentDestination.openWebUi,
      FileUploadStatus.uploading,
    );
    final device = at(AttachmentDestination.device, FileUploadStatus.pending);
    tray.state = [server, device];
    final failed = at(AttachmentDestination.openWebUi, FileUploadStatus.failed);
    tray.updateFileState(server.file.path, failed, of: server);
    check(rig.read(attachedFilesProvider)).deepEquals([failed, device]);
  });
}
