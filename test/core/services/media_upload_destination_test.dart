import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/services/media_upload.dart';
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

final class _Active extends ActiveConversationNotifier {
  _Active(this.chat);

  final Conversation? chat;

  @override
  Conversation? build() => chat;
}

Conversation _chat(ChatStorageKind kind) => withChatStorageProvenance(
  Conversation(
    id: 'chat-1',
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  kind,
);

/// A file goes where the model it was attached for has it.
void main() {
  late DirectModelRegistry registry;
  late Model onDevice;
  late Model served;
  final libreChat = libreChatCatalog(
    startupConfig: const {},
    endpoints: const {
      'Gem': {'order': 1, 'type': 'custom'},
    },
    models: const {
      'Gem': ['mica'],
    },
  ).single;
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

  Future<ProviderContainer> start(
    Model? model, {
    Conversation? chat,
    bool temporaryAllowed = true,
  }) async {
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
        activeConversationProvider.overrideWith(() => _Active(chat)),
        appDatabaseProvider.overrideWithValue(null),
        temporaryChatAllowedProvider.overrideWithValue(temporaryAllowed),
        reviewerModeProvider.overrideWithValue(false),
        directImageDataUrlEncoderProvider.overrideWithValue((_) async {
          if (!encoding.isCompleted) encoding.complete();
          await letEncode.future;
          return 'data:image/png;base64,AQID';
        }),
      ],
    );
    addTearDown(container.dispose);
    if (model != null) container.read(selectedModelProvider.notifier).set(model);
    return container;
  }

  File file(String name) =>
      File('${directory.path}/$name')..writeAsBytesSync([72, 105, 33]);

  Future<void> attach(
    ProviderContainer container,
    String name, {
    bool pasted = false,
  }) {
    final picked = file(name);
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: picked, displayName: name),
    ]);
    final uploads = container.read(mediaUploadControllerProvider);
    return (pasted ? uploads.enqueueUpload : uploads.upload)(
      filePath: picked.path,
      fileName: name,
      fileSize: 3,
    );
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

  test("a file in the server's own chat is uploaded", () async {
    final container = await start(
      plain,
      chat: _chat(ChatStorageKind.openWebUi),
    );
    await attach(container, 'tides.txt');

    expect(ids(container)['tides.txt'], 'server-tides.txt');
  });

  // The send refuses these chats' messages, after their files went up.
  for (final (name, kind, model) in <(String, ChatStorageKind, Model? Function())>[
    ("kept on this device, for a server's model", ChatStorageKind.directLocal, () => plain),
    ("kept on this device, for a Direct model of the server's", ChatStorageKind.directLocal, () => served),
    ('kept on this device, with no model', ChatStorageKind.directLocal, () => null),
    ("of LibreChat, for an Open WebUI server's model", ChatStorageKind.libreChat, () => plain),
    ('of LibreChat, for a model of this device', ChatStorageKind.libreChat, () => onDevice),
    ('of Open WebUI, for a LibreChat model', ChatStorageKind.openWebUi, () => libreChat),
  ]) {
    test('a file in a chat $name is not uploaded', () async {
      final container = await start(model(), chat: _chat(kind));

      await expectLater(
        attach(container, 'tides.txt'),
        throwsA(isA<AttachmentRouteRefusedException>()),
      );

      expect(uploaded, isEmpty);
      expect(
        container.read(attachedFilesProvider).single.status,
        FileUploadStatus.failed,
      );
    });
  }

  group('a file for a new temporary chat the account may not have', () {
    // The switch was turned on with a model of this device, and one of the
    // server's chosen then: the send refuses the message.
    Future<ProviderContainer> refused({bool pasted = false}) async {
      final container = await start(plain, temporaryAllowed: false);
      container.read(temporaryChatEnabledProvider.notifier).set(true);
      await expectLater(
        attach(container, 'tides.txt', pasted: pasted),
        throwsA(isA<AttachmentRouteRefusedException>()),
      );
      expect(uploaded, isEmpty);
      expect(
        container.read(attachedFilesProvider).single.status,
        FileUploadStatus.failed,
      );
      return container;
    }

    Future<void> completed(ProviderContainer container) {
      final done = Completer<void>();
      container.listen(attachedFilesProvider, (_, files) {
        if (files.single.status == FileUploadStatus.completed &&
            !done.isCompleted) {
          done.complete();
        }
      }, fireImmediately: true);
      return done.future;
    }

    for (final pasted in [false, true]) {
      test('goes up once the switch is turned off (pasted: $pasted)', () async {
        final container = await refused(pasted: pasted);
        container.read(temporaryChatEnabledProvider.notifier).set(false);
        await completed(container);
        expect(uploaded, ['tides.txt']);
        expect(ids(container), {'tides.txt': 'server-tides.txt'});
      });
    }

    test('stays on this device for a model of its own', () async {
      final container = await refused();
      container.read(selectedModelProvider.notifier).set(onDevice);
      await completed(container);
      expect(uploaded, isEmpty);
      expect(ids(container)['tides.txt'], startsWith('direct-local:'));
    });

    test('goes nowhere once it is taken off', () async {
      final container = await refused();
      await container
          .read(mediaUploadControllerProvider)
          .removeAttachment(
            container.read(attachedFilesProvider).single.file.path,
          );
      container.read(temporaryChatEnabledProvider.notifier).set(false);
      await pumpEventQueue();
      expect(uploaded, isEmpty);
      expect(container.read(attachedFilesProvider), isEmpty);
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
