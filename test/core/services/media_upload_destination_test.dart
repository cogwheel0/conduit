import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Model _model(
  DirectModelRegistry registry,
  String id,
  DirectModelSource source,
) => registry
    .replaceProfileModels(
      DirectConnectionProfile(
        id: id,
        name: id,
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
      ),
      [DirectRemoteModel(id: 'model', isMultimodal: true)],
      source: source,
      openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
    )
    .single;

/// No discovery prunes the test's models.
final class _IdleDirectDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

/// A file goes where the model it was attached for has it.
void main() {
  late DirectModelRegistry registry;
  late Model onDevice;
  late Model served;
  const plain = Model(id: 'server-model', name: 'Server model');

  setUp(() {
    registry = DirectModelRegistry();
    onDevice = _model(registry, 'device', DirectModelSource.device);
    served = _model(registry, 'served', DirectModelSource.openWebUi);
  });

  late AppDatabase database;
  late Directory directory;
  late List<String> uploaded;
  late Completer<void> encoding;
  late Completer<void> letEncode;
  late AttachmentUploadQueue queue;

  Future<ProviderContainer> start(Model model) async {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    directory = await Directory.systemTemp.createTemp('conduit_destination_');
    addTearDown(() => directory.delete(recursive: true));
    uploaded = [];
    encoding = Completer<void>();
    letEncode = Completer<void>();
    queue = AttachmentUploadQueue();
    await queue.initialize(
      onUpload: (_, fileName, {cancelToken}) async {
        uploaded.add(fileName);
        return 'server-$fileName';
      },
      database: () => database,
    );
    addTearDown(queue.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
        attachmentUploadQueueProvider.overrideWithValue(queue),
        attachedFilesProvider.overrideWith(AttachedFilesNotifier.new),
        directImageDataUrlEncoderProvider.overrideWithValue((_) async {
          if (!encoding.isCompleted) encoding.complete();
          await letEncode.future;
          return 'data:image/png;base64,AQID';
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(selectedModelProvider.notifier).set(model);
    return container;
  }

  File file(String name) =>
      File('${directory.path}/$name')..writeAsBytesSync([72, 105, 33]);

  Future<void> attach(ProviderContainer container, String name) {
    final picked = file(name);
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: picked, displayName: name),
    ]);
    return container
        .read(mediaUploadControllerProvider)
        .upload(filePath: picked.path, fileName: name, fileSize: 3);
  }

  Map<String, String?> ids(ProviderContainer container) => {
    for (final attached in container.read(attachedFilesProvider))
      attached.fileName: attached.fileId,
  };

  // The document waited behind a picture still being read; the model chosen
  // meanwhile took it to its server, with no press of the user's.
  for (final (name, next) in [
    ("a Direct model of the server's", () => served),
    ("a server's model", () => plain),
  ]) {
    test('a waiting file attached for a model of this device is not uploaded '
        'when $name is chosen', () async {
      final container = await start(onDevice);
      final first = attach(container, 'first.png');
      await encoding.future;
      final waiting = [
        attach(container, 'tides.txt'),
        attach(container, 'second.png'),
      ];
      await pumpEventQueue();

      container.read(selectedModelProvider.notifier).set(next());
      letEncode.complete();
      await Future.wait([first, ...waiting]);

      expect(uploaded, isEmpty);
      expect(ids(container)['tides.txt'], startsWith('direct-local:'));
      expect(ids(container)['second.png'], startsWith('data:image/'));
    });
  }

  test("a file for a Direct model of the server's is uploaded there", () async {
    final container = await start(served);
    await attach(container, 'tides.txt');
    await attach(container, 'chart.png');

    expect(ids(container), {
      'tides.txt': 'server-tides.txt',
      'chart.png': 'server-chart.png',
    });
  });

  // Without its receipt the share counted as done, and an app that ended
  // before the upload was written lost the file.
  test("a file shared for a Direct model of the server's has a receipt", () async {
    final container = await start(served);
    final shared = file('tides.txt');

    final acceptance = await container
        .read(mediaUploadControllerProvider)
        .enqueueNativeShareUpload(
          filePath: shared.path,
          fileName: 'tides.txt',
          fileSize: 3,
          identity: const NativeShareUploadIdentity(
            payloadId: 'share-1',
            itemOrdinal: 0,
          ),
          publishAttachment: LocalAttachment(
            file: shared,
            displayName: 'tides.txt',
          ),
        );

    final row = (await database.attachmentQueueDao.getAll()).single;
    expect(row.durableKey, acceptance.receiptKey);
  });
}
