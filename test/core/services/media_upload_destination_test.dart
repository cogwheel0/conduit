import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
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
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show takePickedFile;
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

  Future<ProviderContainer> start(Model? model, {Conversation? chat}) async {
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

  test("a file in the server's own chat is uploaded", () async {
    final container = await start(
      plain,
      chat: _chat(ChatStorageKind.openWebUi),
    );
    await attach(container, 'tides.txt');

    expect(ids(container)['tides.txt'], 'server-tides.txt');
  });

  // A shortcut adds a picture as the app starts, before the models are read.
  for (final (name, kind, model, id) in [
    ('a new chat, then one of this device', null, () => onDevice, startsWith('direct-local:')),
    ("a new chat, then a server's", null, () => plain, equals('server-tides.txt')),
    ("the server's chat, then its own", ChatStorageKind.openWebUi, () => plain, equals('server-tides.txt')),
  ]) {
    test('a file waits for a model in $name', () async {
      final container = await start(
        null,
        chat: kind == null ? null : _chat(kind),
      );
      final picked = file('tides.txt');
      // Accepted at once: a shortcut waits for that.
      await container
          .read(mediaUploadControllerProvider)
          .enqueueUpload(
            filePath: picked.path,
            fileName: 'tides.txt',
            fileSize: 3,
            publishAttachment: LocalAttachment(
              file: picked,
              displayName: 'tides.txt',
            ),
          );
      await pumpEventQueue();
      expect(uploaded, isEmpty);
      expect(
        container.read(attachedFilesProvider).single.status,
        FileUploadStatus.pending,
      );

      final done = Completer<void>();
      container.listen(attachedFilesProvider, (_, files) {
        if (files.single.fileId != null && !done.isCompleted) done.complete();
      });
      container.read(selectedModelProvider.notifier).set(model());
      await done.future;

      expect(ids(container)['tides.txt'], id);
      expect(uploaded, [if (model() == plain) 'tides.txt']);
    });
  }

  test('a file taken off while it waits for a model goes nowhere', () async {
    final container = await start(null);
    final waiting = expectLater(
      attach(container, 'tides.txt'),
      throwsA(isA<MediaUploadCancelledException>()),
    );
    await pumpEventQueue();
    await container
        .read(mediaUploadControllerProvider)
        .removeAttachment('${directory.path}/tides.txt');
    await waiting;

    container.read(selectedModelProvider.notifier).set(plain);
    await pumpEventQueue();
    expect(uploaded, isEmpty);
  });

  void open(ProviderContainer container, Conversation chat, Model? model) {
    container.read(draftBoxesProvider).opening(chat);
    if (model != null) container.read(selectedModelProvider.notifier).set(model);
    container.read(activeConversationProvider.notifier).set(chat);
    container.read(attachedFilesProvider);
  }

  final other = _chat(ChatStorageKind.openWebUi).copyWith(id: 'chat-2');

  // Its upload began only once a picture was converted, and asked then where
  // the file goes.
  for (final (name, model, next, to) in [
    ('of this device', () => onDevice, () => plain, startsWith('direct-local:')),
    ("of its server", () => plain, () => onDevice, equals('server-tides.txt')),
  ]) {
    test('a file whose chat is left before its upload begins goes where that '
        "chat's model has it: one $name", () async {
      final chat = _chat(ChatStorageKind.openWebUi);
      final container = await start(model(), chat: chat);
      final box = container.read(attachedFilesProvider.notifier);
      final picked = file('tides.txt');
      box.addFiles([LocalAttachment(file: picked, displayName: 'tides.txt')]);

      open(container, other, next());
      await container
          .read(mediaUploadControllerProvider)
          .upload(filePath: picked.path, fileName: 'tides.txt', fileSize: 3);

      expect(container.read(attachedFilesProvider), isEmpty);
      expect(uploaded, [if (model() == plain) 'tides.txt']);
      expect(box.everywhere.single.fileId, to);
    });
  }

  // It listened for a model alone: one chosen in another chat was not its, and
  // with none chosen it waited for ever.
  for (final begun in [true, false]) {
    test('a file waiting for a model waits with its draft, its upload begun '
        '${begun ? 'before' : 'once'} that is left', () async {
      final container = await start(null);
      final box = container.read(attachedFilesProvider.notifier);
      final picked = file('tides.txt');
      box.addFiles([LocalAttachment(file: picked, displayName: 'tides.txt')]);
      Future<void> upload() => container
          .read(mediaUploadControllerProvider)
          .upload(filePath: picked.path, fileName: 'tides.txt', fileSize: 3);
      final before = begun ? upload() : null;
      open(container, other, null);
      final waiting = before ?? upload();
      await pumpEventQueue();
      container.read(selectedModelProvider.notifier).set(plain);
      await pumpEventQueue();
      expect(uploaded, isEmpty);
      expect(box.everywhere.single.status, FileUploadStatus.pending);

      // Back in its draft, whose model is one of this device.
      container.read(activeConversationProvider.notifier).clear();
      container.read(selectedModelProvider.notifier).set(onDevice);
      await waiting;
      expect(uploaded, isEmpty);
      expect(ids(container)['tides.txt'], startsWith('direct-local:'));
    });
  }

  test('a file waiting for a model goes when its draft does', () async {
    final container = await start(null, chat: _chat(ChatStorageKind.openWebUi));
    final waiting = expectLater(
      attach(container, 'tides.txt'),
      throwsA(isA<MediaUploadCancelledException>()),
    );
    await pumpEventQueue();
    open(container, other, null);
    await pumpEventQueue();
    container.read(draftBoxesProvider).forgetSelection('chat-1');
    await waiting;
    expect(
      container.read(attachedFilesProvider.notifier).everywhere,
      isEmpty,
    );
  });

  test("a file being read as its chat is left is that chat's still", () async {
    final container = await start(
      onDevice,
      chat: _chat(ChatStorageKind.openWebUi),
    );
    final reading = attach(container, 'chart.png');
    await encoding.future;
    open(container, other, plain);
    letEncode.complete();
    await reading;

    expect(uploaded, isEmpty);
    expect(container.read(attachedFilesProvider), isEmpty);
    expect(
      container.read(attachedFilesProvider.notifier).everywhere.single.fileId,
      startsWith('data:image/'),
    );
  });

  // A picker hands out one path for the same file picked again. Files of two
  // chats at one path took each other's upload, or waited for it for ever.
  group('the same file picked in more than one chat', () {
    final chats = [
      for (final id in ['chat-1', 'chat-2', 'chat-3'])
        _chat(ChatStorageKind.openWebUi).copyWith(id: id),
    ];

    /// Adds it as the pickers do. The answer uploads it.
    Future<Future<void> Function()> pick(ProviderContainer container) async {
      final picked = await takePickedFile(file('chart.png').path);
      addTearDown(() async {
        if (await picked.exists()) await picked.delete();
      });
      container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: picked, displayName: 'chart.png'),
      ]);
      return () => container
          .read(mediaUploadControllerProvider)
          .upload(filePath: picked.path, fileName: 'chart.png', fileSize: 3);
    }

    FileUploadState shown(ProviderContainer container) =>
        container.read(attachedFilesProvider).single;

    test('goes in each where its own model has it', () async {
      final container = await start(onDevice, chat: chats[0]);
      final first = (await pick(container))();
      await encoding.future;
      open(container, chats[1], plain);
      // Not behind the other one, which is still being read.
      await (await pick(container))();
      expect(shown(container).fileId, 'server-chart.png');
      expect(uploaded, ['chart.png']);

      letEncode.complete();
      await first;
      open(container, chats[0], onDevice);
      expect(shown(container).fileId, startsWith('data:image/'));
      expect(uploaded, ['chart.png']);
    });

    test('waits in each for its own model, and goes up once', () async {
      final container = await start(null, chat: chats[0]);
      final uploads = <Future<void>>[];
      for (final chat in chats) {
        open(container, chat, null);
        uploads.add((await pick(container))());
      }
      await pumpEventQueue();
      expect(uploaded, isEmpty);

      // In another order than they were added in.
      for (final at in [1, 0, 2]) {
        open(container, chats[at], null);
        expect(shown(container).status, FileUploadStatus.pending);
        if (at == 1) container.read(selectedModelProvider.notifier).set(plain);
        await uploads[at];
        expect(shown(container).fileId, 'server-chart.png');
      }
      expect(uploaded, ['chart.png', 'chart.png', 'chart.png']);
    });

    test('goes up also where its upload begins while a newer one runs',
        () async {
      final container = await start(plain, chat: chats[0]);
      final older = await pick(container);
      open(container, chats[1], onDevice);
      final newer = (await pick(container))();
      await encoding.future;
      await older();
      letEncode.complete();
      await newer;

      expect(shown(container).fileId, startsWith('data:image/'));
      open(container, chats[0], plain);
      expect(shown(container).fileId, 'server-chart.png');
      expect(uploaded, ['chart.png']);
    });

    test('is still there in one once it is taken out of the other', () async {
      final container = await start(onDevice, chat: chats[0]);
      letEncode.complete();
      await (await pick(container))();
      final kept = shown(container).file;
      open(container, chats[1], onDevice);
      await (await pick(container))();
      final removed = shown(container).file;
      await container
          .read(mediaUploadControllerProvider)
          .removeAttachment(removed.path);

      expect(await removed.exists(), isFalse);
      expect(await kept.exists(), isTrue);
      open(container, chats[0], onDevice);
      expect(shown(container).fileId, startsWith('data:image/'));
    });
  });

  test("a chat's limits count its own files", () async {
    final container = await start(
      onDevice,
      chat: _chat(ChatStorageKind.openWebUi),
    );
    for (var i = 0; i < kDirectMaxLocalDocuments; i++) {
      await attach(container, 'first-$i.txt');
    }
    // One more, whose upload begins once the chat is left.
    final box = container.read(attachedFilesProvider.notifier);
    final late = file('late.txt');
    box.addFiles([LocalAttachment(file: late, displayName: 'late.txt')]);

    open(container, other, onDevice);
    await attach(container, 'second.txt');
    expect(ids(container)['second.txt'], startsWith('direct-local:'));
    await expectLater(
      container
          .read(mediaUploadControllerProvider)
          .upload(filePath: late.path, fileName: 'late.txt', fileSize: 3),
      throwsA(isA<DirectFileRefusedException>()),
    );
  });

  test('the files of a deleted chat end with it', () async {
    final container = await start(
      plain,
      chat: _chat(ChatStorageKind.openWebUi),
    );
    await attach(container, 'tides.txt');
    final box = container.read(attachedFilesProvider.notifier);
    final waiting = file('waiting.txt');
    box.addFiles([LocalAttachment(file: waiting, displayName: 'waiting.txt')]);
    open(container, other, plain);
    final upload = container
        .read(mediaUploadControllerProvider)
        .upload(filePath: waiting.path, fileName: 'waiting.txt', fileSize: 3);
    final ended = expectLater(
      upload,
      throwsA(isA<MediaUploadCancelledException>()),
    );
    container.read(draftBoxesProvider).forgetSelection('chat-1');
    await ended;
    expect(box.everywhere, isEmpty);
    expect(uploaded, ['tides.txt']);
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
