/// A file that waits for its chat's model, and the chats opened meanwhile.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/chat_app.dart';

final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

final _uploads = Provider(
  (ref) => MediaUploadCoordinator(
    ref,
    convertImage: (_) async => null,
    encodeImage: (_) async => null,
    imageSize: (_) async => null,
    cacheImage: (_, _, _, _) {},
  ),
);

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.models);

  final List<Model> models;

  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: models);
}

class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

/// None is picked until a chat brings one.
final class _NoDefault extends SelectedModel {
  @override
  Model? build() => null;
}

Conversation _chat((String, ChatStorageKind) chat) => withChatStorageProvenance(
  Conversation(
    id: chat.$1,
    title: chat.$1,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  chat.$2,
);

void main() {
  late ChatApp app;
  late Directory folder;
  late List<String> sent;
  late Model gull;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final db = AppDatabase(NativeDatabase.memory());
    final device = AppDatabase(NativeDatabase.memory());
    folder = Directory.systemTemp.createTempSync('waiting-files');
    sent = [];
    final queue = AttachmentUploadQueue();
    await queue.initialize(
      onUpload: (path, name, {cancelToken}) async {
        sent.add(name);
        return 'file-${sent.length}';
      },
      database: () => db,
    );
    final registry = DirectModelRegistry();
    final direct = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'local',
        name: 'Local',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://local.example',
      ),
      [DirectRemoteModel(id: 'gull')],
    );
    gull = direct.single;
    for (final (store, id, model) in [
      (device, 'quay', gull.id),
      (db, 'river', model1.id),
      (db, 'delta', ''),
      (db, 'ebb', 'gone'),
      (device, 'pier', DirectModelId.encode('local', 'gone')),
    ]) {
      await store
          .into(store.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: id,
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
              rawExtra: Value('{"models":["$model"]}'),
              blobMeta: Value('{"models":["$model"]}'),
            ),
          );
    }
    app = ChatApp(
      db,
      device,
      ChatSyncClient(FakeOpenWebUiServer(nowEpochSeconds: () => 7000)),
      online: false,
      selects: true,
      also: [
        selectedModelProvider.overrideWith(_NoDefault.new),
        defaultModelProvider.overrideWith((ref) async => null),
        authTokenProvider3.overrideWithValue('synthetic'),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'heron',
            name: 'Heron',
            url: 'https://heron.example.test',
          ),
        ),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => _Discovery(direct)),
        attachmentUploadQueueProvider.overrideWithValue(queue),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        conversationSelectionTimeoutProvider.overrideWithValue(
          const Duration(seconds: 1),
        ),
      ],
    );
    await app.container.read(activeServerProvider.future);
    app.container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set('heron');
    await app.container.read(modelsProvider.future);
    addTearDown(() async {
      app.container.dispose();
      queue.dispose();
      PreferencesStore.debugReset();
      await db.close();
      await device.close();
      folder.deleteSync(recursive: true);
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = false;
    });
  });

  /// A new chat where [chat] is null.
  Future<void> open((String, ChatStorageKind)? chat) async {
    if (chat == null) {
      startNewChat(app.container);
    } else {
      final result = await app.container
          .read(_selection.notifier)
          .select(_chat(chat));
      check(result.disposition)
          .equals(ConversationSelectionDisposition.committed);
    }
    await pumpEventQueue();
  }

  Future<void> attach() async {
    final file = File('${folder.path}/tide.txt')..writeAsStringSync('Tide');
    app.container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: 'tide.txt'),
    ]);
    app.container
        .read(_uploads)
        .upload(filePath: file.path, fileName: 'tide.txt')
        .ignore();
    await pumpEventQueue();
  }

  FileUploadState only() => app.container.read(attachedFilesProvider).single;

  /// Until nothing of the file is on its way any more.
  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
      await app.db.chatsDao.getChat('river');
    }
  }

  /// Once the file of the open chat has gone where it goes.
  Future<void> taken() async {
    final done = Completer<void>();
    final heard = app.container.listen(attachedFilesProvider, (_, files) {
      if (!done.isCompleted &&
          files.single.status == FileUploadStatus.completed) {
        done.complete();
      }
    }, fireImmediately: true);
    await done.future;
    heard.close();
  }

  const server = ('river', ChatStorageKind.openWebUi);
  const device = ('quay', ChatStorageKind.directLocal);
  AttachedFilesNotifier box() =>
      app.container.read(attachedFilesProvider.notifier);

  /// Opens the chat [of], a new one in a folder or not, with no model.
  Future<void> openOwn((String, ChatStorageKind)? of, {bool folder = false}) {
    app.container.read(selectedModelProvider.notifier).clear();
    return open(of).then((_) async {
      if (folder) {
        app.container.read(pendingFolderIdProvider.notifier).set('harbour');
      }
      await pumpEventQueue();
    });
  }

  for (final (from, of) in [
    ('a chat with no model saved', ('delta', ChatStorageKind.openWebUi)),
    ('a chat whose model is gone', ('ebb', ChatStorageKind.openWebUi)),
    (
      'a chat on the device whose model is gone',
      ('pier', ChatStorageKind.directLocal),
    ),
    ('a new chat', null),
    ('a new chat of a folder', null),
    ('a new chat that was a temporary one for a moment', null),
  ]) {
    final folder = from.contains('folder');
    // Who else listens, and so who hears first of the chat that is opened.
    final orders = from == 'a new chat' ? 8 : 1;
    for (final (to, other) in [
      ('the server', server),
      ('the device', device),
    ]) {
      for (var order = 0; order < orders; order++) {
        test('a file waits in $from while one on $to is opened'
            '${orders > 1 ? ', order $order' : ''}', () async {
          final container = app.container;
          // Opened before, its model is known at once.
          await open(other);
          await openOwn(of, folder: folder);
          void read(Object? _, Object? _) =>
              container.read(attachedFilesProvider);
          for (final (at, listen) in <void Function()>[
            () => container.listen<Object?>(selectedModelProvider, read),
            () => container.listen<Object?>(activeConversationProvider, read),
            () => container.listen(attachedFilesProvider, (_, _) {}),
          ].indexed) {
            if (order >> at & 1 == 1) listen();
          }
          await attach();
          if (from.contains('temporary')) {
            for (final on in [true, false]) {
              container.read(temporaryChatEnabledProvider.notifier).set(on);
              await pumpEventQueue();
            }
          }
          check(only().status).equals(FileUploadStatus.pending);

          await open(other);
          await settle();
          final next = container.read(selectedModelProvider);
          check(next).isNotNull();
          check(sent).isEmpty();
          check(container.read(attachedFilesProvider)).isEmpty();

          await openOwn(of, folder: folder);
          await settle();
          check(sent).isEmpty();
          check(only())
            ..has(
              (file) => file.status,
              'status',
            ).equals(FileUploadStatus.pending)
            ..has((file) => file.attachedFor, 'taken for').isNull();

          // One kept on the device is answered by no server.
          final pick = of?.$2 == ChatStorageKind.directLocal ? gull : next!;
          applyChatModelPick(
            container,
            pick,
            target: captureChatModelPickTarget(container),
          );
          await taken();
          check(sent).deepEquals([if (pick == model1) 'tide.txt']);
        });
      }
    }
  }

  test(
    'a file goes with its chat when that is deleted, and not before',
    () async {
      await open(server);
      await openOwn(('delta', ChatStorageKind.openWebUi));
      await attach();
      for (final other in [device, server, null, server]) {
        await open(other);
        await settle();
        check(box().everywhere.single.status).equals(FileUploadStatus.pending);
      }
      app.container.read(draftBoxesProvider).forgetSelection('delta');
      await settle();
      check(box().everywhere).isEmpty();
      check(sent).isEmpty();
    },
  );

  test('a file waits in its chat where the next one\'s model is chosen first, '
      'as a Hermes session does', () async {
    await open(('delta', ChatStorageKind.openWebUi));
    await attach();
    app.container.read(selectedModelProvider.notifier).set(model1);
    final next = _chat(server);
    app.container.read(draftBoxesProvider).opening(next);
    app.container.read(activeConversationProvider.notifier).set(next);
    await settle();
    check(sent).isEmpty();

    await openOwn(('delta', ChatStorageKind.openWebUi));
    await settle();
    check(sent).isEmpty();
    check(only().status).equals(FileUploadStatus.pending);
    applyChatModelPick(
      app.container,
      model1,
      target: captureChatModelPickTarget(app.container),
    );
    await taken();
    check(sent).deepEquals(['tide.txt']);
  });
}
