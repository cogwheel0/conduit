/// Every kind of file an unsent message can hold, by where it goes and how far
/// it had come: what comes back with the message, and whether the send of that
/// backend takes it then.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_items.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart' show DioException, RequestOptions;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

enum _For { openWebUi, libreChat, direct, apple, hermes }

enum _State {
  waiting,
  uploading,
  done,
  failed,

  /// Waiting, and our copy is gone.
  copyGone,
}

/// What the message box offers with a file that came back.
enum _Back { ready, retry, takeOut }

final class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

final class _Account extends Notifier<String> {
  @override
  String build() => 'first';

  set now(String value) => state = value;
}

final _account = NotifierProvider<_Account, String>(_Account.new);

/// How the message is left, and come back to.
enum _Way {
  restart('a restart'),
  account('another account'),
  storageAway('a start that did not find the app\'s own storage');

  const _Way(this.words);

  final String words;
}

final class _KeptIn extends NoNativeShareStaging {
  _KeptIn(this.root);

  final Directory root;
  bool away = false;

  /// While set, whoever asks for it waits.
  Completer<void>? slow;

  @override
  Future<Directory?> keptRoot() async {
    await slow?.future;
    return away ? null : root;
  }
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

/// The app over what is on the device, as often as it is started.
final class _Rig {
  _Rig._(this.storage, this.databases);

  final _KeptIn storage;
  Directory get root => storage.root;

  /// Each account's.
  final Map<String, AppDatabase> databases;
  late LibreChatApiService libreChat;
  late ProviderContainer container;
  late Map<_For, Model> models;

  /// The servers the file went to, in order.
  final sent = <_For>[];

  /// While set, no server answers an upload; done once one has a file.
  Completer<void>? silent;

  /// LibreChat gets the file, and its answer gets lost.
  bool answerLost = false;

  /// The file is on the server [to], which answers it or not.
  Future<void> _arrive(_For to, Future<void> dropped) async {
    sent.add(to);
    if (silent case final reached?) {
      reached.complete();
      await dropped;
    }
  }

  static const _server = LibreChatServer(baseUrl: 'https://chat.example.com');

  static Future<_Rig> open() async {
    final root = await Directory.systemTemp.createTemp('conduit_matrix_');
    final before = ShareStagingPort.hostDefault;
    final storage = ShareStagingPort.hostDefault = _KeptIn(root);
    addTearDown(() async {
      ShareStagingPort.hostDefault = before;
      await root.delete(recursive: true);
    });
    final rig = _Rig._(storage, {
      for (final account in ['first', 'second'])
        account: AppDatabase(NativeDatabase.memory()),
    });
    for (final database in rig.databases.values) {
      addTearDown(database.close);
    }
    final fake = FakeLibreChatServer()..addUser();
    fake.on('POST', '/api/files', (_, _) async {
      await rig._arrive(_For.libreChat, Completer<void>().future);
      if (rig.answerLost) {
        throw DioException.receiveTimeout(
          timeout: const Duration(seconds: 1),
          requestOptions: RequestOptions(),
        );
      }
      return FakeLibreChatResponse.json({
        'file_id': 'librechat-${rig.sent.length}',
        'filepath': '/uploads/tides.txt',
        'filename': 'tides.txt',
        'type': 'text/plain',
      });
    });
    final auth = LibreChatAuthService(_server, adapter: fake);
    addTearDown(auth.close);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    final handle = LibreChatSessionHandle(
      session: signedIn.session,
      store: InMemoryLibreChatSessionStore(),
      renew: auth.renew,
    );
    addTearDown(handle.dispose);
    final client = LibreChatHttpClient(
      server: _server,
      session: handle,
      adapter: fake,
    );
    addTearDown(client.close);
    rig.libreChat = LibreChatApiService(client);
    rig.start();
    return rig;
  }

