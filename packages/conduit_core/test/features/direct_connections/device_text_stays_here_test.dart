import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/database/mappers/device_text.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _text = 'High tide at six.';
const _id = 'direct-local:tides';

final class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

final class _Profiles extends DirectConnectionProfilesController {
  _Profiles(this.profile);

  final DirectConnectionProfile profile;

  @override
  Future<List<DirectConnectionProfile>> build() async => [profile];
}

/// Answers each question at once, and keeps what it was asked.
final class _Provider implements DirectProviderAdapter {
  final requests = <DirectCompletionRequest>[];

  /// The words of the last request.
  String get asked => [
    for (final message in requests.last.messages)
      for (final part in message.parts.whereType<DirectTextPart>()) part.text,
  ].join('\n');

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(DirectConnectionProfile _) async =>
      const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile _) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    requests.add(request);
    return DirectCompletionRun(
      id: 'run-${requests.length}',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: Stream.fromIterable(const [
        DirectContentDelta('Noted.'),
        DirectStreamDone(),
      ]),
      cancelToken: CancelToken(),
      done: Future<void>.value(),
    );
  }
}

/// A device with a Direct model, its account on [server].
final class _Device {
  _Device(this.server, {Conversation? open}) {
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(_profile, [
      DirectRemoteModel(id: 'model-one'),
    ]).single;
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(local),
        syncApiClientProvider.overrideWithValue(FakeSyncApiClient(server)),
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: const ServerConfig(
              id: 'synthetic-server',
              name: 'Synthetic',
              url: 'https://owui.example',
            ),
            workerManager: WorkerManager(),
          ),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        isOnlineProvider.overrideWithValue(true),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(model),
        activeConversationProvider.overrideWith(() => _Active(open)),
        directConnectionProfilesProvider.overrideWith(
          () => _Profiles(_profile),
        ),
        directModelRegistryProvider.overrideWithValue(registry),
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([provider]),
        ),
        directDeviceTrustKeyProvider.overrideWith(
          (ref) async => List<int>.filled(32, 7),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
      await local.close();
    });
  }

  static final _profile = DirectConnectionProfile(
    id: 'profile-one',
    name: 'Local provider',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://localhost:11434',
  );

  final FakeOpenWebUiServer server;
  final AppDatabase db = AppDatabase(NativeDatabase.memory());
  final AppDatabase local = AppDatabase(NativeDatabase.memory());
  final provider = _Provider();
  late final ProviderContainer container;

  SyncEngine get engine => container.read(syncEngineProvider.notifier);

  Future<void> ask(String text, [FileUploadState? file]) => durableSend(
    container,
    text,
    file == null ? null : [file.fileId!],
    attachmentStates: [?file],
  );

  /// Opens chat [id] again, as it is stored once it was pulled.
  Future<void> openPulled(String id) async {
    final pulled = (await engine.pullChatNow(id))!;
    container.read(activeConversationProvider.notifier).set(pulled);
    container.read(chatMessagesProvider.notifier).setMessages(pulled.messages);
  }

  Future<String> stored(String chatId) async => [
    for (final row in await db.messagesDao.getForChat(chatId)) row.payload,
  ].join('\n');
}

Map<String, dynamic> _message(
  String id,
  String role,
  String content, {
  String? parent,
  List<String> children = const [],
  List<Map<String, dynamic>>? files,
}) => {
  'id': id,
  'parentId': parent,
  'childrenIds': children,
  'role': role,
  'content': content,
  'timestamp': 1,
  if (role == 'assistant') 'done': true,
  'files': ?files,
};

Map<String, dynamic> _blob(List<Map<String, dynamic>> messages) => {
  'title': 'Tides',
  'models': <String>[],
  'history': {
    'currentId': messages.last['id'],
    'messages': {for (final message in messages) message['id']: message},
  },
};

/// A document's entry, with its text or as a server has it.
Map<String, dynamic> _entry({String? text = _text}) => {
  'type': 'file',
  'source': 'direct_local',
  'id': 'ddoc_1',
  'url': _id,
  'name': 'tides.txt',
  'direct_extracted_text': ?text,
};

