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
import 'package:conduit_core/features/chat/services/chat_backup.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kRecoveryMarks, kWrittenHereMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull;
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

  /// The answer of the next request, where it is not whole at once.
  Stream<DirectStreamEvent>? writes;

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
      events:
          writes ??
          Stream.fromIterable(const [
            DirectContentDelta('Noted.'),
            DirectStreamDone(),
          ]),
      cancelToken: CancelToken(),
      done: Future<void>.value(),
    );
  }
}

/// [server] over HTTP, so that what it holds is what a request carried. With
/// [old], one before 0.9: it takes no `user_message`.
final class _Http implements HttpClientAdapter {
  _Http(this.server, {this.old = false});

  final FakeOpenWebUiServer server;
  final bool old;

  /// Every body sent, as JSON.
  final sent = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = options.data;
    if (body != null) sent.add('${options.path} ${jsonEncode(body)}');
    final path = options.uri.path;
    final id = RegExp(r'^/api/v1/chats/([^/]+)$').firstMatch(path)?[1];
    final page = int.tryParse(options.uri.queryParameters['page'] ?? '');
    final post = options.method == 'POST';
    final (Object? answer, int status) = switch (path) {
      '/api/v1/chats/' when !post => (server.getChatList(page: page), 200),
      '/api/chat/completions' =>
        (body as Map).containsKey('user_message') && old
            ? ({'detail': 'user_message is unsupported'}, 400)
            : ({'task_id': 'task', 'status': true}, 200),
      _ when id == 'new' => (
        server.createChat(Map.from((body as Map)['chat'] as Map)),
        200,
      ),
      _ when id != null && post => (
        server.updateChat(id, Map.from((body as Map)['chat'] as Map)),
        200,
      ),
      _ when id != null => (server.getChatById(id), 200),
      _ => (null, 404),
    };
    return ResponseBody.fromString(
      jsonEncode(answer),
      answer == null ? 404 : status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

ApiService _api(FakeOpenWebUiServer server, {_Http? http}) => ApiService(
  serverConfig: const ServerConfig(
    id: 'synthetic-server',
    name: 'Synthetic',
    url: 'https://owui.example',
  ),
  workerManager: WorkerManager(),
  authToken: 'synthetic-token',
)..dio.httpClientAdapter = http ?? _Http(server);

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
        apiServiceProvider.overrideWithValue(_api(server)),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(FakeOpenWebUiServer.user),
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

  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );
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
      check(
        withoutDeviceText(payload(withText: true))! as Map,
      ).deepEquals(payload(withText: false));
      check(
        withoutDeviceText({
          'history': {
            'messages': {'m': payload(withText: true)},
          },
          'messages': [payload(withText: true)],
          'files': [
            {'source': 'hermes_local', 'hermes_extracted_text': _text},
            {'name': 'tides.txt', 'direct_extracted_text': _text},
            {
              'source': 'elsewhere',
              'direct_extracted_text': _text,
              'hermes_extracted_text': 'kept',
            },
          ],
        })! as Map,
      ).deepEquals({
        'history': {
          'messages': {'m': payload(withText: false)},
        },
        'messages': [payload(withText: false)],
        'files': [
          {'source': 'hermes_local'},
          {'name': 'tides.txt'},
          {'source': 'elsewhere', 'hermes_extracted_text': 'kept'},
        ],
      });
      final others = {
        'params': {'direct_extracted_text': 'kept'},
        'files': [
          {'source': 'elsewhere', 'hermes_extracted_text': 'kept'},
        ],
        'history': {
          'messages': {
            'direct_extracted_text': {'id': 'direct_extracted_text'},
            'openrouterFileAnnotationsV1': {'content': 'Hello'},
          },
        },
      };
      check(withoutDeviceText(others)).identicalTo(others);
    });

    // The command somebody is asked to allow is theirs: a server with the chat
    // has what it had before, its beginning or what Hermes says of it.
    test('has no more of a Hermes approval than its beginning', () {
      Map<String, dynamic> message(Map<String, dynamic> approval) => {
        'id': 'm',
        'metadata': {
          'transport': 'hermesRun',
          'hermesApproval': {
            'state': 'pending',
            'approvalId': 'p',
            'runId': 'r',
            ...approval,
          },
        },
      };
      final command = 'rm -r shed/${'x' * 2000}';
      final name = '/srv/${'y' * 2000}';
      for (final (here, sent) in [
        (
          {'summary': command, 'summaryHidden': 7},
          {'summary': '${command.substring(0, 511)}…', 'summaryCut': true},
        ),
        (
          {'summary': 'Delete\n\nrm -r shed', 'reason': 'Delete'},
          {'summary': 'Delete', 'summaryCut': true},
        ),
        (
          {'summary': '$name\n\nA risk.', 'subject': name},
          {
            'summary': '${name.substring(0, 511)}…',
            'subject': '${name.substring(0, 239)}…',
            'summaryCut': true,
          },
        ),
      ]) {
        final out = withoutDeviceOwn(message(here))! as Map<String, dynamic>;
        check(out).deepEquals(message(sent));
        check(withoutDeviceOwn(out)).identicalTo(out);
        // This device keeps its own, whichever way a copy comes back.
        final back = {...message(sent)};
        (back['metadata'] as Map)['hermesApproval']['state'] = 'approved';
        final expected = message({...here, 'state': 'approved'});
        for (final fromServer in [false, true]) {
          check(
            withStoredDeviceText(
              back,
              jsonEncode(message(here)),
              fromServer: fromServer,
            ),
          ).deepEquals(expected);
        }
      }
      final short = message({'summary': 'rm -r shed'});
      check(withoutDeviceOwn(short)).identicalTo(short);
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

      // Nothing says which file these are.
      check(
        withStoredDeviceText(
          {
            'files': [
              {'name': 'other.txt'},
            ],
          },
          jsonEncode({
            'files': [
              {'name': 'tides.txt', 'direct_extracted_text': _text},
            ],
          }),
        )['files'],
      ).isA<List>().deepEquals([
        {'name': 'other.txt'},
      ]);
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

  // Another device takes an answer with the mark for one of its own that was cut
  // off, and ends it.
  test('a new chat goes up while its answer is written without what this device '
      'notes of it, and stays running elsewhere', () async {
    final device = _Device(server);
    final writes = StreamController<DirectStreamEvent>();
    device.provider.writes = writes.stream;
    now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final asked = device.ask('When is the tide?');
    writes.add(const DirectContentDelta('At'));
    await pumpEventQueue();
    await device.engine.drainNow();
    final id = (server.getChatList(page: 1).single as Map)['id'] as String;
    check(await device.stored(id)).contains(kWrittenHereMetadataKey);
    check(onServer(id)).contains('When is the tide?');
    check(onServer(id)).not((it) => it.contains('Here'));

    final other = _Device(server);
    await other.openPulled(id);
    check(
      other.container.read(chatMessagesProvider).last.isStreaming,
    ).isTrue();

    writes.add(const DirectStreamDone());
    await writes.close();
    await asked;
  });

  test('no way up carries what a device notes of its answers', () async {
    final http = _Http(server);
    final api = _api(server, http: http);
    Map<String, dynamic> answer() => {
      ..._message('a', 'assistant', 'At six.', parent: 'q'),
      'metadata': {
        'transport': 'direct',
        for (final mark in kRecoveryMarks) mark: true,
      },
    };
    Map<String, dynamic> chat() => {
      ..._blob([
        _message('q', 'user', 'When is the tide?', children: ['a']),
        answer(),
      ]),
      'messages': [answer()],
    };
    final import = prepareChatImport(
      utf8.encode(jsonEncode([{'id': 'c', 'title': 'Tides', 'chat': chat()}])),
    );
    String first() =>
        (server.getChatList(page: 1).first as Map)['id'] as String;
    final ways = <String, Future<Object?> Function()>{
      'a new chat': () => api.createChatRaw(chat()),
      'an update': () => api.updateChatRaw(first(), chat()),
      'a message alone': () => api.updateChatRaw(first(), {
        'history': {
          'messages': {'a': answer()},
        },
      }),
      'an inline new chat': () => api.createConversation(
        title: 'Tides',
        messages: [
          ChatMessage(
            id: 'a',
            role: 'assistant',
            content: 'At six.',
            timestamp: DateTime(2026),
            metadata: (answer()['metadata'] as Map).cast(),
          ),
        ],
      ),
      'any request': () => api.dio.post('/api/v1/any', data: {'chat': chat()}),
      'an import': () async => http.sent.add(utf8.decode(import.body)),
    };
    for (final MapEntry(key: way, value: go) in ways.entries) {
      http.sent.clear();
      await go().then<void>((_) {}, onError: (Object _) {});
      check(because: way, http.sent).isNotEmpty();
      for (final mark in kRecoveryMarks) {
        check(because: '$way, $mark', http.sent.join()).not((it) => it.contains(mark));
      }
      check(because: way, http.sent.join()).contains('At six.');
    }
  });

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

  // A server before 0.9 has the question and its chat posted first.
  for (final old in [false, true]) {
    test('a question sent to ${old ? 'a server before 0.9' : 'a server'} '
        'leaves the text here', () async {
      server.seedChat(
        id: 'chat-1',
        blob: _blob([_message('u0', 'user', 'Hello')]),
        createdAt: 6000,
        updatedAt: 6000,
      );
      final http = _Http(server, old: old);

      await _api(server, http: http).sendMessageSession(
        messages: const [
          {'role': 'user', 'content': 'Read this'},
        ],
        model: 'server-model',
        conversationId: 'chat-1',
        responseMessageId: 'a1',
        parentId: 'u0',
        userMessage: {
          ..._message('u1', 'user', 'Read this', parent: 'u0', files: [_entry()]),
          'metadata': {
            'openrouterFileAnnotationsV1': {'content': _text},
          },
        },
      );

      check(http.sent.where((body) => body.startsWith('/api/v1/chats/chat-1')))
          .length
          .equals(old ? 1 : 0);
      check(http.sent.where((body) => body.contains('tides.txt'))).isNotEmpty();
      check(http.sent).every((it) => it.not((it) => it.contains(_text)));
    });
  }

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

  test('a server\'s copy on screen keeps an old Hermes document\'s text and a '
      'PDF\'s reading', () async {
    final shown = [
      ChatMessage(
        id: 'u0',
        role: 'user',
        content: 'Read this',
        timestamp: DateTime.utc(2026),
        files: const [
          {'source': 'hermes_local', 'id': 'h1', 'hermes_extracted_text': _text},
        ],
      ),
      ChatMessage(
        id: 'a0',
        role: 'assistant',
        content: 'Noted.',
        timestamp: DateTime.utc(2026),
        metadata: const {
          'openrouterFileAnnotationsV1': {'content': _text},
        },
      ),
    ];
    final chat = Conversation(
      id: 'chat-1',
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: shown,
    );
    final container = _Device(server, open: chat).container;
    container.listen(chatMessagesProvider, (_, _) {});
    container.read(chatMessagesProvider.notifier).setMessages(shown);
    final copy = chat.copyWith(
      messages: [
        shown.first.copyWith(
          files: const [
            {'source': 'hermes_local', 'id': 'h1'},
          ],
        ),
        shown.last.copyWith(content: 'Noted, elsewhere.', metadata: null),
      ],
    );

    container.read(activeConversationProvider.notifier).set(copy);
    await pumpEventQueue();

    final now = container.read(chatMessagesProvider);
    check(now.last.content).equals('Noted, elsewhere.');
    check(now.first.files!.single['hermes_extracted_text']).equals(_text);
    check(now.last.metadata!['openrouterFileAnnotationsV1'])
        .isA<Map>()
        .deepEquals({'content': _text});

    // Another chat, whose messages have the same ids, gets none of it.
    container
        .read(activeConversationProvider.notifier)
        .set(copy.copyWith(id: 'chat-2'));
    await pumpEventQueue();

    final other = container.read(chatMessagesProvider);
    check(other.last.content).equals('Noted, elsewhere.');
    check(other.first.files!.single).deepEquals({
      'source': 'hermes_local',
      'id': 'h1',
    });
    check(other.last.metadata ?? const {})
        .not((it) => it.containsKey('openrouterFileAnnotationsV1'));
  });

  // The save keeps no reading of a PDF; the next question was refused for it.
  test('a saved temporary chat with a PDF goes on without it, and answering '
      'the PDF\'s own question again is refused', () async {
    const pdf = 'direct-openrouter-pdf:tides';
    final saved = await _api(server).createConversation(
      title: 'Tides',
      messages: [
        ChatMessage(
          id: 'u0',
          role: 'user',
          content: 'Read this',
          timestamp: DateTime.utc(2026),
          attachmentIds: const [pdf],
          files: const [
            {
              'type': 'file',
              'source': 'direct_openrouter_pdf',
              'url': pdf,
              'name': 'tides.pdf',
            },
          ],
        ),
        ChatMessage(
          id: 'a0',
          role: 'assistant',
          content: 'High tide at six.',
          timestamp: DateTime.utc(2026),
        ),
      ],
    );
    final device = _Device(server);
    await device.openPulled(saved.id);

    // Regenerate, on the PDF's own question.
    await check(
      regenerateHistoricalMessageById(device.container, 'a0'),
    ).throws<FileRefusalException>(
      (it) => it
          .has((e) => e.refusal.reason, 'reason')
          .equals(FileRefusalReason.notRegenerated),
    );
    check(device.provider.requests).isEmpty();
    final answer = device.container.read(chatMessagesProvider).last;
    check(answer.content).equals('High tide at six.');
    check(answer.versions).isEmpty();

    await device.openPulled(saved.id);
    await device.ask('And tomorrow?');
    check(device.provider.requests).length.equals(1);
    check(device.provider.asked)
      ..contains(kDirectOmittedAttachmentsReplayText)
      ..contains('And tomorrow?');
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

  test('a branch that was here first gets the text once the chat it was made '
      'of is here, and keeps its own over that one', () async {
    final device = _Device(server);
    void branchAt(int at) => server.seedChat(
      id: 'chat-2',
      blob: {
        ..._blob([
          _message('u0', 'user', 'Read this', files: [_entry(text: null)]),
        ]),
        'title': 'Tides at $at',
        'originalChatId': 'chat-1',
      },
      createdAt: 6000,
      updatedAt: at,
    );
    branchAt(6000);
    await device.engine.pullChatNow('chat-2');
    server.seedChat(
      id: 'chat-1',
      blob: _blob([
        _message('u0', 'user', 'Read this', files: [_entry()]),
      ]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    await device.engine.pullChatNow('chat-1');
    check(await device.stored('chat-2')).not((it) => it.contains(_text));

    branchAt(7000);
    await device.engine.pullChatNow('chat-2');

    check(await device.stored('chat-2')).contains(_text);

    final own = (await device.stored('chat-2')).replaceAll(_text, 'Low tide.');
    await (device.db.update(device.db.messages)
          ..where((t) => t.chatId.equals('chat-2')))
        .write(MessagesCompanion(payload: Value(own)));
    branchAt(8000);
    await device.engine.pullChatNow('chat-2');

    check(await device.stored('chat-2'))
      ..contains('Low tide.')
      ..not((it) => it.contains(_text));
  });

  // Regenerate gives an answer a new reading of its PDF, or none, under the
  // same id. The chat it was made of still has the old one.
  test('a branch\'s own reading of a PDF, or none, stays over a pull',
      () async {
    final device = _Device(server);
    Map<String, dynamic> answer(String id, [String? reading]) => {
      ..._message(id, 'assistant', 'Noted.'),
      'metadata': {
        'modelName': 'One',
        if (reading != null) 'openrouterFileAnnotationsV1': {'content': reading},
      },
    };
    void onServerAt(int at) => server.seedChat(
      id: 'chat-2',
      blob: {
        ..._blob([answer('a0'), answer('a1')]),
        'title': 'Tides at $at',
        'originalChatId': 'chat-1',
      },
      createdAt: 6000,
      updatedAt: at,
    );
    server.seedChat(
      id: 'chat-1',
      blob: _blob([answer('a0', 'old'), answer('a1', 'old')]),
      createdAt: 6000,
      updatedAt: 6000,
    );
    await device.engine.pullChatNow('chat-1');
    onServerAt(7000);
    await device.engine.pullChatNow('chat-2');

    Future<Map<String, Object?>> readings() async => {
      for (final row in await device.db.messagesDao.getForChat('chat-2'))
        row.id: ((jsonDecode(row.payload) as Map)['metadata']
            as Map)['openrouterFileAnnotationsV1'],
    };
    check(await readings()).deepEquals({
      'a0': {'content': 'old'},
      'a1': {'content': 'old'},
    });
    for (final (id, reading) in [('a0', 'new'), ('a1', null)]) {
      await (device.db.update(device.db.messages)
            ..where((t) => t.chatId.equals('chat-2') & t.id.equals(id)))
          .write(
            MessagesCompanion(payload: Value(jsonEncode(answer(id, reading)))),
          );
    }

    onServerAt(8000);
    await device.engine.pullChatNow('chat-2');

    check((await device.db.chatsDao.getChat('chat-2'))!.title)
        .equals('Tides at 8000');
    check(await readings()).deepEquals({
      'a0': {'content': 'new'},
      'a1': null,
    });
  });
}
