import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/scripted_librechat_chat.dart';
import '../../librechat/support/scripted_host.dart';

final class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) =>
      Future<PullResult?>.value(null);
}

/// Answers the account's settings alone: nothing here reaches a server.
final class _NoNetwork implements HttpClientAdapter {
  final asked = <String>[];
  final bodies = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    bodies.add(options.data);
    // Without the account's settings no answer is asked for.
    if (options.path.endsWith('/user/settings')) {
      return ResponseBody.fromString(
        '{"ui":{}}',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'no network in this test',
    );
  }

  @override
  void close({bool force = false}) {}
}

const _server = Model(id: 'synthetic-model', name: 'Synthetic');
const _other = Model(id: 'synthetic-other', name: 'Other');
const _picture = 'data:image/png;base64,AQID';

FileUploadState _file(String name, String id) => FileUploadState(
  file: File('/synthetic/tray/$name'),
  fileName: name,
  fileSize: 3,
  progress: 1,
  status: FileUploadStatus.completed,
  fileId: id,
  isImage: id.startsWith('data:'),
);

/// A question a Direct model answered, with a document of this device.
final _answered = [
  ChatMessage(
    id: 'user-1',
    role: 'user',
    content: 'Read this',
    timestamp: DateTime.utc(2026),
    attachmentIds: const ['direct-local:abc'],
    files: const [
      {
        'type': 'file',
        'source': 'direct_local',
        'id': 'ddoc_1',
        'url': 'direct-local:abc',
        'name': 'notes.txt',
        'direct_extracted_text': 'High tide at six.',
      },
    ],
    metadata: const {
      'parentId': null,
      'childrenIds': ['assistant-1'],
    },
  ),
  ChatMessage(
    id: 'assistant-1',
    role: 'assistant',
    content: 'High tide at six.',
    timestamp: DateTime.utc(2026),
    metadata: const {'parentId': 'user-1', 'childrenIds': <String>[]},
  ),
];

final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

Conversation _chat(
  String id, {
  ChatStorageKind storage = ChatStorageKind.openWebUi,
  List<ChatMessage> messages = const [],
}) {
  final chat = Conversation(
    id: id,
    title: 'Tides',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    messages: messages,
  );
  return id.startsWith('local:')
      ? chat
      : withChatStorageProvenance(chat, storage);
}

/// A chat with a Direct model, kept on this device.
final _onDevice = _chat('direct-chat', storage: ChatStorageKind.directLocal);

/// A picture added to the box for a Direct model.
FileUploadState _directPicture() =>
    _file('chart.png', _picture)
      ..attachedFor = const AttachedFor(AttachmentDestination.device);

final class _Tray extends AttachedFilesNotifier {
  void put(List<FileUploadState> files) => state = files;
}

/// An Open WebUI chat with [messages], and what is stored for it.
Future<
  ({
    ProviderContainer container,
    AppDatabase db,
    List<String> requests,
    List<Object?> bodies,
  })
>
_openWebUi(
  String chatId, {
  List<ChatMessage> messages = const [],
}) async {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  if (!chatId.startsWith('local:')) {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: chatId,
            title: 'Tides',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
  }
  const server = ServerConfig(
    id: 'synthetic-server',
    name: 'Synthetic',
    url: 'https://owui.example',
  );
  final api = ApiService(
    serverConfig: server,
    workerManager: WorkerManager(),
    authToken: 'synthetic-token',
  );
  final network = _NoNetwork();
  api.dio.httpClientAdapter = network;
  final container = ProviderContainer(
    overrides: [
      ...openWebUiStorageOpenOverrides(database: db),
      activeServerProvider.overrideWith((_) async => server),
      authTokenProvider3.overrideWithValue('synthetic-token'),
      apiServiceProvider.overrideWithValue(api),
      isAuthenticatedProvider2.overrideWithValue(true),
      socketServiceProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      selectedModelProvider.overrideWithValue(_server),
      activeConversationProvider.overrideWith(
        () => _Active(_chat(chatId, messages: messages)),
      ),
      attachedFilesProvider.overrideWith(_Tray.new),
      for (final chat in [_chat(chatId, messages: messages), _onDevice])
        loadConversationProvider(conversationScopedId(chat))
            .overrideWith((_) async => chat),
    ],
  );
  addTearDown(container.dispose);
  await container.read(activeServerProvider.future);
  container
      .read(openWebUiCertifiedDatabaseServerProvider.notifier)
      .set(server.id);
  if (messages.isNotEmpty) {
    container.read(chatMessagesProvider.notifier).setMessages(messages);
  }
  return (
    container: container,
    db: db,
    requests: network.asked,
    bodies: network.bodies,
  );
}