void main() {
  late FakeOpenWebUiServer server;
  late int now;

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    now = 7000;
    server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
  });
  tearDown(PreferencesStore.debugReset);

  Future<FileUploadState> document() async {
    final directory = await Directory.systemTemp.createTemp('conduit_text_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/tides.txt');
    await file.writeAsString(_text);
    return FileUploadState(
      file: file,
      fileName: 'tides.txt',
      fileSize: _text.length,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: _id,
      isImage: false,
    );
  }

  String onServer(String id) => jsonEncode(server.getChatById(id));

  group('a payload', () {
    final read = {'hash': 'h', 'signature': 's'};
    Map<String, dynamic> payload({required bool withText}) => {
      'id': 'm',
      'files': [
        _entry(text: withText ? _text : null),
        {'type': 'image', 'url': 'data:image/png;base64,AQID'},
      ],
      'metadata': {
        'modelName': 'One',
        if (withText) 'openrouterFileAnnotationsV1': read,
      },
    };

    test('loses its text, wherever it is, and nothing else', () {
      check(withoutDeviceText(payload(withText: true)))
          .deepEquals(payload(withText: false));
      check(
        withoutDeviceText({
          'history': {
            'messages': {'m': payload(withText: true)},
          },
          'messages': [payload(withText: true)],
          'files': [
            {'source': 'hermes_local', 'hermes_extracted_text': _text},
          ],
        }),
      ).deepEquals({
        'history': {
          'messages': {'m': payload(withText: false)},
        },
        'messages': [payload(withText: false)],
        'files': [
          {'source': 'hermes_local'},
        ],
      });
      final clean = payload(withText: false);
      check(withoutDeviceText(clean)).identicalTo(clean);
    });

    test('gets it back from the stored one', () {
      final stored = jsonEncode(payload(withText: true));
      check(
        withStoredDeviceText(
          payload(withText: false),
          stored,
          fromServer: true,
        ),
      ).deepEquals(payload(withText: true));
      // One made here leaves a PDF's reading out on purpose.
      check(
        withStoredDeviceText(payload(withText: false), stored)['metadata'],
      ).isA<Map>().deepEquals({'modelName': 'One'});
    });

    test('gets none of another file, and keeps its own', () {
      final stored = jsonEncode({
        'files': [_entry()],
      });
      Object? textOf(Map<String, dynamic> file) =>
          ((withStoredDeviceText({
                    'files': [file],
                  }, stored)['files']
                  as List)
              .single as Map)['direct_extracted_text'];
      check(textOf(_entry(text: null))).equals(_text);
      check(textOf({..._entry(text: null), 'url': 'direct-local:other'}))
          .isNull();
      check(textOf(_entry(text: 'Low tide.'))).equals('Low tide.');
    });
  });

  // The question the server would have answered without the document.
  for (final (what, isNew) in [
    ('a chat on the server', false),
    ('a new chat, adopted under its server id', true),
  ]) {
    test('$what: a later Direct question still has the document, which the '
        'server never got', () async {
      const seeded = 'chat-1';
      if (!isNew) {
        server.seedChat(
          id: seeded,
          blob: _blob([
            _message('u0', 'user', 'Hello', children: ['a0']),
            _message('a0', 'assistant', 'Hello.', parent: 'u0'),
          ]),
          createdAt: 6000,
          updatedAt: 6000,
        );
      }
      final device = _Device(server);
      if (!isNew) await device.openPulled(seeded);

      await device.ask('Read this', await document());
      check(device.provider.asked).contains(_text);
      await device.engine.drainNow();

      final id = isNew
          ? server.getChatList().single['id'] as String
          : seeded;
      check(onServer(id)).contains('tides.txt');
      check(onServer(id)).not((it) => it.contains(_text));

      // Changed elsewhere, so that the pull replaces the rows here.
      now = 8000;
      final copy = server.getChatById(id)!['chat'] as Map<String, dynamic>;
      server.updateChat(id, {...copy, 'title': 'Tides, renamed'});
      await device.openPulled(id);
      check(
        (await device.db.chatsDao.getChat(id))!.serverUpdatedAt,
      ).equals(8000);
      check(await device.stored(id)).contains(_text);

      await device.ask('And tomorrow?');
      check(device.provider.requests).length.equals(2);
      check(device.provider.asked).contains(_text);
      await device.engine.drainNow();
      check(onServer(id)).contains('And tomorrow?');
      check(onServer(id)).not((it) => it.contains(_text));
    });
  }

  test('a chat changed elsewhere before its message went out keeps the text '
      'here', () async {
    server.seedChat(
      id: 'chat-1',
      blob: _blob([_message('u0', 'user', 'Hello')]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    final device = _Device(server);
    await device.openPulled('chat-1');
    await device.ask('Read this', await document());
    // The first question again, answered on another device.
    server.updateChat(
      'chat-1',
      _blob([
        _message('u0', 'user', 'Hello', children: ['a9']),
        _message('a9', 'assistant', 'From elsewhere.', parent: 'u0'),
      ]),
    );

    await device.engine.pullChatNow('chat-1');
    await device.engine.drainNow();

    check(await device.stored('chat-1'))
      ..contains('From elsewhere.')
      ..contains(_text);
    check(onServer('chat-1'))
      ..contains('tides.txt')
      ..not((it) => it.contains(_text));
  });

  test('a request\'s question leaves the text here too', () {
    final request = ApiService(
      serverConfig: const ServerConfig(
        id: 'synthetic-server',
        name: 'Synthetic',
        url: 'https://owui.example',
      ),
      workerManager: WorkerManager(),
    ).buildChatCompletionPayloadForTest(
      messages: const [],
      model: 'server-model',
      messageId: 'a1',
      sessionId: 'session',
      conversationId: 'chat-1',
      userMessage: _message('u0', 'user', 'Read this', files: [_entry()]),
    );

    check(jsonEncode(request['user_message']))
      ..contains('tides.txt')
      ..not((it) => it.contains(_text));
  });

  // Some recoveries show the server's copy before it is stored.
  test('an open chat shown from the server\'s copy keeps the text', () async {
    server.seedChat(
      id: 'chat-1',
      blob: _blob([_message('u0', 'user', 'Hello')]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    final device = _Device(server);
    await device.openPulled('chat-1');
    await device.ask('Read this', await document());
    final shown = device.container.read(chatMessagesProvider);
    final copy = [
      for (final message in shown)
        message.copyWith(
          content: '${message.content} ',
          files: message.files == null
              ? null
              : [
                  for (final file in message.files!)
                    {...file}..remove('direct_extracted_text'),
                ],
        ),
    ];

    final open = device.container.read(activeConversationProvider)!;
    device.container
        .read(activeConversationProvider.notifier)
        .set(open.copyWith(messages: copy));
    await pumpEventQueue();
    check(device.container.read(chatMessagesProvider).last.content)
        .equals(copy.last.content);

    await device.ask('And tomorrow?');
    check(device.provider.asked).contains(_text);
  });

  test('a temporary chat\'s text waits for its first pull', () async {
    final device = _Device(server);
    await device.db.chatsDao.upsertEnvelopeStub(
      id: 'chat-1',
      title: 'Tides',
      createdAt: 6000,
      updatedAt: 6000,
    );
    await device.db.messagesDao.keepDeviceText('chat-1', [
      MessageRowData(
        id: 'u0',
        chatId: 'chat-1',
        role: 'user',
        content: 'Read this',
        createdAt: 1,
        orderIndex: 0,
        payload: _message('u0', 'user', 'Read this', files: [_entry()]),
      ),
    ]);
    server.seedChat(
      id: 'chat-1',
      blob: _blob([
        _message('u0', 'user', 'Read this', files: [_entry(text: null)]),
      ]),
      createdAt: 6000,
      updatedAt: 6000,
    );

    await device.engine.pullChatNow('chat-1');

    check(await device.stored('chat-1')).contains(_text);
  });

  // From before the text stayed here: kept, and not sent again.
  test('text that comes with a chat not stored here is kept, and nothing is '
      'sent for it', () async {
    server.seedChat(
      id: 'chat-1',
      blob: _blob([
        _message('u0', 'user', 'Read this', files: [_entry()]),
      ]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    final device = _Device(server);

    await device.engine.pullChatNow('chat-1');
    await device.engine.drainNow();

    check(await device.stored('chat-1')).contains(_text);
    check(await device.db.select(device.db.outboxOps).get()).isEmpty();
    check(server.getChatById('chat-1')!['updated_at']).equals(6000);
    check(onServer('chat-1')).contains(_text);
  });

  test('a branch has the text of the chat it was made of', () async {
    final device = _Device(server);
    server.seedChat(
      id: 'chat-1',
      blob: _blob([
        _message('u0', 'user', 'Read this', files: [_entry()]),
      ]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    await device.engine.pullChatNow('chat-1');
    server.seedChat(
      id: 'chat-2',
      blob: {
        ..._blob([
          _message('u0', 'user', 'Read this', files: [_entry(text: null)]),
        ]),
        'originalChatId': 'chat-1',
      },
      createdAt: 7000,
      updatedAt: 7000,
    );

    await device.engine.pullChatNow('chat-2');

    check(await device.stored('chat-2')).contains(_text);
  });
}
