import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/draft_items.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show keepWaitingMessagesProvider;
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

final class _Storage extends NoNativeShareStaging {
  _Storage(this.kept);

  final Directory kept;

  @override
  Future<Directory?> keptRoot() async => kept;
}

final class _Log extends NullLogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add(message);
}

/// What waits in a queue, over the end of the app.
void main() {
  late AppDatabase account;
  late AppDatabase device;
  late Directory storage;
  late ChatApp app;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    account = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    storage = await Directory.systemTemp.createTemp('conduit_support_');
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _Storage(storage);
    addTearDown(() async {
      ShareStagingPort.hostDefault = before;
      PreferencesStore.debugReset();
      await account.close();
      await device.close();
      await storage.delete(recursive: true);
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = false;
    });
  });

  Future<void> start([List<Override> also = const []]) async {
    app = ChatApp(
      account,
      device,
      ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
      online: false,
      also: [
        storedFileNamesProvider.overrideWithValue(
          () async => {
            for (final store in [account, device])
              for (final payload in await store.composerItemsDao.everyPayload())
                ...StoredComposerItem.fileNames(payload),
          },
        ),
        ...also,
      ],
    );
    addTearDown(app.container.dispose);
    app.container.listen(chatDraftQueueProvider, (_, _) {});
    await app.container.read(modelsProvider.future);
    await app.container.read(draftItemsProvider).settled;
  }

  ChatDraftQueueController queue() =>
      app.container.read(chatDraftQueueProvider.notifier);
  ChatDraftQueue? waits() => app.container.read(activeChatDraftQueueProvider);
  ComposerDraftContext place() =>
      app.container.read(composerDraftContextProvider);

  Future<void> stored(AppDatabase database, String id) => database
      .into(database.chats)
      .insert(
        ChatsCompanion.insert(id: id, title: id, createdAt: 1, updatedAt: 1),
      );

  /// Opens the chat [id], in which an answer runs.
  Future<void> open(
    String id, {
    ChatStorageKind? kind = ChatStorageKind.openWebUi,
    String? userId,
  }) async {
    final plain = Conversation(
      id: id,
      title: id,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      userId: userId,
    );
    final chat = kind == null ? plain : withChatStorageProvenance(plain, kind);
    app.container.read(draftBoxesProvider).opening(chat);
    app.container.read(activeConversationProvider.notifier).set(chat);
    app.container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'q-$id',
        role: 'user',
        content: 'How hot for bisque?',
        timestamp: DateTime.utc(2026),
      ),
      ChatMessage(
        id: 'a-$id',
        role: 'assistant',
        content: 'About',
        timestamp: DateTime.utc(2026),
        isStreaming: true,
      ),
    ]);
    await app.container.read(draftItemsProvider).settled;
  }

  /// All that was asked to be written is.
  Future<void> written() async {
    await pumpEventQueue();
    if (waits() case final queue?) {
      await app.container.read(chatDraftQueueProvider.notifier).keptOf(queue);
    }
    await app.container.read(draftItemsProvider).settled;
    await place().store?.flush();
  }

  /// The words in the message box of [chatId] as the next run finds them.
  Future<String> nextRun(String chatId, [AppDatabase? database]) async {
    await written();
    app.container.dispose();
    final draft = await ComposerDraftStore(
      database ?? account,
    ).read(chatId.isEmpty ? 'new:' : 'chat', chatId);
    return RegExp(r'"text":"((?:[^"\\]|\\.)*)"').firstMatch(draft ?? '')?[1] ??
        '';
  }

  String add(String text) => queue().enqueue(text)!.id;

  for (final (what, kind, database) in [
    ('an Open WebUI chat', ChatStorageKind.openWebUi, () => account),
    ('a chat on this device', ChatStorageKind.directLocal, () => device),
  ]) {
    test('what waited in $what is in its message box, in its order and behind '
        'what is there, once', () async {
      final id = kind == ChatStorageKind.directLocal ? 'direct-local:k' : 'k';
      await stored(database(), id);
      await start();
      await open(id, kind: kind);
      await place().store!.save('chat', id, '{"v":1,"text":"Half a thought"}');
      add('One');
      final two = add('Two');
      add('Three');
      final four = add('Four');
      await written();
      queue()
        ..editDraft(two, 'Two and a half')
        ..removeDraft(four);

      check(await nextRun(id, database()))
          .equals(r'Half a thought\n\nOne\n\nTwo and a half\n\nThree');
      final again = ComposerDraftStore(database());
      check((await again.read('chat', id))!).not((it) => it.contains('Four'));
      check(
        await database().select(database().composerDrafts).get(),
      ).length.equals(1);
    });
  }

  test('nobody finds it in the draft while the app runs', () async {
    await stored(account, 'k');
    await start();
    await open('k');
    add('One');
    await written();
    check(await place().store!.read('chat', 'k')).isNull();
    check(await place().store!.readItems('chat', 'k')).isEmpty();
  });

  test('one put back by Undo is where it was', () async {
    await stored(account, 'k');
    await start();
    await open('k');
    final ids = [add('One'), add('Two'), add('Three')];
    await written();
    final before = waits()!;
    final two = before.draftById(ids[1])!;
    queue().removeDraft(ids[1]);
    await written();
    queue().restoreDraft(before, two, 1, seenOrder: ids);
    check(await nextRun('k')).equals(r'One\n\nTwo\n\nThree');
  });

  for (final (time, batch, behind) in [
    ('after', ['One', 'Two'], ['Three', 'Four']),
    ('while', ['One', 'Two', 'Three'], ['Four', 'Five']),
  ]) {
    test('what was written $time a batch went that failed is behind '
        'it', () async {
      await stored(account, 'k');
      final goes = Completer<void>();
      final let = Completer<void>();
      final gone = Completer<void>();
      await start([
        // It fails after its queue has let go of it: its rows are still there.
        chatDraftQueueSendProvider.overrideWithValue((
          ref,
          text,
          fileIds, {
          required attachmentStates,
          toolIds,
          contextAttachments,
          onAssistantPlaceholderCreated,
          onCommitted,
          agreed,
          askedBy,
          kept,
        }) async {
          goes.complete();
          await let.future;
          onCommitted!();
          gone.complete();
        }),
      ]);
      await open('k');
      batch.forEach(add);
      await written();
      app.container.read(chatMessagesProvider.notifier).finishStreaming();
      await goes.future;
      var ids = <String>[];
      if (time == 'while') {
        // Its turn is on screen by then, and answers.
        await open('k');
        ids = [...behind.map(add)];
        await written();
      }
      let.complete();
      await gone.future;
      await open('k');
      if (ids.isEmpty) ids = [...behind.map(add)];
      await written();
      // Back from Undo at the front, it is still behind the batch.
      final before = waits()!;
      final first = before.draftById(ids.first)!;
      queue().removeDraft(ids.first);
      await written();
      queue().restoreDraft(before, first, 0, seenOrder: ids);
      check(await nextRun('k')).equals([...batch, ...behind].join(r'\n\n'));
    });
  }

  test('its files and notes come back with it, and an ended upload is known',
      () async {
    await stored(account, 'k');
    await start();
    await open('k');
    final source = File('${storage.path}/plan.txt')..writeAsStringSync('plan');
    app.container
        .read(attachedFilesProvider.notifier)
        .addFiles([LocalAttachment(file: source, displayName: 'plan.txt')]);
    app.container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'tides', displayName: 'Tides');
    await app.container.read(draftItemsProvider).settled;
    add('');
    await written();
    final held = app.container.read(queuedDraftAttachmentsProvider).single;
    app.container.read(queuedDraftAttachmentsProvider.notifier).replaceUpload(
      held.upload,
      FileUploadState(
        file: held.upload.file,
        fileName: 'plan.txt',
        fileSize: 4,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: 'server-file',
        isImage: false,
      ),
    );
    await written();
    await app.container.read(draftItemsProvider).sweep();
    app.container.dispose();
    source.deleteSync();

    await start();
    await open('k');
    final file = app.container.read(attachedFilesProvider).single;
    check(file.fileName).equals('plan.txt');
    check(file.fileId).equals('server-file');
    check(file.file.readAsStringSync()).equals('plan');
    check(app.container.read(contextAttachmentsProvider).single.displayName)
        .equals('Tides');
    check(waits(), because: 'nothing goes by itself').isNull();
  });

  test('a chat that is not stored yet has it once it is, and New Chat until '
      'then', () async {
    await start();
    await open('made');
    add('One');
    check(await nextRun('')).equals('One');

    await start();
    await open('made');
    add('Two');
    await written();
    await stored(account, 'made');
    await written();
    await pumpEventQueue();
    check(await nextRun('made')).equals('Two');
    check((await ComposerDraftStore(account).read('new:', '')) ?? '')
        .not((it) => it.contains('Two'));
  });

  test('a temporary chat and another person\'s keep nothing, and say so once',
      () async {
    await start();
    await open('local:quiet', kind: null);
    add('One');
    check(queue().takeLifetimeNotice()).isTrue();
    check(queue().takeLifetimeNotice()).isFalse();
    await stored(account, 'theirs');
    await open('theirs', userId: 'somebody-else');
    add('Two');
    await written();
    check(await account.select(account.composerDrafts).get()).isEmpty();
    check(await device.select(device.composerDrafts).get()).isEmpty();
  });

  test('nothing is said to be lost where it is kept', () async {
    await stored(account, 'k');
    await start();
    await open('k');
    add('One');
    check(app.container.read(queueIsKeptProvider)).isTrue();
    check(queue().takeLifetimeNotice()).isFalse();
  });

  test('a deleted chat takes it along', () async {
    await stored(account, 'k');
    await start();
    await open('k');
    add('One');
    await written();
    await account.composerDraftsDao.deleteChatDraft('k');
    check(await account.select(account.composerDrafts).get()).isEmpty();
  });

  test('left for another account, it is in the draft once', () async {
    await stored(account, 'k');
    await start();
    await open('k');
    add('One');
    add('Two');
    await written();
    await app.container.read(keepWaitingMessagesProvider)();
    check(waits()).isNull();
    check(await nextRun('k')).equals(r'One\n\nTwo');
    check(await account.select(account.composerDrafts).get()).length.equals(1);
  });

  // An upload that ends as the account is left has its message written once more.
  test('one written again after it was put into the draft is there once', () async {
    await stored(account, 'k');
    await start();
    final store = ComposerDraftStore(account);
    Future<bool> waits() => store.waiting(
      '0' * 36,
      'chat',
      'k',
      const SentWords('One', place: 1),
      const [],
    );
    await waits();
    await store.putWithWords(
      'chat',
      'k',
      const [],
      (_) => '{"v":1,"text":"One"}',
      instead: {'0' * 36},
    );
    await waits();
    check(await nextRun('k')).equals('One');
  });

  test('where it cannot be stored the queue goes on, and a line says so',
      () async {
    final log = _Log();
    DebugLogger.sink = log;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    await stored(account, 'k');
    await start();
    await open('k');
    await account.customStatement('DROP TABLE composer_items');
    add('One');
    await written();
    check(waits()!.drafts.single.text).equals('One');
    check(log.lines.join()).contains('sent-words-not-kept');
    check(log.lines.join()).not((it) => it.contains('One'));
  });

  group("in a window's chat", () {
    late ChatSessionScope window;

    /// Opens the chat [id] in a window, with an answer that runs there. The app
    /// itself has none open.
    Future<void> openWindow(
      String id, {
      bool keepsDrafts = true,
      String? userId,
      List<String> Function(List<FileUploadState> files)? files,
      ChatDraftQueueSend? sends,
    }) async {
      window = ChatSessionScope.open(
        app.container,
        overrides: [
          windowsKeepDraftsProvider.overrideWithValue(keepsDrafts),
          if (files != null)
            waitingFilesProvider.overrideWithValue((_, held) => files(held)),
          if (sends != null) chatDraftQueueSendProvider.overrideWithValue(sends),
        ],
      );
      final open = window;
      addTearDown(open.dispose);
      window.container.listen(chatDraftQueueProvider, (_, _) {});
      window.container
          .read(selectedModelProvider.notifier)
          .set((await app.container.read(modelsProvider.future)).first);
      window.container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              Conversation(
                id: id,
                title: id,
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                userId: userId,
              ),
              ChatStorageKind.openWebUi,
            ),
          );
      window.container.read(chatMessagesProvider.notifier).setMessages([
        ChatMessage(
          id: 'a-$id',
          role: 'assistant',
          content: 'About',
          timestamp: DateTime.utc(2026),
          isStreaming: true,
        ),
      ]);
    }

    ChatDraftQueueController waiting() =>
        window.container.read(chatDraftQueueProvider.notifier);
    ChatDraftQueue queue() =>
        window.container.read(activeChatDraftQueueProvider)!;
    ComposerDraftStore store() => window.container
        .read(composerDraftContextProvider)
        .store!;
    Future<void> isWritten() async {
      await pumpEventQueue();
      await waiting().keptOf(queue());
      await store().flush();
    }

    test('it is in the draft again once the app was ended', () async {
      await stored(account, 'k');
      await start();
      await openWindow('k');
      check(window.container.read(queueIsKeptProvider)).isTrue();
      await store().save('chat', 'k', 'Half a thought');
      waiting()
        ..enqueue('One')
        ..enqueue('Two');
      check(waiting().takeLifetimeNotice()).isFalse();
      await isWritten();
      check(await store().read('chat', 'k')).equals('Half a thought');
      check(await ComposerDraftStore(account).read('chat', 'k'))
          .equals('Half a thought\n\nOne\n\nTwo');
    });

    test('it is in the draft again once its chat is closed, also when that was '
        'at once', () async {
      await stored(account, 'k');
      await start();
      await openWindow('k');
      check(waiting().enqueue('One')).isNotNull();
      await isWritten();
      waiting().enqueue('Two');
      final drafts = store();
      await Future<void>.microtask(() {});
      window.dispose();
      await pumpEventQueue();
      check(await drafts.read('chat', 'k')).equals('One\n\nTwo');
    });

    for (final (what, ends, back) in <(String, void Function(SentMessage), String?)>[
      ('before its send began', (_) {}, 'One'),
      ('in its send', (kept) => kept.refused(), 'One'),
      ('after its server had it', (kept) => kept.safe().ignore(), null),
    ]) {
      test('on its way as its chat is closed, it is in the draft again unless it '
          'was sent: it ended $what', () async {
        await stored(account, 'k');
        await start();
        final goes = Completer<SentMessage>();
        final over = Completer<void>();
        await openWindow('k', sends: (
          ref,
          text,
          fileIds, {
          required attachmentStates,
          toolIds,
          contextAttachments,
          onAssistantPlaceholderCreated,
          onCommitted,
          agreed,
          askedBy,
          kept,
        }) async {
          goes.complete(kept);
          await over.future;
          ends(kept!);
          throw ChatSendNotSent('its chat is closed');
        });
        check(waiting().enqueue('One')).isNotNull();
        await isWritten();
        final drafts = store();
        window.container.read(chatMessagesProvider.notifier).setMessages([
          ChatMessage(
            id: 'a-k',
            role: 'assistant',
            content: 'About',
            timestamp: DateTime.utc(2026),
          ),
        ]);
        await goes.future;
        window.dispose();
        await pumpEventQueue();
        check(await drafts.read('chat', 'k')).isNull();
        over.complete();
        await pumpEventQueue();
        check(await drafts.read('chat', 'k')).equals(back);
        check(await ComposerDraftStore(account).read('chat', 'k')).equals(back);
      });
    }

    test('one that could not be stored is known not to be, and is tried '
        'again', () async {
      await stored(account, 'k');
      await start();
      await openWindow('k');
      await account.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
        "BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      check(waiting().enqueue('One')).isNotNull();
      await isWritten();
      check(await waiting().allKept(queue().id)).isFalse();
      await account.customStatement('DROP TRIGGER full');
      check(await waiting().allKept(queue().id)).isTrue();
      check(await ComposerDraftStore(account).read('chat', 'k')).equals('One');
    });

    test('one queued while the others are being stored counts, too', () async {
      await stored(account, 'k');
      await start();
      await openWindow('k');
      check(waiting().enqueue('One')).isNotNull();
      final kept = waiting().allKept(queue().id);
      await account.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
        "WHEN NEW.content LIKE '%Two%' BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      waiting().enqueue('Two');
      check(await kept).isFalse();
    });

    test('its files are stored as the host says now', () async {
      await stored(account, 'k');
      await start();
      await openWindow('k', files: (held) => [
        for (final file in held) 'file ${file.fileName}',
      ]);
      window.container.read(attachedFilesProvider.notifier).addUploaded([
        FileUploadState(
          file: File('remote://up-1'),
          fileName: 'tides.txt',
          fileSize: 4,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: 'up-1',
        ),
      ]);
      check(waiting().enqueue('One')).isNotNull();
      await isWritten();
      final again = ComposerDraftStore(account);
      check((await again.readAll('chat', 'k')).items)
          .deepEquals(['file tides.txt']);
    });

    test('in another person\'s chat, and in a page of the app beside its open '
        'chat, nothing is kept', () async {
      await stored(account, 'k');
      await start();
      for (final (keepsDrafts, userId) in [(true, 'somebody'), (false, null)]) {
        await openWindow('k', keepsDrafts: keepsDrafts, userId: userId);
        check(window.container.read(queueIsKeptProvider)).isFalse();
        check(waiting().enqueue('One')).isNotNull();
        await pumpEventQueue();
        check(await account.select(account.composerDrafts).get()).isEmpty();
        window.dispose();
      }
    });
  });
}