Future<void> _refused(
  Future<Object?> send,
  String name, {
  FileRefusalReason reason = FileRefusalReason.attachedForAnotherModel,
}) =>
    check(send).throws<FileRefusalException>(
      (it) => it
          .has((e) => e.refusal, 'refusal')
          .equals(
            FileRefusal(reason, name: name),
          ),
    );

/// The files of the user messages stored in [db].
Future<List<Object?>> _storedFiles(AppDatabase db) async => [
  for (final row in await db.select(db.messages).get())
    if (row.role == 'user') (jsonDecode(row.payload) as Map)['files'],
];

void main() {
  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  // Its id means nothing to the server, which answered without the document
  // and nobody said so (#2396).
  for (final (name, id) in [
    ('notes.txt', 'direct-local:abc'),
    ('report.pdf', 'direct-openrouter-pdf:abc'),
  ]) {
    for (final (way, chatId) in [
      ('a message', 'synthetic-chat'),
      ('a message in a temporary chat', 'local:synthetic'),
      ('a comparison', 'synthetic-chat'),
    ]) {
      test('$way to a server\'s model refuses $name of this device', () async {
        final rig = await _openWebUi(chatId);
        final file = _file(name, id);

        await _refused(
          way == 'a comparison'
              ? durableCompareSend(
                  rig.container,
                  'Read this',
                  [id],
                  models: const [_server, _other],
                  attachmentStates: [file],
                )
              : durableSend(
                  rig.container,
                  'Read this',
                  [id],
                  attachmentStates: [file],
                ),
          name,
        );

        check(rig.container.read(chatMessagesProvider)).isEmpty();
        check(await _storedFiles(rig.db)).isEmpty();
      });
    }
  }

  // A picture's id is its data, which any server takes: one added for a model
  // on this device stood in the box of the chat opened next, and went to that
  // chat's server.
  group('a picture added for a Direct model', () {
    Future<void> open(ProviderContainer container, Conversation chat) async {
      await container.read(_selection.notifier).select(chat);
      check(container.read(activeConversationProvider)?.id).equals(chat.id);
    }

    Future<void> send(ProviderContainer container, {bool compare = false}) =>
        compare
        ? durableCompareSend(
            container,
            'What does it show?',
            [_picture],
            models: const [_server, _other],
          )
        : durableSend(container, 'What does it show?', [_picture]);

    for (final (way, compare) in [('message', false), ('comparison', true)]) {
      test('in another chat goes with no $way to a server', () async {
        final rig = await _openWebUi('synthetic-chat');
        final container = rig.container;
        await open(container, _onDevice);
        final tray = container.read(attachedFilesProvider.notifier) as _Tray;
        tray.put([_directPicture()]);

        await open(container, _chat('synthetic-chat'));
        await _refused(send(container, compare: compare), 'chart.png');

        check(container.read(chatMessagesProvider)).isEmpty();
        check(await _storedFiles(rig.db)).isEmpty();
      });
    }

    test('that was still being read as its chat was left is refused', () async {
      final rig = await _openWebUi('synthetic-chat');
      final container = rig.container;
      await open(container, _onDevice);
      final done = _directPicture();
      (container.read(attachedFilesProvider.notifier) as _Tray)
        .put([
          FileUploadState(
            file: done.file,
            fileName: done.fileName,
            fileSize: done.fileSize,
            progress: 0,
            status: FileUploadStatus.pending,
          ),
        ]);

      await open(container, _chat('synthetic-chat'));
      container
          .read(attachedFilesProvider.notifier)
          .updateFileState(done.file.path, done);
      await _refused(send(container), 'chart.png');
      check(await _storedFiles(rig.db)).isEmpty();
    });

    test('goes with no message of the new chat begun next', () async {
      final rig = await _openWebUi('synthetic-chat');
      final container = rig.container;
      (container.read(attachedFilesProvider.notifier) as _Tray).put([
        _directPicture(),
      ]);

      container.read(activeConversationProvider.notifier).clear();
      await _refused(send(container), 'chart.png');
      check(await _storedFiles(rig.db)).isEmpty();
    });

    // The model was changed in the chat by the person, who sees the picture.
    for (final away in [false, true]) {
      test(
        'still goes in its own chat${away ? ', left and opened again' : ''}',
        () async {
          final rig = await _openWebUi('synthetic-chat');
          final container = rig.container;
          (container.read(attachedFilesProvider.notifier) as _Tray).put([
            _directPicture(),
          ]);
          if (away) {
            await open(container, _onDevice);
            await open(container, _chat('synthetic-chat'));
          }

          await send(container);

          final files = (await _storedFiles(rig.db)).single! as List;
          check((files.single as Map)['url']).equals(_picture);
        },
      );
    }

    test('in another chat refuses an edit that takes it, and nothing is cut',
        () async {
      final asked = [
        _answered.first.copyWith(attachmentIds: [_picture], files: null),
        _answered.last,
      ];
      final rig = await _openWebUi('synthetic-chat', messages: asked);
      final container = rig.container;
      await open(container, _onDevice);
      (container.read(attachedFilesProvider.notifier) as _Tray).put([
        _directPicture(),
      ]);
      await open(container, _chat('synthetic-chat', messages: asked));

      await _refused(
        resendEditedUserMessage(
          container,
          messageId: 'user-1',
          newText: 'And now?',
        ),
        'chart.png',
        reason: FileRefusalReason.notSentWithEdit,
      );
      check(container.read(chatMessagesProvider).map((m) => m.id))
          .deepEquals(['user-1', 'assistant-1']);
    });
  });

  test('a file is on no server by where it was sent, or by its id', () {
    for (final (file, onNone) in [
      ({'source': 'direct_local', 'url': 'attachment-1'}, true),
      ({'source': 'direct_openrouter_pdf', 'url': 'attachment-1'}, true),
      ({'source': 'hermes_desktop_file', 'name': 'tides.pdf'}, true),
      ({'url': 'direct-local:tides'}, true),
      ({'url': 'direct-openrouter-pdf:tides'}, true),
      ({'url': 'hermes-local:tides'}, true),
      ({'url': 'file-1', 'name': 'tides.txt'}, false),
      ({'url': '/api/v1/files/file-1/content'}, false),
      ({'libreChatFileId': 'lc-1', 'name': 'tides.txt'}, false),
      ({'type': 'image', 'url': _picture}, false),
    ]) {
      check(because: '$file', isFileOnNoServer(file)).equals(onNone);
    }
  });

  test('a file on the server, and a picture\'s own data, still go', () async {
    final rig = await _openWebUi('synthetic-chat');

    await durableSend(
      rig.container,
      'Read these',
      ['file-1', _picture],
      attachmentStates: [
        _file('notes.txt', 'file-1'),
        _file('chart.png', _picture),
      ],
    );

    final files = (await _storedFiles(rig.db)).single! as List;
    check(files.map((file) => (file as Map)['url'])).deepEquals([
      'file-1',
      _picture,
    ]);
  });

  test('an edited question whose document is on this device is refused, and '
      'nothing is cut', () async {
    final rig = await _openWebUi(
      'synthetic-chat',
      messages: _answered,
    );

    await _refused(
      resendEditedUserMessage(
        rig.container,
        messageId: 'user-1',
        newText: 'Read this again',
      ),
      'notes.txt',
      reason: FileRefusalReason.notSentWithEdit,
    );

    check(rig.container.read(chatMessagesProvider).map((m) => m.id))
        .deepEquals(['user-1', 'assistant-1']);
    check(await _storedFiles(rig.db)).isEmpty();
  });

  // The server's model answered without the document, and its text went along
  // in the request.
  test('answering again with a server\'s model is refused for a document of '
      'this device, and the answer stays', () async {
    final rig = await _openWebUi('synthetic-chat', messages: _answered);

    await check(
      regenerateHistoricalMessageById(rig.container, 'assistant-1'),
    ).throws<FileRefusalException>(
      (it) => it
          .has((e) => e.refusal, 'refusal')
          .equals(const FileRefusal(FileRefusalReason.notRegenerated)),
    );

    check(rig.requests).not(
      (it) => it.any((path) => path.contains('completions')),
    );
    check(rig.container.read(chatMessagesProvider)).deepEquals(_answered);
  });

  // A temporary chat's request names the files of the whole chat.
  test('a later question to a server\'s model leaves an older document\'s '
      'text on this device', () async {
    final rig = await _openWebUi('local:synthetic', messages: _answered);

    await durableSend(rig.container, 'And tomorrow?', null);

    final request = rig.bodies[rig.requests.indexWhere(
      (path) => path.contains('completions'),
    )]! as Map;
    final file = (request['files'] as List).single as Map;
    check(file['name']).equals('notes.txt');
    check(file.containsKey('direct_extracted_text')).isFalse();
  });

  // LibreChat holds only what was uploaded to it. Its own refusal names no
  // file, and the phone showed nothing of it.
  for (final (name, id) in [
    ('chart.png', _picture),
    ('notes.txt', 'direct-local:abc'),
    ('notes.txt', 'file-1'),
  ]) {
    test('a message to LibreChat refuses $name ($id)', () async {
      final fake = FakeLibreChatServer()..addUser();
      final chat = ScriptedLibreChat(fake);
      final databases = [
        for (var i = 0; i < 3; i++) AppDatabase(NativeDatabase.memory()),
      ];
      for (final db in databases) {
        addTearDown(db.close);
      }
      final lifecycle = ScriptedLifecycle();
      addTearDown(lifecycle.close);
      const server = LibreChatServer(baseUrl: 'https://chat.example.com');
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: databases[0]),
          preferredBackendProvider.overrideWith(_Preferred.new),
          secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
          libreChatHttpAdapterProvider.overrideWithValue(fake),
          libreChatDatabaseProvider.overrideWithValue(databases[1]),
          directLocalDatabaseProvider.overrideWithValue(databases[2]),
          isOnlineProvider.overrideWithValue(true),
          activeConversationProvider.overrideWith(() => _Active(null)),
          isAuthenticatedProvider2.overrideWithValue(false),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(_IdleSyncEngine.new),
          appLifecycleProvider.overrideWithValue(lifecycle),
        ],
      );
      addTearDown(container.dispose);
      final auth = LibreChatAuthService(server, adapter: fake);
      final signedIn = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn;
      auth.close();
      await container
          .read(libreChatAccountsProvider)
          .saveSignedIn(
            server: server,
            session: signedIn.session,
            info: LibreChatServerInfo.fromJson(const {
              'appTitle': 'Harbour home',
              'emailLoginEnabled': true,
              'serverDomain': '',
            }),
          );
      await container.read(libreChatSessionProvider.future);
      final catalog = await container.read(libreChatModelCatalogProvider.future);
      container.read(selectedModelProvider.notifier).set(catalog.single);
      // One uploaded to it goes with the other, and is not the one named.
      container.read(libreChatUploadedFilesProvider.notifier).record({
        'file_id': 'mine',
        'filename': 'mine.txt',
      });

      await _refused(
        durableSend(
          container,
          'Read these',
          ['mine', id],
          attachmentStates: [_file('mine.txt', 'mine'), _file(name, id)],
        ),
        name,
      );

      check(chat.starts).isEmpty();
      check(container.read(chatMessagesProvider)).isEmpty();
    });
  }
}
