/// The files of a new temporary chat the account may not have: its message is
/// refused, so they go nowhere.
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show prefilledInputTextProvider;
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _servers = Model(id: 'server-model', name: 'Server model');

final class _Selected extends SelectedModel {
  @override
  Model? build() => _servers;

  void pick(Model? model) => state = model;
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

void main() {
  late ProviderContainer container;
  late DirectModelRegistry registry;
  late Directory directory;
  late List<String> uploaded;

  /// A box with the server's model and the switch on, as it stays when it was
  /// turned on with a model of this device.
  Future<void> open() async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    directory = await Directory.systemTemp.createTemp('refused_temporary_');
    addTearDown(() => directory.delete(recursive: true));
    uploaded = [];
    final queue = AttachmentUploadQueue();
    await queue.initialize(
      onUpload: (_, fileName, {cancelToken}) async {
        uploaded.add(fileName);
        return 'server-$fileName';
      },
      database: () => database,
    );
    addTearDown(queue.dispose);
    registry = DirectModelRegistry();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        directModelRegistryProvider.overrideWithValue(registry),
        selectedModelProvider.overrideWith(_Selected.new),
        temporaryChatAllowedProvider.overrideWithValue(false),
        attachmentUploadQueueProvider.overrideWithValue(queue),
      ],
    );
    addTearDown(container.dispose);
    // As the page does.
    container.listen(temporaryChatEnabledProvider, (_, _) {});
    container.read(temporaryChatEnabledProvider.notifier).set(true);
  }

  LocalAttachment picked() => LocalAttachment(
    file: File('${directory.path}/tides.txt')..writeAsStringSync('Hi!'),
    displayName: 'tides.txt',
  );

  List<FileUploadState> tray() => container.read(attachedFilesProvider);
  void pick(Model? model) =>
      (container.read(selectedModelProvider.notifier) as _Selected).pick(model);
  Future<void> add({bool pasted = false}) {
    final file = picked();
    container.read(attachedFilesProvider.notifier).addFiles([file]);
    final uploads = container.read(_coordinator);
    return (pasted ? uploads.enqueueUpload : uploads.upload)(
      filePath: file.file.path,
      fileName: file.displayName,
      fileSize: 3,
    );
  }

  void saysWhy(FileUploadState file) => check(file)
    ..has((f) => f.status, 'status').equals(FileUploadStatus.failed)
    ..has((f) => f.error, 'error').equals(kTemporaryChatNotAllowedMessage);

  Future<void> isRefused(Future<void> upload) async {
    await check(upload).throws<AttachmentRouteRefusedException>(
      (it) => it
          .has((e) => e.refusal, 'refusal')
          .equals(ChatSendRefusal.temporaryChatNotAllowed),
    );
    check(uploaded).isEmpty();
  }

  for (final pasted in [false, true]) {
    test('go nowhere, and up when added again with the switch off '
        '(pasted: $pasted)', () async {
      await open();
      await isRefused(add(pasted: pasted));
      saysWhy(tray().single);

      container.read(temporaryChatEnabledProvider.notifier).set(false);
      await container
          .read(_coordinator)
          .removeAttachment(tray().single.file.path);
      await add();
      check(uploaded).deepEquals(['tides.txt']);
      check(tray().single.fileId).equals('server-tides.txt');
    });
  }

  test('stay on this device for a model of its own', () async {
    await open();
    pick(
      registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'shed',
          name: 'Shed',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'https://shed.example',
        ),
        [DirectRemoteModel(id: 'reed')],
      ).single,
    );
    await add();
    check(uploaded).isEmpty();
    check(tray().single.fileId).isNotNull().startsWith('direct-local:');
  });

  test('go nowhere while no model is chosen', () async {
    await open();
    pick(null);
    await isRefused(add());
  });

  // An intent hands its picture over before it is in the box.
  test('are refused with why before they are in the box', () async {
    await open();
    final file = picked();
    await isRefused(
      container
          .read(_coordinator)
          .enqueueUpload(
            filePath: file.file.path,
            fileName: file.displayName,
            fileSize: 3,
            publishAttachment: file,
          ),
    );
    check(tray()).isEmpty();
  });

  test('are left out of a share, which names them and is over', () async {
    await open();
    container.read(isManualModelSelectionProvider.notifier).set(true);
    container
        .read(sharedAttachmentImportStatusProvider.notifier)
        .set(
          const SharedAttachmentImportStatus(
            id: 'share-1',
            expectedFileCount: 2,
            isInProgress: false,
            preparedComposer: true,
          ),
        );
    final sources = [
      for (final name in ['tides.txt', 'reeds.txt'])
        (File('${directory.path}/$name')..writeAsStringSync('Hi!')).path,
    ];
    final named = <List<String>>[];
    final result = await container
        .read(shareImportProvider)
        .process(
          IncomingShare(
            id: 'share-1',
            text: 'Which first?',
            filePaths: sources,
          ),
          attachmentsAvailable: () => true,
          nativeStagingRootResolver: () async => null,
          incomingFileStager: (path) async =>
              (file: await File(path).copy('$path.staged'), copied: true),
          stagedFileRollback: (path) async {
            await File(path).delete();
            return ShareStagingFileCleanupResult.removed;
          },
          uploads: () => container.read(_coordinator),
          onTemporaryChatNotAllowed: named.add,
        );
    check(result).equals(SharedPayloadProcessResult.processed);
    check(named).deepEquals([
      ['tides.txt', 'reeds.txt'],
    ]);
    check(tray()).isEmpty();
    // Its own copies are gone; those shared are not its to delete.
    check(
      directory.listSync().map((f) => f.path).toList()..sort(),
    ).deepEquals([...sources]..sort());
    check(container.read(prefilledInputTextProvider)).equals('Which first?');
    check(uploaded).isEmpty();
  });
}