  void start() {
    final registry = DirectModelRegistry();
    Model direct(DirectConnectionProfile profile) => registry
        .replaceProfileModels(profile, [DirectRemoteModel(id: 'tides')])
        .single;
    models = {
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
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWith((ref) => ref.watch(_account)),
        activeLibreChatAccountProvider.overrideWith((ref) {
          final id = ref.watch(_account);
          return LibreChatAccount(id: id, server: _server, userId: id);
        }),
        selectedModelProvider.overrideWith(_Selected.new),
        directModelRegistryProvider.overrideWithValue(registry),
        libreChatApiServiceProvider.overrideWithValue(libreChat),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(),
        ),
        storedFileNamesProvider.overrideWithValue(
          () async => {
            for (final database in databases.values)
              for (final item in await database.composerItemsDao.everyPayload())
                ...StoredComposerItem.fileNames(item),
          },
        ),
        composerDraftContextProvider.overrideWith((ref) {
          final account = ref.watch(_account);
          return (
            owner: (
              backend: 'account',
              account: account,
              principal: account,
              session: null,
            ),
            scope: 'new:',
            chatId: '',
            store: ref.watch(_stores(databases[account]!)),
            temporary: false,
          );
        }),
        attachmentUploadQueueProvider.overrideWith((ref) {
          final database = databases[ref.watch(_account)]!;
          final queue = AttachmentUploadQueue();
          ref.onDispose(queue.dispose);
          queue
              .initialize(
                onUpload: (_, _, {cancelToken}) async {
                  await _arrive(_For.openWebUi, cancelToken!.whenCancel);
                  return 'openwebui-${sent.length}';
                },
                database: () => database,
                isHeld: (_) => false,
                inDrafts: () async => {
                  for (final item
                      in await database.composerItemsDao.everyPayload())
                    ...StoredComposerItem.fileNames(item),
                },
              )
              .ignore();
          return queue;
        }),
      ],
    );
    final uploads = container.read(_coordinator);
    items
      ..resume = uploads.resumeAttachment
      ..inUse = uploads.uses;
  }

  static final _stores = Provider.family<ComposerDraftStore, AppDatabase>(
    (ref, database) => ComposerDraftStore(database),
  );

  DraftItems get items => container.read(draftItemsProvider);

  List<FileUploadState> get files => container.read(attachedFilesProvider);

  /// Until nothing moves any more.
  Future<void> settle() async {
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      await items.settled;
    }
  }

  /// Until the file in the box is ready or has failed.
  Future<void> decided() async {
    final over = Completer<void>();
    final heard = container.listen(attachedFilesProvider, (_, files) {
      if (files.isNotEmpty &&
          !over.isCompleted &&
          files.every(
            (file) =>
                file.status == FileUploadStatus.completed ||
                file.status == FileUploadStatus.failed,
          )) {
        over.complete();
      }
    }, fireImmediately: true);
    await over.future;
    heard.close();
    await settle();
  }

  Future<void> choose(_For to) async {
    container.read(selectedModelProvider.notifier).set(models[to]!);
    await settle();
  }

  Future<void> end() async {
    await settle();
    container.dispose();
  }

  /// A file attached for [to], brought to [state].
  Future<void> attach(_For to, _State state) async {
    await choose(to);
    final picked = File('${root.path}/tides.txt')
      ..writeAsStringSync('High at noon.');
    final file = await takePickedFile(picked.path);
    final cutShort =
        state == _State.uploading &&
        (to == _For.openWebUi || to == _For.libreChat);
    if (cutShort) silent = Completer();
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: 'tides.txt'),
    ]);
    if (state case _State.waiting || _State.copyGone) return settle();
    if (state == _State.failed) {
      container
          .read(attachedFilesProvider.notifier)
          .updateFileState(
            file.path,
            FileUploadState(
              file: file,
              fileName: 'tides.txt',
              fileSize: 13,
              progress: 0,
              status: FileUploadStatus.failed,
              error: 'No answer',
              attachedFor: attachedForNow(container.read, models[to]),
            ),
          );
      return settle();
    }
    container
        .read(_coordinator)
        .upload(filePath: file.path, fileName: 'tides.txt', fileSize: 13)
        .ignore();
    await settle();
    cutShort ? await silent!.future : await decided();
    silent = null;
  }

  void loseCopies() {
    for (final file in root.listSync(recursive: true).whereType<File>()) {
      file.deleteSync();
    }
  }

  _Back get back {
    final file = files.single;
    if (file.status == FileUploadStatus.completed) return _Back.ready;
    check(file.status).equals(FileUploadStatus.failed);
    return file.retriesUpload ? _Back.retry : _Back.takeOut;
  }

  /// Asks what the send for [to] asks of the file in the box.
  Future<void> send(_For to) async {
    final file = files.single;
    check(file.status).equals(FileUploadStatus.completed);
    final id = file.fileId!;
    switch (to) {
      case _For.openWebUi:
        refuseOtherModelFiles([id], taken: (id) => !isDeviceDocumentId(id));
      case _For.libreChat:
        refuseOtherModelFiles([
          id,
        ], taken: container.read(libreChatUploadedFilesProvider.notifier).has);
      case _For.hermes:
        final turn = await prepareHermesTurn(
          container,
          text: 'When?',
          attachmentIds: [id],
          attachmentStates: files,
          model: models[to],
        );
        check(turn).isNotNull();
      case _For.direct || _For.apple:
        check(id).startsWith(kDirectLocalDocumentAttachmentPrefix);
        final read = await container
            .read(directLocalDocumentServiceProvider)
            .prepareAll([
              await DirectLocalDocumentSource.fromFile(
                file.file,
                displayName: file.fileName,
                sourceId: id,
              ),
            ]);
        check(read.documents).length.equals(1);
    }
  }
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);

  const ready = _Back.ready;
  const retry = _Back.retry;
  const takeOut = _Back.takeOut;
  // waiting, uploading, done, failed, copyGone.
  const table = {
    _For.openWebUi: [ready, retry, ready, retry, takeOut],
    // An unsent file lives an hour on a LibreChat server, and one that is gone
    // is left out of the message without a word: it goes up again.
    _For.libreChat: [ready, ready, ready, retry, takeOut],
    _For.direct: [ready, ready, ready, takeOut, takeOut],
    _For.apple: [ready, ready, ready, takeOut, takeOut],
    _For.hermes: [ready, ready, ready, takeOut, takeOut],
  };

  for (final MapEntry(key: to, value: row) in table.entries) {
    for (final state in _State.values) {
      final expected = row[state.index];
      // One kept on this device has no upload that could be cut short.
      if (state == _State.uploading &&
          to != _For.openWebUi &&
          to != _For.libreChat) {
        continue;
      }
      for (final way in _Way.values) {
        test('${to.name}, ${state.name}: ${expected.name} after '
            '${way.words}', () async {
          final rig = await _Rig.open();
          addTearDown(() => rig.container.dispose());
          await rig.attach(to, state);

          Future<void> away() async {
            if (way != _Way.account) {
              await rig.end();
              if (state == _State.copyGone) rig.loseCopies();
              if (way == _Way.storageAway) {
                rig.storage.away = true;
                rig.start();
                await rig.choose(to);
                await rig.decided();
                // Shown, whatever can be done with it.
                check(rig.files).length.equals(1);
                await rig.end();
                rig.storage.away = false;
              }
              rig.start();
              return;
            }
            final uploads = rig.container.read(_coordinator);
            final left = uploads.leaveDrafts();
            rig.container.read(_account.notifier).now = 'second';
            await uploads.retireAttachmentOwnership(left);
            await rig.settle();
            check(rig.files).isEmpty();
            if (state == _State.copyGone) rig.loseCopies();
            uploads.leaveDrafts();
            rig.container.read(_account.notifier).now = 'first';
          }

          await away();
          final before = rig.sent.length;
          await rig.choose(to);
          await rig.decided();
          check(rig.back).equals(expected);
          // Nothing that may be on a server for good goes there again unasked.
          final goesUp = switch (to) {
            _For.openWebUi => state == _State.waiting,
            _For.libreChat => expected == ready,
            _ => false,
          };
          check(rig.sent.length - before).equals(goesUp ? 1 : 0);

          // Nor is it forgotten the next time: what went up is done by now.
          final then = expected == ready ? row[_State.done.index] : expected;
          await away();
          await rig.choose(to);
          await rig.decided();
          check(rig.back).equals(then);

          if (then == retry) {
            await rig.container
                .read(_coordinator)
                .retryTrayAttachment(rig.files.single);
            await rig.decided();
          }
          if (then != takeOut) await rig.send(to);
        });
      }
    }

    if (to == _For.openWebUi) {
      test('${to.name}: an interrupted upload, tried again with another model, '
          'still says that the server may have it', () async {
        final rig = await _Rig.open();
        addTearDown(() => rig.container.dispose());
        await rig.attach(to, _State.uploading);
        await rig.end();
        rig.start();
        await rig.choose(to);
        await rig.decided();
        check(uploadOutcomeUnknown(rig.files.single.error)).isTrue();

        final sent = rig.sent.length;
        await rig.choose(_For.direct);
        await rig.container
            .read(_coordinator)
            .retryTrayAttachment(rig.files.single)
            .then<void>((_) {}, onError: (Object _) {});
        await rig.settle();
        // What this try ran into.
        check(rig.files.single.error).isNotNull();
        check(uploadOutcomeUnknown(rig.files.single.error)).isFalse();
        await rig.end();
        rig.start();
        await rig.choose(to);
        await rig.decided();
        check(rig.back).equals(_Back.retry);
        check(uploadOutcomeUnknown(rig.files.single.error)).isTrue();
        check(rig.sent.length).equals(sent);
      });
    }

    if (to == _For.libreChat) {
      test('${to.name}: a try whose answer got lost still says after a restart '
          'that the server may have it', () async {
        final rig = await _Rig.open();
        addTearDown(() => rig.container.dispose());
        rig.answerLost = true;
        await rig.attach(to, _State.done);
        // Only Open WebUI's uploads are written down on their way.
        check(await rig.databases['first']!.attachmentQueueDao.getAll())
            .isEmpty();
        rig.answerLost = false;
        for (var restart = 1; restart <= 2; restart++) {
          await rig.end();
          rig.start();
          await rig.choose(to);
          await rig.decided();
          check(rig.back).equals(_Back.retry);
          check(uploadOutcomeUnknown(rig.files.single.error)).isTrue();
          check(rig.sent).length.equals(1);
        }
      });
    }

    test('${to.name}: an account left while the file is staged', () async {
      final rig = await _Rig.open();
      addTearDown(() => rig.container.dispose());
      await rig.choose(to);
      final outside = File('${rig.root.path}/tides.txt')
        ..writeAsStringSync('High at noon.');
      rig.storage.slow = Completer();
      rig.container.read(attachedFilesProvider.notifier).addFiles([
        LocalAttachment(file: outside, displayName: 'tides.txt'),
      ]);
      final uploads = rig.container.read(_coordinator);
      final left = uploads.leaveDrafts();
      rig.container.read(_account.notifier).now = 'second';
      final retired = uploads.retireAttachmentOwnership(left);
      rig.storage.slow!.complete();
      rig.storage.slow = null;
      await retired;
      await rig.settle();
      check(rig.files).isEmpty();
      check(await rig.databases['second']!.composerItemsDao.everyPayload())
          .isEmpty();

      uploads.leaveDrafts();
      rig.container.read(_account.notifier).now = 'first';
      await rig.choose(to);
      await rig.decided();
      check(rig.back).equals(table[to]![_State.waiting.index]);
      await rig.send(to);
    });

    test('${to.name}: goes on once its model is chosen again', () async {
      final rig = await _Rig.open();
      addTearDown(() => rig.container.dispose());
      await rig.attach(to, _State.done);
      await rig.end();
      rig.start();
      for (final other in _For.values) {
        if (other == to || other == _For.hermes || to == _For.hermes) continue;
        await rig.choose(other);
        await rig.end();
        rig.start();
      }
      await rig.choose(to);
      await rig.decided();
      check(rig.back).equals(table[to]![_State.done.index]);
      if (rig.back == ready) await rig.send(to);
    });
  }
}
