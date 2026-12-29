import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/draft_items.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show TableUpdateQuery, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';
import '../../../support/draft_input.dart';

final class _Storage extends NoNativeShareStaging {
  _Storage(this.kept);

  final Directory kept;

  /// The system does not say where it is.
  bool away = false;

  /// While set, whoever asks for it waits.
  Completer<void>? slow;

  @override
  Future<Directory?> keptRoot() async {
    await slow?.future;
    return away ? null : kept;
  }
}

/// Runs [afterRefusal] once a write was refused, before anybody hears of that.
final class _LateChat extends ComposerDraftStore {
  _LateChat(super.database, this.afterRefusal);

  final Future<void> Function() afterRefusal;

  @override
  Future<void> putItems(String scope, String chatId, List<String> items) async {
    try {
      await super.putItems(scope, chatId, items);
    } on StateError {
      await afterRefusal();
      rethrow;
    }
  }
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

/// What a message box holds beside its words, over a restart of the app.
void main() {
  late AppDatabase db;
  late AppDatabase device;
  late Directory storage;
  late _Storage port;
  late ChatApp app;
  final resumed = <String>[];

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    storage = await Directory.systemTemp.createTemp('conduit_support_');
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = port = _Storage(storage);
    addTearDown(() async {
      ShareStagingPort.hostDefault = before;
      PreferencesStore.debugReset();
      await db.close();
      await device.close();
      await storage.delete(recursive: true);
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = false;
    });
  });

  DraftItems items() => app.container.read(draftItemsProvider);
  AttachedFilesNotifier box() =>
      app.container.read(attachedFilesProvider.notifier);
  List<FileUploadState> files() => app.container.read(attachedFilesProvider);
  List<String> shown() => [for (final file in files()) file.fileName];
  List<String> notes() => [
    for (final note in app.container.read(contextAttachmentsProvider)) note.id,
  ];

  /// Does not wait until the draft is read where [reads] is false. The open
  /// chat's draft lies in [scope] of [store], where that is given.
  Future<void> start({
    bool reads = true,
    ComposerDraftStore? store,
    String scope = 'chat',
  }) async {
    resumed.clear();
    app = ChatApp(
      db,
      device,
      ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
      online: false,
      also: [
        if (store != null)
          composerDraftContextProvider.overrideWith((ref) {
            final chat = ref.watch(activeConversationProvider);
            return (
              owner: (
                backend: 'test',
                account: '',
                principal: '',
                session: null,
              ),
              scope: chat == null ? 'new:' : scope,
              chatId: chat?.id ?? '',
              store: store,
              temporary: false,
            );
          }),
        // The stores are in memory: no manager knows a file of theirs.
        storedFileNamesProvider.overrideWithValue(
          () async => {
            for (final store in [db, device])
              for (final payload in await store.composerItemsDao.everyPayload())
                ...StoredComposerItem.fileNames(payload),
          },
        ),
      ],
    );
    addTearDown(app.container.dispose);
    await app.container.read(modelsProvider.future);
    items().resume = (file) => resumed.add(file.fileName);
    if (reads) await items().settled;
  }

  Future<void> restart() async {
    await items().settled;
    app.container.dispose();
    await start();
  }

  /// The account in use is left, as a switch does it.
  Future<void> leave() async {
    final uploads = app.container.read(_uploads);
    await uploads.retireAttachmentOwnership(uploads.leaveDrafts());
  }

  Future<File> attach(String name) async {
    final source = File('${storage.path}/$name')..writeAsStringSync(name);
    final file = await takePickedFile(source.path);
    box().addFiles([LocalAttachment(file: file, displayName: name)]);
    await items().settled;
    return file;
  }

  void note(String id) => app.container
      .read(contextAttachmentsProvider.notifier)
      .addNote(noteId: id, displayName: id);

  Future<void> open(String id) async {
    final chat = withChatStorageProvenance(
      Conversation(
        id: id,
        title: id,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      ChatStorageKind.openWebUi,
    );
    app.container.read(draftBoxesProvider).opening(chat);
    app.container.read(activeConversationProvider.notifier).set(chat);
    await items().settled;
  }

  /// Done once something is written of what the drafts hold.
  Future<void> written() => db
      .tableUpdates(TableUpdateQuery.onTable(db.composerItems))
      .first;

  Future<void> stored(String id) => db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(id: id, title: id, createdAt: 1, updatedAt: 1),
      );

  Future<void> row(File file, String status) =>
      db.attachmentQueueDao.upsert(
        AttachmentQueueCompanion.insert(
          id: file.path,
          filePath: file.path,
          fileName: 'tides.txt',
          fileSize: 1,
          status: status,
          enqueuedAt: 0,
        ),
      );

  test('files and notes are back with each draft, with no words too', () async {
    await stored('pier');
    await start();
    await attach('new.txt');
    await open('pier');
    await attach('pier.txt');
    note('pier');

    await restart();
    check(shown()).deepEquals(['new.txt']);
    check(resumed).deepEquals(['new.txt']);
    await open('pier');
    check(shown()).deepEquals(['pier.txt']);
    check(notes()).deepEquals(['pier']);
  });

  test('one taken out is gone, and so is one of a temporary chat', () async {
    await start();
    final file = await attach('out.txt');
    box().removeFile(file.path);
    app.container.read(temporaryChatEnabledProvider.notifier).set(true);
    await attach('quiet.txt');
    await restart();
    check(shown()).isEmpty();
    app.container.read(temporaryChatEnabledProvider.notifier).set(true);
    await items().settled;
    check(shown()).isEmpty();
  });

  for (final (status, goesOn) in [
    (QueuedAttachmentStatus.pending, true),
    (QueuedAttachmentStatus.uploading, false),
    (QueuedAttachmentStatus.failed, false),
  ]) {
    test('a file whose upload was ${status.name} as the app ended '
        '${goesOn ? 'goes on' : 'is tried again only when asked'}', () async {
      await start();
      await row(await attach('tides.txt'), status.name);
      await restart();
      check(files().single.status).equals(
        goesOn ? FileUploadStatus.pending : FileUploadStatus.failed,
      );
      check(resumed).deepEquals([if (goesOn) 'tides.txt']);
      check(uploadOutcomeUnknown(files().single.error))
          .equals(status == QueuedAttachmentStatus.uploading);
      // The upload that is started from now on has a row of its own.
      check(await db.attachmentQueueDao.getAll()).isEmpty();

      await restart();
      check(resumed).deepEquals([if (goesOn) 'tides.txt']);
    });
  }

  /// Attached from outside the app's own storage, as a pasted file is.
  Future<File> paste(String name) async {
    final file = File('${storage.path}/$name')..writeAsStringSync(name);
    box().addFiles([LocalAttachment(file: file, displayName: name)]);
    await items().settled;
    return file;
  }

  test('a file whose source is gone lives on in its copy, for every restart',
      () async {
    await start();
    final source = await paste('pasted.txt');
    await items().settled;
    app.container.dispose();
    source.deleteSync();
    for (final _ in [1, 2, 3]) {
      await start();
      check(files().single.status).equals(FileUploadStatus.pending);
      check(files().single.file.readAsStringSync()).equals('pasted.txt');
      await items().sweep();
      app.container.dispose();
    }
  });

  test('an interrupted upload is known by its source, which is gone', () async {
    await start();
    final source = await paste('pasted.txt');
    await row(source, QueuedAttachmentStatus.uploading.name);
    app.container.dispose();
    source.deleteSync();
    await start();
    check(uploadOutcomeUnknown(files().single.error)).isTrue();
    check(resumed).isEmpty();
    check(await db.attachmentQueueDao.getAll()).isEmpty();
  });

  test('a copy that a stored draft names outlasts leaving the account while '
      'the draft is written', () async {
    await start();
    final source = await paste('pasted.txt');
    note('beside');
    await leave();
    await items().settled;
    app.container.dispose();
    source.deleteSync();
    await start();
    check(files().single.status).equals(FileUploadStatus.pending);
    check(files().single.file.readAsStringSync()).equals('pasted.txt');
    check(notes()).deepEquals(['beside']);
  });

  test('a chat stored just as its items were refused has them, with nothing '
      'else to say so', () async {
    await start(store: _LateChat(db, () => stored('saved')));
    await open('saved');
    final late = written();
    await attach('tides.txt');
    await late;
    check(await db.composerItemsDao.everyPayload()).length.equals(1);
  });

  test('files of one name in two chats, not to be found at one start, are each '
      'back with their own at the next', () async {
    await stored('pier');
    await start();
    await row(await attach('image.jpg'), QueuedAttachmentStatus.uploading.name);
    await open('pier');
    await attach('image.jpg');
    final before = await db.composerItemsDao.everyPayload();
    app.container.dispose();

    port.away = true;
    await start();
    check(files().single.status).equals(FileUploadStatus.failed);
    note('new');
    await open('pier');
    check(files().single.status).equals(FileUploadStatus.failed);
    note('beside');
    await items().settled;
    check(resumed).isEmpty();
    app.container.dispose();

    port.away = false;
    await start();
    // That it was on its way is known still, though its row has gone.
    check(await db.attachmentQueueDao.getAll()).isEmpty();
    check(uploadOutcomeUnknown(files().single.error)).isTrue();
    check(resumed).isEmpty();
    await open('pier');
    check(resumed).deepEquals(['image.jpg']);
    final kept = [
      for (final payload in before) StoredComposerItem.keptName(payload),
    ];
    check([
      for (final payload in await db.composerItemsDao.everyPayload())
        ?StoredComposerItem.keptName(payload),
    ]).unorderedEquals([for (final name in kept) name!]);
  });

  test('a try with another model does not make an interrupted upload go on by '
      'itself', () async {
    await start();
    final tides = await attach('tides.txt');
    await row(tides, QueuedAttachmentStatus.uploading.name);
    await restart();
    final file = files().single;
    check(uploadOutcomeUnknown(file.error)).isTrue();
    for (final status in [FileUploadStatus.pending, FileUploadStatus.failed]) {
      box().updateFileState(
        file.file.path,
        FileUploadState(
          file: file.file,
          fileName: 'tides.txt',
          fileSize: 9,
          progress: 0,
          status: status,
          refusal: status == FileUploadStatus.failed
              ? const FileRefusal(FileRefusalReason.attachedForAnotherModel)
              : null,
        ),
      );
      await restart();
      check(files().single.status).equals(FileUploadStatus.failed);
      check(uploadOutcomeUnknown(files().single.error)).isTrue();
      check(resumed).isEmpty();
    }
  });

  test('what a later version of the app stored stays', () async {
    const later = '{"kind":"later","of":"tides"}';
    await db.composerItemsDao.replace('new:', '', [later]);
    await start();
    await attach('tides.txt');
    note('pier');
    box().clearAll();
    app.container.read(contextAttachmentsProvider.notifier).clear();
    await items().settled;
    check(await db.composerItemsDao.everyPayload()).deepEquals([later]);
  });

  test('an account left while its files are staged has them again', () async {
    await start();
    note('before');
    port.slow = Completer();
    final file = File('${storage.path}/large.txt')..writeAsStringSync('High');
    box().addFiles([LocalAttachment(file: file, displayName: 'large.txt')]);
    await leave();
    check(shown()).isEmpty();
    port.slow!.complete();
    port.slow = null;
    await restart();
    check(shown()).deepEquals(['large.txt']);
    check(notes()).deepEquals(['before']);
    check(file.existsSync()).isTrue();
  });

  test('an account left while its draft is first read has what was in it, and '
      'what came into the box until then', () async {
    await start();
    await attach('before.txt');
    app.container.dispose();

    final held = port.slow = Completer<void>();
    await start(reads: false);
    await pumpEventQueue();
    check(shown()).isEmpty();
    // Picked, it is in the app's own storage already.
    port.slow = null;
    final picked = File('${storage.path}/since.txt')..writeAsStringSync('Low');
    final since = await takePickedFile(picked.path);
    box().addFiles([LocalAttachment(file: since, displayName: 'since.txt')]);
    note('since');
    await leave();
    check(since.existsSync()).isTrue();
    held.complete();
    await restart();
    check(shown()).unorderedEquals(['before.txt', 'since.txt']);
    check(files().every((file) => file.file.existsSync())).isTrue();
    check(notes()).deepEquals(['since']);
  });

  test('a file of the server chosen again while the draft is read is there once',
      () async {
    final table = FileInfo(
      id: 'tides',
      filename: 'tides.csv',
      originalFilename: 'tides.csv',
      size: 3,
      mimeType: 'text/csv',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    await start();
    box().addRemoteFile(table);
    await attach('before.txt');
    app.container.dispose();
    final held = port.slow = Completer<void>();
    await start(reads: false);
    await pumpEventQueue();
    box().addRemoteFile(table);
    held.complete();
    port.slow = null;
    await items().settled;
    check(shown()).unorderedEquals(['tides.csv', 'before.txt']);
  });

  test('a file whose state is replaced while it is staged is one file, with one '
      'copy', () async {
    await start();
    final held = port.slow = Completer<void>();
    final file = File('${storage.path}/tides.txt')..writeAsStringSync('High');
    box().addFiles([LocalAttachment(file: file, displayName: 'tides.txt')]);
    await pumpEventQueue();
    box().updateFileState(
      file.path,
      FileUploadState(
        file: file,
        fileName: 'tides.txt',
        fileSize: 4,
        progress: 0.5,
        status: FileUploadStatus.uploading,
      ),
    );
    held.complete();
    port.slow = null;
    await items().settled;
    check(await db.composerItemsDao.everyPayload()).length.equals(1);
    check(
      Directory('${storage.path}/$keptFilesDirectoryName').listSync(),
    ).length.equals(1);
  });

  test('nothing of a deleted Hermes session is written once it is gone',
      () async {
    const scope = 'hermes:quay';
    await start(store: ComposerDraftStore(device), scope: scope);
    final session = markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_quay',
        title: 'Quay',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: const {'backend': 'hermes', 'hermesSessionId': 'quay'},
      ),
    );
    app.container.read(draftBoxesProvider).opening(session);
    app.container.read(activeConversationProvider.notifier).set(session);
    await items().settled;
    final file = await attach('tides.txt');
    check(await device.composerItemsDao.everyPayload()).length.equals(1);

    // Its draft goes first, and its box is told of it later: meanwhile what was
    // on its way is written.
    final held = port.slow = Completer<void>();
    note('late');
    await device.composerDraftsDao.deleteDraft(scope, session.id);
    held.complete();
    port.slow = null;
    await items().settled;
    check(await device.composerItemsDao.everyPayload()).isNotEmpty();
    app.container
        .read(draftBoxesProvider)
        .forget(conversationScopedId(session));
    await items().settled;
    check(await device.composerItemsDao.everyPayload()).isEmpty();
    check(file.existsSync()).isFalse();
  });

  test('a chat deleted while its draft is read brings nothing back', () async {
    await stored('pier');
    await start();
    await open('pier');
    final file = await attach('tides.txt');
    app.container.dispose();
    await start();
    // Asked for, and not read yet.
    port.slow = Completer();
    final opening = open('pier');
    await pumpEventQueue();
    app.container.read(draftBoxesProvider).forgetSelection('pier');
    port.slow!.complete();
    port.slow = null;
    await opening;
    await items().settled;
    check(shown()).isEmpty();
    check(app.container.read(draftBoxesProvider).held<FileUploadState>())
        .isEmpty();
    check(await db.composerItemsDao.everyPayload()).isEmpty();
    check(file.existsSync()).isFalse();
  });

  test('that an upload was interrupted is known until its draft says so',
      () async {
    await start();
    await row(
      await attach('tides.txt'),
      QueuedAttachmentStatus.uploading.name,
    );
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON composer_items '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    await restart();
    check(files().single.status).equals(FileUploadStatus.failed);
    await db.customStatement('DROP TRIGGER full');
    app.container.dispose();
    await start();
    check(files().single.status).equals(FileUploadStatus.failed);
    check(resumed).isEmpty();
    check(await db.attachmentQueueDao.getAll()).isEmpty();
  });

  test('Save Chat stores what the temporary chat held, before it is sent',
      () async {
    await start();
    final temporary = Conversation(
      id: 'local:quiet',
      title: 'Quiet',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    app.container.read(draftBoxesProvider).opening(temporary);
    app.container.read(activeConversationProvider.notifier).set(temporary);
    await items().settled;
    await attach('tides.txt');
    note('pier');
    check(await db.composerItemsDao.everyPayload()).isEmpty();

    app.container
        .read(draftBoxesProvider)
        .moved(
          conversationScopedId(temporary),
          const ChatStorageIdentity(
            rawId: 'saved',
            storage: ChatStorageKind.openWebUi,
          ).scopedId,
        );
    await open('saved');
    check(shown()).deepEquals(['tides.txt']);
    final late = written();
    await stored('saved');
    await late;
    check(await db.composerItemsDao.everyPayload()).length.equals(2);
    app.container.dispose();
    await start();
    check(shown()).isEmpty();
    await open('saved');
    check(shown()).deepEquals(['tides.txt']);
    check(notes()).deepEquals(['pier']);
  });

  test('what a chat holds that is only just being stored is stored with it',
      () async {
    await start();
    await open('saved');
    await attach('tides.txt');
    check(await db.composerItemsDao.everyPayload()).isEmpty();
    final late = written();
    await stored('saved');
    await late;
    check(await db.composerItemsDao.everyPayload()).length.equals(1);
    app.container.dispose();
    await start();
    await open('saved');
    check(shown()).deepEquals(['tides.txt']);
  });

  test('a picture is there again after its upload, and a refused file says why',
      () async {
    await start();
    final shore = await attach('shore.png');
    box().updateFileState(
      shore.path,
      FileUploadState(
        file: shore,
        fileName: 'shore.png',
        fileSize: 9,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: 'server-shore',
        isImage: true,
      ),
    );
    final tides = await attach('tides.txt');
    box().updateFileState(
      tides.path,
      FileUploadState(
        file: tides,
        fileName: 'tides.txt',
        fileSize: 9,
        progress: 0,
        status: FileUploadStatus.failed,
        error: uploadRefusedError('No text files'),
      ),
    );
    final herons = await attach('herons.pdf');
    const refusal = FileRefusal(FileRefusalReason.imagesNotTaken, limit: 2);
    box().updateFileState(
      herons.path,
      FileUploadState(
        file: herons,
        fileName: 'herons.pdf',
        fileSize: 10,
        progress: 0,
        status: FileUploadStatus.failed,
        refusal: refusal,
      ),
    );
    await restart();
    final [picture, text, pdf] = files();
    check(picture.fileId).equals('server-shore');
    check(picture.status).equals(FileUploadStatus.completed);
    check(picture.file.existsSync()).isTrue();
    check(text.refusedForGood).isTrue();
    check(text.serverReason).equals('No text files');
    check(pdf.refusal).equals(refusal);
    check(resumed).isEmpty();
  });

  test('a file that is gone shows as failed, with its name', () async {
    await start();
    final file = await attach('tides.txt');
    await items().settled;
    file.deleteSync();
    await restart();
    check(shown()).deepEquals(['tides.txt']);
    check(files().single.status).equals(FileUploadStatus.failed);
    check(resumed).isEmpty();
  });

  test('the boxes left with their account are stored as they were', () async {
    await start();
    final file = await attach('tides.txt');
    note('tides');
    await items().settled;
    check(items().keeps(file.path)).isTrue();
    app.container.read(draftBoxesProvider).leave();
    check(files()).isEmpty();
    check(notes()).isEmpty();
    await items().settled;
    check(shown()).deepEquals(['tides.txt']);
    check(notes()).deepEquals(['tides']);
    check(file.existsSync()).isTrue();
  });

  test('of a chat deleted after a restart, nothing is left', () async {
    await stored('pier');
    await start();
    await open('pier');
    final file = await attach('pier.txt');
    await restart();
    check(file.existsSync()).isTrue();
    app.container.read(draftBoxesProvider).forgetSelection('pier');
    await items().settled;
    check(file.existsSync()).isFalse();
    check(await db.composerItemsDao.read('chat', 'pier')).isEmpty();
  });

  test('once the drafts of an account are deleted, so are its files', () async {
    await start();
    final file = await attach('tides.txt');
    await restart();
    await db.delete(db.composerItems).go();
    app.container.read(draftBoxesProvider).leave();
    await items().sweep();
    check(file.existsSync()).isFalse();
  });

  test('a draft that cannot be read is left as it is, and read again when it is '
      'shown anew', () async {
    await stored('pier');
    await start();
    await attach('tides.txt');
    await items().settled;
    app.container.dispose();
    await db.customStatement('ALTER TABLE composer_items RENAME TO away');
    await start();
    note('new');
    await items().settled;
    check(shown()).isEmpty();
    check(notes()).deepEquals(['new']);

    await db.customStatement('ALTER TABLE away RENAME TO composer_items');
    await open('pier');
    app.container.read(activeConversationProvider.notifier).clear();
    await items().settled;
    check(shown()).deepEquals(['tides.txt']);
    check(notes()).deepEquals(['new']);
  });

  test('messages that could not be stored are not in the open box, and are in it '
      'once when they are', () async {
    await start();
    await stored('pier');
    await open('pier');
    final input = DraftInput();
    final box = ComposerDraftBinding(
      input,
      boxes: app.container.read(messageBoxesProvider),
      onFailure: (_, _) {},
    );
    addTearDown(box.dispose);
    await box.bind(app.container.read(composerDraftContextProvider));
    String text(String draft) => (jsonDecode(draft) as Map)['text'] as String;
    Future<void> append() => items().append(
      const ChatStorageIdentity(
        rawId: 'pier',
        storage: ChatStorageKind.openWebUi,
      ).scopedId,
      texts: ['Read this'],
      files: [],
      beside: [],
    );
    input.replacePlainText('{"v":1,"text":"Half a thought","mentions":[]}');
    await pumpEventQueue();

    await db.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON composer_drafts '
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    await check(append()).throws<Object>();
    check(text(input.text)).equals('Half a thought');

    await db.customStatement('DROP TRIGGER full');
    await append();
    check(text(input.text)).equals('Half a thought\n\nRead this');
    final row = await ComposerDraftStore(db).read('chat', 'pier');
    check(text(row!)).equals('Half a thought\n\nRead this');
  });

  group('with the uploads of the app', () {
    late MediaUploadCoordinator media;

    Future<void> run() async {
      await start();
      media = app.container.read(_uploads);
      items()
        ..resume = media.resumeAttachment
        ..inUse = media.uses;
      app.web.holdsFiles = true;
      await app.container.read(attachmentUploadQueueProvider)!.ready;
      await pumpEventQueue();
    }

    /// A file on its way to the server, which hasn't answered.
    Future<File> sending() async {
      await run();
      final file = await attach('tides.txt');
      media
          .upload(filePath: file.path, fileName: 'tides.txt', fileSize: 9)
          .ignore();
      await app.web.fileSent.future;
      await items().settled;
      return file;
    }

    test('an account left during an upload has its file again, and nothing '
        'more is sent unasked', () async {
      final file = await sending();
      await media.retireAttachmentOwnership(media.leaveDrafts());
      check(files()).isEmpty();
      check(file.existsSync()).isTrue();

      await items().settled;
      await pumpEventQueue();
      check(files().single.status).equals(FileUploadStatus.failed);
      check(uploadOutcomeUnknown(files().single.error)).isTrue();
      check(app.web.filesSent).deepEquals(['tides.txt']);

      app.web.fileSent = Completer();
      media.retryTrayAttachment(files().single).ignore();
      await app.web.fileSent.future;
      check(app.web.filesSent).length.equals(2);
      check(files().single.status).equals(FileUploadStatus.uploading);
    });

    test('a file that waited with its message is its draft\'s once the message '
        'can\'t wait any more', () async {
      await stored('pier');
      final file = await sending();
      final queued = app.container.read(queuedDraftAttachmentsProvider.notifier);
      final upload = files().single;
      queued.adopt([
        QueuedDraftAttachment(id: 'f', queueId: 'q', upload: upload),
      ]);
      box().releaseIdentical([upload]);
      await open('pier');
      await attach('harbour.txt');
      note('there');
      final there = app.container.read(contextAttachmentsProvider).single;
      Future<List<FileUploadState>> append() => items().append(
        const ChatStorageIdentity(
          rawId: 'pier',
          storage: ChatStorageKind.openWebUi,
        ).scopedId,
        texts: ['Read this'],
        files: [upload],
        // The same note was in the box when the message was queued.
        beside: [there],
      );

      // The full disk: all stays as it is.
      await items().settled;
      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
        "BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      await check(append()).throws<Object>();
      check(shown()).deepEquals(['harbour.txt']);
      await db.customStatement('DROP TRIGGER full');

      // Another chat is open by now.
      await stored('quay');
      await open('quay');
      check(await append()).isEmpty();
      await open('pier');
      check(notes()).deepEquals(['there']);
      // Between the two, a cleanup leaves it alone.
      await items().sweep();
      queued.release('q', ['f']);
      await items().sweep();
      await items().settled;
      await pumpEventQueue();
      check(file.existsSync()).isTrue();
      check(shown()).unorderedEquals(['harbour.txt', 'tides.txt']);

      // Its account is left, and it goes on nowhere.
      await leave();
      await open('quay');
      app.container.dispose();
      await run();
      await open('pier');
      check(shown()).unorderedEquals(['harbour.txt', 'tides.txt']);
      check(notes()).deepEquals(['there']);
      check(file.existsSync()).isTrue();
      // The one never sent before goes on by itself, and no other.
      await app.web.fileSent.future;
      await pumpEventQueue();
      check(app.web.filesSent).deepEquals(['harbour.txt']);
      final back = files().singleWhere((held) => held.fileName == 'tides.txt');
      check(back.status).equals(FileUploadStatus.failed);
    });

    test('the app ended during an upload: nothing is sent unasked', () async {
      await sending();
      app.container.dispose();
      await run();
      await items().settled;
      check(files().single.status).equals(FileUploadStatus.failed);
      check(uploadOutcomeUnknown(files().single.error)).isTrue();
      check(app.web.filesSent).isEmpty();
    });

    test('signed out after a restart, nothing of the files is left', () async {
      await stored('pier');
      await run();
      await open('pier');
      final elsewhere = await attach('pier.txt');
      app.container.dispose();
      await run();
      final shown = await attach('new.txt');
      app.container.read(temporaryChatEnabledProvider.notifier).set(true);
      final quiet = await attach('quiet.txt');

      await media.retireAttachmentOwnership(media.leaveDrafts());
      check(quiet.existsSync()).isFalse();
      // Signing out deletes the account's database.
      await db.delete(db.composerItems).go();
      await items().sweep();
      for (final file in [elsewhere, shown]) {
        check(file.existsSync()).isFalse();
      }
    });
  });
}
