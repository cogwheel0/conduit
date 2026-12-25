/// The files of a new temporary chat the account may not have: its message is
/// refused, so they go nowhere until the user tries them again.
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _servers = Model(id: 'server-model', name: 'Server model');

final class _Selected extends SelectedModel {
  @override
  Model? build() => _servers;

  void pick(Model? model) => state = model;
}

final _mayHaveThem = NotifierProvider<_Right, bool>(_Right.new);

final class _Right extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool may) => state = may;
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
        temporaryChatAllowedProvider.overrideWith(
          (ref) => ref.watch(_mayHaveThem),
        ),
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
  void switchOff() =>
      container.read(temporaryChatEnabledProvider.notifier).set(false);

  final refused = throwsA(
    isA<AttachmentRouteRefusedException>().having(
      (e) => e.refusal,
      'why',
      ChatSendRefusal.temporaryChatNotAllowed,
    ),
  );

  Future<void> attach({bool pasted = false}) async {
    final file = picked();
    container.read(attachedFilesProvider.notifier).addFiles([file]);
    final uploads = container.read(_coordinator);
    await expectLater(
      (pasted ? uploads.enqueueUpload : uploads.upload)(
        filePath: file.file.path,
        fileName: file.displayName,
        fileSize: 3,
      ),
      refused,
    );
    expect(uploaded, isEmpty);
    expect(tray().single.status, FileUploadStatus.failed);
  }

  Future<void> retry() =>
      container.read(_coordinator).retryRefusedAttachment(tray().single);

  for (final pasted in [false, true]) {
    test(
      'go up when tried again with the switch off (pasted: $pasted)',
      () async {
        await open();
        await attach(pasted: pasted);
        expect(isRefusedAsTemporary(tray().single), isTrue);
        await expectLater(retry(), refused);
        switchOff();
        await retry();
        expect(uploaded, ['tides.txt']);
        expect(tray().single.fileId, 'server-tides.txt');
      },
    );
  }

  // The switch goes back to the setting's default for the next draft, and the
  // file is in the tray still: that is no word on it.
  test('never go up by themselves, not in the next new chat either', () async {
    await open();
    await attach();
    container.read(temporaryChatEnabledProvider.notifier).startNewChat();
    expect(container.read(temporaryChatEnabledProvider), isFalse);
    pick(null);
    pick(_servers);
    await pumpEventQueue();
    expect(uploaded, isEmpty);
    expect(tray().single.status, FileUploadStatus.failed);
  });

  test('stay on this device for a model of its own', () async {
    await open();
    await attach();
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
    await retry();
    expect(uploaded, isEmpty);
    expect(tray().single.fileId, startsWith('direct-local:'));
  });

  test('go nowhere while no model is chosen', () async {
    await open();
    pick(null);
    await attach();
    await expectLater(retry(), refused);
    expect(uploaded, isEmpty);
  });

  test('are refused when the right goes before the queue has them', () async {
    await open();
    container.read(_mayHaveThem.notifier).set(true);
    final file = picked();
    container.read(attachedFilesProvider.notifier).addFiles([file]);
    final upload = container
        .read(_coordinator)
        .upload(
          filePath: file.file.path,
          fileName: file.displayName,
          fileSize: 3,
        );
    container.read(_mayHaveThem.notifier).set(false);
    await expectLater(upload, refused);
    expect(uploaded, isEmpty);
    expect(isRefusedAsTemporary(tray().single), isTrue);
  });

  // An intent hands its picture over before it is in the box.
  test('are refused with why before they are in the box', () async {
    await open();
    final file = picked();
    await expectLater(
      container
          .read(_coordinator)
          .enqueueUpload(
            filePath: file.file.path,
            fileName: file.displayName,
            fileSize: 3,
            publishAttachment: file,
          ),
      refused,
    );
    expect(tray(), isEmpty);
    expect(uploaded, isEmpty);
  });
}
