import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kMessageServerUnfinishedMetadataKey,
        kMessageUnfinishedAnswersMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart' show appLifecycleProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _asked = 'When is low tide?';
const _whole = 'Low tide is at noon.';
const _here = 'https://hermes.example';

/// What the connection signs in with.
const _secret = 'invented-token-0417';

HermesConfig _config(String url, {bool gateway = false}) => HermesConfig(
  enabled: true,
  baseUrl: url,
  apiKey: 'key',
  sessionKey: 'memory',
  mode: gateway
      ? HermesBackendMode.desktopGateway
      : HermesBackendMode.responsesApi,
  desktopAuthKind: HermesDesktopAuthKind.legacyToken,
  desktopCredentials: HermesDesktopCredentials(legacyToken: _secret),
);

final class _Config extends HermesConfigController {
  _Config(this.config);

  final HermesConfig config;

  @override
  HermesConfig build() => config;

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  Future<void> waitForSecretsHydration() async {}

  @override
  String documentTrustPrincipalId() => 'principal-1';
}

final class _OpenDatabase extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

/// The connection's client, which can be another while the app runs.
final _client = NotifierProvider<_Client, HermesBackendService?>(_Client.new);

final class _Client extends Notifier<HermesBackendService?> {
  @override
  HermesBackendService? build() => null;

  void use(HermesBackendService client) => state = client;
}

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool online) => state = online;
}

/// Counts what is sent up.
final class _Sync extends SyncEngine {
  var uploads = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => const Stream.empty();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async =>
      uploads++;
}

/// A Hermes whose turn says "Low tide " and goes on. Asked later, it answers with
/// each of [later] in turn, an error thrown; the last one stays.
abstract interface class _Hermes implements HermesBackendService {
  StreamController<HermesRunEvent> get events;
  List<Object> get later;
  int get asked;
}

Object _next(List<Object> later) {
  final answer = later.length > 1 ? later.removeAt(0) : later.single;
  if (answer is Exception || answer is Error) throw answer;
  return answer;
}

final class _Api extends HermesApiService implements _Hermes {
  _Api(this.later, {String url = _here})
    : super(config: _config(url), dio: Dio());

  @override
  final events = StreamController<HermesRunEvent>();
  @override
  final List<Object> later;
  @override
  var asked = 0;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-1';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async => creates;

  /// The run that a message sent now becomes. It goes on for good.
  String creates = 'run-1';

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => events.stream;

  final stopped = <String>[];

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      stopped.add(runId);

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    if (runId == 'run-2') return {'id': runId, 'status': 'running'};
    check(runId).equals('run-1');
    asked++;
    return _next(later) as Map<String, dynamic>;
  }
}

final class _Gateway extends Fake
    implements _Hermes, HermesDesktopTurnService, HermesSessionPrompts {
  _Gateway(this.later);

  /// What the session waits on.
  List<HermesPendingDesktopDecision> waiting = const [];
  final _changes = StreamController<String>.broadcast();

  @override
  Stream<String> get transcriptChanges => _changes.stream;

  @override
  Future<List<HermesPendingDesktopDecision>> pendingDecisionsForSession(
    String storedId,
  ) async => waiting;

  @override
  final config = _config(_here, gateway: true);

  @override
  final events = StreamController<HermesRunEvent>();
  @override
  final List<Object> later;
  @override
  var asked = 0;

  /// The newest row that the session had before the question.
  int? newest = 3;

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async {
    created++;
    return 'session-1';
  }

  /// How many sessions were made, and what was sent to which.
  var created = 0;
  final sent = <(String, String?)>[];

  @override
  void close() {}

  final interrupted = <String>[];

  @override
  Future<void> interrupt(String storedId) async => interrupted.add(storedId);

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    sent.add(((input as HermesTextChatInput).text, sessionId));
    return HermesResponseStream(
      events: events.stream,
      sessionId: 'session-1',
      newestRowBefore: Future.value(newest),
    );
  }

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async {
    check(id).equals('session-1');
    asked++;
    return _next(later) as List<Map<String, dynamic>>;
  }

  @override
  HermesDesktopTurnState turnStateFor(String storedId) => later.length > 1
      ? HermesDesktopTurnState.running
      : HermesDesktopTurnState.idle;
}

const _running = <String, dynamic>{'id': 'run-1', 'status': 'running'};
const _done = <String, dynamic>{
  'id': 'run-1',
  'status': 'completed',
  'output': _whole,
};

/// Open WebUI, which has no task for the chat and [copy] of it.
final class _Web implements HttpClientAdapter {
  _Web(this.copy);

  final Map<String, Object?> copy;
  var taskReads = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final Object body;
    if (options.path == '/api/v1/chats/chat-1') {
      body = copy;
    } else {
      if (options.path.contains('chat-1')) taskReads++;
      body = {'run_ids': <Object?>[], 'task_ids': <Object?>[]};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

/// The session's rows: another client asked the same before, up to row 3.
List<Map<String, dynamic>> _rows({required bool ended}) => [
  {'id': 2, 'role': 'user', 'content': _asked},
  {'id': 3, 'role': 'assistant', 'content': 'Ask me later.'},
  {'id': 4, 'role': 'user', 'content': _asked},
  {
    'id': 5,
    'role': 'assistant',
    'content': 'I look it up.',
    'tool_calls': [
      {
        'id': 'call-1',
        'function': {'name': 'look_up', 'arguments': '{"with":"$_secret"}'},
      },
    ],
  },
  {
    'id': 6,
    'role': 'tool',
    'tool_call_id': 'call-1',
    'content': 'noon, read with $_secret',
  },
  if (ended) {'id': 7, 'role': 'assistant', 'content': _whole},
];

void main() {
  late AppDatabase database;
  late Object session;
  late _Sync sync;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    database = AppDatabase(NativeDatabase.memory());
    session = Object();
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });

  ProviderContainer start(
    HermesBackendService hermes, {
    List<Override> more = const [],
    ApiService? api,
  }) {
    sync = _Sync();
    final engine = sync;
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabase.new),
        appDatabaseProvider.overrideWithValue(database),
        openWebUiAuthSessionEpochProvider.overrideWithValue(session),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        syncEngineProvider.overrideWith(() => engine),
        hermesConfigProvider.overrideWith(() => _Config(hermes.config)),
        hermesApiServiceProvider.overrideWith(
          (ref) => ref.watch(_client) ?? hermes,
        ),
        ...more,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  final question = ChatMessage(
    id: 'question',
    role: 'user',
    content: _asked,
    timestamp: DateTime.utc(2026, 12, 31),
    metadata: const {'childrenIds': ['answer']},
  );
  final placeholder = ChatMessage(
    id: 'answer',
    role: 'assistant',
    content: '',
    timestamp: DateTime.utc(2026, 12, 31),
    isStreaming: true,
    model: 'hermes:agent:pier',
    metadata: const {
      'transport': kHermesTransport,
      'parentId': 'question',
      'modelName': 'Pier',
    },
  );
  Conversation chat(
    List<ChatMessage> messages, {
    String id = 'chat-1',
  }) => withChatStorageProvenance(
    Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026, 12, 31),
      updatedAt: DateTime.utc(2026, 12, 31),
      messages: messages,
    ),
    ChatStorageKind.openWebUi,
  );

  /// [open] as a chat of Hermes's own list.
  Conversation hermesChat(Conversation open) => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_session-1',
      title: open.title,
      createdAt: open.createdAt,
      updatedAt: open.updatedAt,
      messages: open.messages,
      metadata: const {'backend': 'hermes', 'hermesSessionId': 'session-1'},
    ),
  );

  Future<({String content, bool done, bool note, Map<String, dynamic> payload})>
  stored() async {
    final row = (await database.messagesDao.getMessage('chat-1', 'answer'))!;
    final payload = jsonDecode(row.payload) as Map<String, dynamic>;
    return (
      content: row.content,
      done: payload['done'] == true,
      note: payload['error'] != null,
      payload: payload,
    );
  }

  /// What goes up of the chat.
  Future<String> upload() async => jsonEncode(
    ChatBlobMapper.rowsToBlob(
      chatRowsFromDb(
        (await database.chatsDao.getChat('chat-1'))!,
        await database.messagesDao.getForChat('chat-1'),
      ),
    ),
  );

  /// The chat as it opens again.
  Future<Conversation> reopened() async {
    final half = await stored();
    return chat([
      question,
      placeholder.copyWith(
        content: half.content,
        metadata: half.payload['metadata'] as Map<String, dynamic>,
      ),
    ]);
  }

  Future<int> open() async =>
      (await database.syncMetaDao.openHermesTurns()).length;

  /// The chat as it is stored with the question asked: the answer's row.
  Future<MessageRow> seeded({String chatId = 'chat-1'}) async {
    await database.chatsDao.upsertLocalOnlyChat(
      rows: ChatBlobMapper.blobToRows(
        blob: {
          'title': 'Tides',
          'history': {
            'currentId': 'answer',
            'messages': {
              'question': {
                'id': 'question',
                'parentId': null,
                'childrenIds': ['answer'],
                'role': 'user',
                'content': _asked,
                'timestamp': 1,
              },
              'answer': {
                'id': 'answer',
                'parentId': 'question',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': '',
                'timestamp': 1,
              },
            },
          },
        },
        chatId: chatId,
        title: 'Tides',
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    return (await database.messagesDao.getMessage(chatId, 'answer'))!;
  }

  /// The app with [hermes] in the middle of the answer.
  Future<ProviderContainer> answering(
    _Hermes hermes, {
    bool native = false,
  }) async {
    final app = start(
      hermes,
      more: [isOnlineProvider.overrideWith((ref) => ref.watch(_online))],
    );
    final open = chat([question, placeholder]);
    app
        .read(activeConversationProvider.notifier)
        .set(native ? hermesChat(open) : open);
    app.read(chatMessagesProvider.notifier).setMessages([question, placeholder]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: placeholder.id,
        assistantSeed: placeholder,
        input: _asked,
        existingMessages: const [],
      ),
    );
    await pumpEventQueue();
    hermes.events.add(const HermesTokenDelta('Low tide '));
    await pumpEventQueue();
    return app;
  }

  /// Asks [hermes] in the chat, and has the app end in the middle of the answer:
  /// from the [background], or at once.
  Future<void> endsMidAnswer(_Hermes hermes, {bool background = true}) async {
    await seeded();
    final app = await answering(hermes);
    if (background) {
      await app.read(chatMessagesProvider.notifier).persistPauseCheckpoint();
    }
    await pumpEventQueue();
    check(await open()).equals(1);
    final half = await stored();
    check(half.done).isFalse();
    check(half.content.trim()).equals(background ? 'Low tide' : '');
    check(half.payload.toString()).not((it) => it.contains('after'));
  }

  Future<void> untilQuiet() => Future<void>.delayed(const Duration(minutes: 9));

  for (final (what, first, later) in <(String, _Hermes Function(), _Hermes Function())>[
    (
      'a run that has ended meanwhile',
      () => _Api([_running]),
      () => _Api([_done]),
    ),
    (
      'a run that goes on for a while',
      () => _Api([_running]),
      () => _Api([for (var i = 0; i < 180; i++) _running, _done]),
    ),
    (
      'a run, without a network at first',
      () => _Api([_running]),
      () => _Api([
        for (var i = 0; i < 5; i++) const SocketException('unreachable'),
        _done,
      ]),
    ),
    (
      'a gateway that has the answer',
      () => _Gateway([_rows(ended: false)]),
      () => _Gateway([_rows(ended: true)]),
    ),
    (
      'a gateway that still writes it',
      () => _Gateway([_rows(ended: false)]),
      () => _Gateway([
        for (var i = 0; i < 6; i++) _rows(ended: false),
        _rows(ended: true),
      ]),
    ),
  ]) {
    for (final opened in [false, true]) {
      for (final background in [true, false]) {
        fakeTimeTest('$what: the whole answer is there after a start, '
            '${opened ? 'with the chat open' : 'the chat never opened'}, ended '
            '${background ? 'in the background' : 'at once'}', () async {
          await endsMidAnswer(first(), background: background);
          final hermes = later();
          final app = start(hermes);
          if (opened) {
            app.read(chatMessagesProvider);
            app
                .read(activeConversationProvider.notifier)
                .set(await reopened());
          }
          app.listen(hermesOpenTurnsProvider, (_, _) {});
          await untilQuiet();

          final whole = await stored();
          check(whole.content).equals(
            hermes is _Gateway ? 'I look it up.\n\n$_whole' : _whole,
          );
          check(whole.done).isTrue();
          check(whole.note).isFalse();
          check(whole.payload)
            ..has((it) => it['model'], 'model').equals('hermes:agent:pier')
            ..has((it) => (it['metadata'] as Map)['modelName'], 'name')
                .equals('Pier');
          check(sync.uploads).isGreaterThan(0);
          if (hermes is _Gateway) {
            check(whole.payload['statusHistory'].toString()).contains('noon');
          }
          check(whole.payload.toString()).not((it) => it.contains(_secret));
          check(await upload()).not((it) => it.contains(_secret));
          check(await open()).equals(0);
          if (opened) {
            check(app.read(chatMessagesProvider).last)
              ..has((it) => it.content, 'content').equals(whole.content)
              ..has((it) => it.isStreaming, 'isStreaming').isFalse()
              ..has((it) => it.error, 'error').isNull();
          }
        });
      }
    }
  }

  for (final opened in [false, true]) {
    fakeTimeTest('a turn sent with another connection is asked after nowhere '
        'else, ${opened ? 'with the chat open' : 'the chat never opened'}',
        () async {
      await endsMidAnswer(_Api([_running]));
      final hermes = _Api([_done], url: 'https://other.example');
      final app = start(hermes);
      if (opened) {
        app.read(chatMessagesProvider);
        app.read(activeConversationProvider.notifier).set(await reopened());
      }
      app.listen(hermesOpenTurnsProvider, (_, _) {});
      await untilQuiet();
      check(hermes.asked).equals(0);
      check((await stored()).content.trim()).equals('Low tide');
      if (opened) {
        check(app.read(chatMessagesProvider).last)
          ..has((it) => it.content, 'content').equals('Low tide ')
          ..has((it) => it.error?.turnMayHaveRun, 'note').equals(true);
      }
      // That connection isn't saved any more.
      check(await open()).equals(0);
    });
  }

  for (final (what, rows, stops) in [
    ('stops the turn at the gateway', _rows(ended: false), true),
    (
      "leaves another client's later turn alone",
      [
        ..._rows(ended: false),
        {'id': 7, 'role': 'user', 'content': 'And high tide?'},
      ],
      false,
    ),
    (
      'leaves a later turn alone that asks the same',
      [
        ..._rows(ended: false),
        {'id': 7, 'role': 'user', 'content': _asked},
      ],
      false,
    ),
  ]) {
    fakeTimeTest('Stop, after a start, $what', () async {
      await endsMidAnswer(_Gateway([_rows(ended: false)]));
      final hermes = _Gateway([for (var i = 0; i < 999; i++) rows]);
      final app = start(hermes);
      app.read(chatMessagesProvider);
      app.read(activeConversationProvider.notifier).set(await reopened());
      app.listen(hermesOpenTurnsProvider, (_, _) {});
      await Future<void>.delayed(const Duration(seconds: 5));
      check(app.read(chatMessagesProvider).last.isStreaming).isTrue();
      check(hermes.interrupted).isEmpty();

      app.read(stopGenerationProvider)();
      await untilQuiet();
      check(hermes.interrupted).deepEquals([if (stops) 'session-1']);
      check(app.read(chatMessagesProvider).last)
        ..has((it) => it.isStreaming, 'isStreaming').isFalse()
        ..has((it) => it.content.trim(), 'content').equals('Low tide');
      check((await stored()).content.trim()).equals('Low tide');
      check(await open()).equals(0);
    });
  }

  for (final (what, first, later) in <(String, _Hermes Function(), _Hermes Function())>[
    (
      'a run',
      () => _Api([_running]),
      () => _Api([for (var i = 0; i < 20; i++) _running, _done]),
    ),
    (
      'a gateway',
      () => _Gateway([_rows(ended: false)]),
      () => _Gateway([
        for (var i = 0; i < 8; i++) _rows(ended: false),
        _rows(ended: true),
      ]),
    ),
  ]) {
    fakeTimeTest('$what that is asked after when its chat opens is asked by one, '
        'and the chat has the whole answer', () async {
      Future<int> asks({required bool opens}) async {
        final hermes = later();
        final app = start(hermes);
        app.listen(hermesOpenTurnsProvider, (_, _) {});
        await Future<void>.delayed(const Duration(seconds: 3));
        if (opens) {
          app.read(chatMessagesProvider);
          app.read(activeConversationProvider.notifier).set(await reopened());
        }
        await Future<void>.delayed(const Duration(seconds: 5));
        final asked = hermes.asked;
        if (opens) {
          check(app.read(chatMessagesProvider).last.isStreaming).isTrue();
          await untilQuiet();
          check(app.read(chatMessagesProvider).last)
            ..has((it) => it.content, 'content').endsWith(_whole)
            ..has((it) => it.isStreaming, 'isStreaming').isFalse()
            ..has((it) => it.error, 'error').isNull();
          check((await stored()).content).endsWith(_whole);
          check(await open()).equals(0);
        }
        app.dispose();
        return asked;
      }

      await endsMidAnswer(first());
      final alone = await asks(opens: false);
      check(await asks(opens: true)).equals(alone);
    });
  }

  /// The app with the chat as Open WebUI's server has it, where its answers are
  /// unfinished and no task runs. [more] follows its first answer.
  ProviderContainer openedFromServer(
    HermesBackendService hermes, {
    List<ChatMessage> more = const [],
    bool window = false,
  }) {
    final messages = [
      question,
      placeholder.copyWith(content: 'Low tide '),
      ...more,
    ];
    final web = _Web({
      'id': 'chat-1',
      'user_id': 'ada',
      'title': 'Tides',
      'updated_at': 2,
      'created_at': 1,
      'chat': {
        'title': 'Tides',
        'history': {
          'currentId': messages.last.id,
          'messages': {
            for (final (index, message) in messages.indexed)
              message.id: {
                'id': message.id,
                'parentId': index == 0 ? null : messages[index - 1].id,
                'childrenIds': [
                  for (final next in messages.skip(index + 1).take(1)) next.id,
                ],
                'role': message.role,
                'content': message.content,
                if (message.role == 'assistant') 'done': false,
                'timestamp': 1,
              },
          },
        },
      },
    });
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'pier',
        name: 'Pier',
        url: 'https://pier.example',
      ),
      workerManager: WorkerManager(),
    );
    api.dio
      ..httpClientAdapter = web
      ..interceptors.clear();
    final root = start(hermes, api: api);
    final app = window ? ChatSessionScope.open(root).container : root;
    app
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(hermesOpenTurnsProvider, (_, _) {});
    app.read(activeConversationProvider.notifier).set(
      chat([
        for (final message in messages)
          message.role == 'user'
              ? message
              : message.copyWith(
                  isStreaming: false,
                  metadata: {
                    'parentId': message.metadata!['parentId'],
                    kMessageServerUnfinishedMetadataKey: true,
                    kMessageUnfinishedAnswersMetadataKey: [message.id],
                  },
                ),
      ]),
    );
    return app;
  }

  /// Ordering: the app ends while Hermes waits for the person; the chat opens from
  /// what Open WebUI's server has of it, where the answer is unfinished and no task
  /// runs. Hermes goes on once it has its reply, minutes later.
  for (final (what, gateway, window) in [
    ('a gateway', true, false),
    ('an API server', false, false),
    ('a gateway, in a window of its own', true, true),
  ]) {
    fakeTimeTest('an answer that waits for the person shows that after a start, too, '
        'with $what', () async {
      await endsMidAnswer(
        gateway ? _Gateway([_rows(ended: false)]) : _Api([_running]),
        background: false,
      );
      final card = HermesPendingDesktopDecision(
        origin: _here,
        storedSessionId: 'session-1',
        runtimeId: 'live-2',
        requestId: 'ask-1',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: clock.now().toUtc().add(const Duration(hours: 1)),
        prompt: 'At which pier?',
      );
      final Object waits = gateway
          ? _rows(ended: false)
          : {
              ..._running,
              'status': 'waiting_for_approval',
              'pending_controls': [
                {
                  'kind': 'approval',
                  'prompt_id': 'ask-1',
                  'execution_generation': 1,
                  'command': 'read the tide table',
                },
              ],
            };
      final _Hermes hermes = gateway
          ? (_Gateway([for (var i = 0; i < 999; i++) waits])..waiting = [card])
          : _Api([for (var i = 0; i < 999; i++) waits]);

      final app = openedFromServer(hermes, window: window);
      ChatMessage shown() => app.read(chatMessagesProvider).last;
      Object? asks() => gateway
          ? pendingHermesDecisionOf(shown())?.prompt
          : pendingHermesApprovalOf(app, shown())?.approvalId;

      for (final wait in const [Duration(seconds: 10), Duration(minutes: 5)]) {
        await Future<void>.delayed(wait);
        check(shown().error).isNull();
        check(shown().isStreaming).isTrue();
        check(shown().content).equals('Low tide ');
        check(asks()).equals(gateway ? 'At which pier?' : 'ask-1');
      }
      check(await open()).equals(1);

      hermes.later
        ..clear()
        ..add(gateway ? _rows(ended: true) : _done);
      if (hermes case final _Gateway gateway) gateway.waiting = const [];
      await untilQuiet();
      check(shown().content).endsWith(_whole);
      check(shown().isStreaming).isFalse();
      check(shown().error).isNull();
      check(asks()).isNull();
      final whole = await stored();
      check(whole.content).endsWith(_whole);
      check(whole.note).isFalse();
      check(whole.payload['metadata'].toString()).not((it) => it.contains('ask-1'));
      check(await open()).equals(0);
    });
  }

  fakeTimeTest('an answer that waits behind one that waits for the person is not '
      'ended after a start either, and both are there in the end', () async {
    await endsMidAnswer(
      _Gateway([_rows(ended: false)]),
      background: false,
    );
    final next = [
      ChatMessage(
        id: 'question-2',
        role: 'user',
        content: 'And high tide?',
        timestamp: DateTime.utc(2026, 12, 31),
        metadata: const {'parentId': 'answer', 'childrenIds': ['answer-2']},
      ),
      placeholder.copyWith(
        id: 'answer-2',
        metadata: const {'parentId': 'question-2'},
      ),
    ];
    await database.chatsDao.appendMessagesWithUpdateOp(
      chatId: 'chat-1',
      messages: [
        for (final (index, message) in next.indexed)
          MessageRowData(
            id: message.id,
            chatId: 'chat-1',
            parentId: message.metadata!['parentId'] as String,
            role: message.role,
            content: message.content,
            model: message.model,
            createdAt: 1,
            orderIndex: 2 + index,
            payload: {
              'id': message.id,
              'parentId': message.metadata!['parentId'],
              'childrenIds': [if (index == 0) 'answer-2'],
              'role': message.role,
              'content': message.content,
              if (index == 1) 'done': false,
            },
          ),
      ],
      currentMessageId: 'answer-2',
      updatedAt: 1,
      enqueueUpdate: false,
      enqueueCompletion: false,
    );
    final first = (await database.syncMetaDao.openHermesTurns()).single.turn;
    await database.syncMetaDao.keepOpenHermesTurn('chat-1', 'answer-2', {
      ...first,
      'after': 4,
    });
    final hermes = _Gateway([
      for (var i = 0; i < 999; i++) _rows(ended: false),
    ])..waiting = [
      HermesPendingDesktopDecision(
        origin: _here,
        storedSessionId: 'session-1',
        runtimeId: 'live-2',
        requestId: 'ask-1',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: clock.now().toUtc().add(const Duration(hours: 1)),
        prompt: 'At which pier?',
      ),
    ];
    final app = openedFromServer(hermes, more: next);
    List<ChatMessage> answers() => [
      for (final message in app.read(chatMessagesProvider))
        if (message.role == 'assistant') message,
    ];

    await Future<void>.delayed(const Duration(minutes: 2));
    check([
      for (final answer in answers()) (answer.isStreaming, answer.error?.content),
    ]).deepEquals([(true, null), (true, null)]);
    check(pendingHermesDecisionOf(answers().last)?.prompt)
        .equals('At which pier?');

    hermes
      ..waiting = const []
      ..later.clear()
      ..later.add([
        ..._rows(ended: true),
        {'id': 8, 'role': 'user', 'content': 'And high tide?'},
        {'id': 9, 'role': 'assistant', 'content': 'At six.'},
      ]);
    await untilQuiet();
    check([
      for (final answer in answers()) (answer.isStreaming, answer.error?.content),
    ]).deepEquals([(false, null), (false, null)]);
    check(answers().first.content).endsWith(_whole);
    check(answers().last.content).equals('At six.');
    check(await open()).equals(0);
  });

  for (final asks in [false, true]) {
    fakeTimeTest('a message sent after a start waits until Hermes has ended the turn '
        'from before, ${asks ? 'which asks something' : 'which still writes'}, and '
        'one that waited before is in the box', () async {
      void onHermes(ProviderContainer app) =>
          app.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
      await seeded();
      final before = _Gateway([_rows(ended: false)]);
      final last = await answering(before);
      onHermes(last);
      last.listen(chatDraftQueueProvider, (_, _) {});
      check(
        last.read(chatDraftQueueProvider.notifier).enqueue('Bring a lamp.'),
      ).isNotNull();
      await pumpEventQueue();
      check(before.sent).length.equals(1);

      final hermes = _Gateway([
        for (var i = 0; i < 999; i++) _rows(ended: false),
      ]);
      if (asks) {
        hermes.waiting = [
          HermesPendingDesktopDecision(
            origin: _here,
            storedSessionId: 'session-1',
            runtimeId: 'live-2',
            requestId: 'ask-1',
            kind: HermesPendingDesktopDecisionKind.clarification,
            expiresAt: clock.now().toUtc().add(const Duration(hours: 1)),
            prompt: 'At which pier?',
          ),
        ];
      }
      final app = openedFromServer(hermes);
      onHermes(app);
      app.listen(chatDraftQueueProvider, (_, _) {});
      Future<String?> box() {
        final place = app.read(composerDraftContextProvider);
        return place.store!.read(place.scope, place.chatId);
      }

      await Future<void>.delayed(const Duration(seconds: 10));
      check(pendingHermesDecisionOf(app.read(chatMessagesProvider).last)?.prompt)
          .equals(asks ? 'At which pier?' : null);
      check(app.read(chatDraftQueueProvider)).isEmpty();
      check(await box()).isNotNull().contains('Bring a lamp.');

      check(app.read(chatDraftQueueOfferProvider)).isTrue();
      check(
        app
            .read(chatDraftQueueProvider.notifier)
            .enqueue('And high tide?', alone: true),
      ).isNotNull();
      await Future<void>.delayed(const Duration(minutes: 5));
      check(hermes.sent).isEmpty();
      check(app.read(chatDraftQueueProvider).single.drafts).length.equals(1);

      hermes
        ..waiting = const []
        ..later.clear()
        ..later.add(_rows(ended: true));
      await untilQuiet();
      check(hermes.sent).deepEquals([('And high tide?', 'session-1')]);
      check(hermes.created).equals(0);
      check(app.read(chatDraftQueueProvider)).isEmpty();
      check((await stored()).content).endsWith(_whole);
      check(await box()).isNotNull().contains('Bring a lamp.');
    });
  }

  fakeTimeTest('Stop on an answer the server has unfinished, while Hermes waits for '
      'the person, ends it there', () async {
    await endsMidAnswer(
      _Gateway([_rows(ended: false)]),
      background: false,
    );
    final hermes = _Gateway([
      for (var i = 0; i < 999; i++) _rows(ended: false),
    ]);
    final app = openedFromServer(hermes);
    await Future<void>.delayed(const Duration(seconds: 30));
    check(app.read(chatMessagesProvider).last.isStreaming).isTrue();

    app.read(stopGenerationProvider)();
    await untilQuiet();
    check(hermes.interrupted).deepEquals(['session-1']);
    check(app.read(chatMessagesProvider).last)
      ..has((it) => it.isStreaming, 'runs').isFalse()
      ..has((it) => it.error, 'error').isNull();
    check(await open()).equals(0);
  });

  fakeTimeTest('Stop in a chat that opened while its run was asked after ends '
      'that ask, and the run', () async {
    await endsMidAnswer(_Api([_running]));
    final hermes = _Api([_running]);
    final app = start(hermes);
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await Future<void>.delayed(const Duration(seconds: 3));
    app.read(chatMessagesProvider);
    app.read(activeConversationProvider.notifier).set(await reopened());
    await Future<void>.delayed(const Duration(seconds: 3));
    app.read(stopGenerationProvider)();
    await pumpEventQueue();
    final asked = hermes.asked;
    await untilQuiet();
    check(hermes.asked).equals(asked);
    check(hermes.stopped).deepEquals(['run-1']);
    check((await stored()).content.trim()).equals('Low tide');
    check(await open()).equals(0);
  });

  fakeTimeTest('an answer written again is not the one asked after before', () async {
    await endsMidAnswer(_Api([_running]));
    final hermes = _Api([for (var i = 0; i < 6; i++) _running, _done])
      ..creates = 'run-2';
    final app = start(hermes);
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await Future<void>.delayed(const Duration(seconds: 2));
    // Regenerate gives the new answer the id of the one before.
    app.read(activeConversationProvider.notifier).set(chat([question, placeholder]));
    app.read(chatMessagesProvider.notifier).setMessages([question, placeholder]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: placeholder.id,
        assistantSeed: placeholder,
        input: _asked,
        existingMessages: const [],
      ),
    );
    await pumpEventQueue();
    hermes.events.add(const HermesTokenDelta('High tide '));
    await pumpEventQueue();
    await app.read(chatMessagesProvider.notifier).persistPauseCheckpoint();
    await Future<void>.delayed(const Duration(minutes: 1));

    check((await stored()).content.trim()).equals('High tide');
    check(app.read(chatMessagesProvider).last)
      ..has((it) => it.content.trim(), 'content').equals('High tide')
      ..has((it) => it.isStreaming, 'isStreaming').isTrue();
    check((await database.syncMetaDao.openHermesTurns()).single.turn['run'])
        .equals('run-2');
  });

  fakeTimeTest('a session that a gateway no longer has is not asked after again',
      () async {
    await endsMidAnswer(_Gateway([_rows(ended: false)]));
    final hermes = _Gateway([const HermesDesktopHttpException(404)]);
    start(hermes).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    check(hermes.asked).equals(1);
    check((await stored()).content.trim()).equals('Low tide');
    check(await open()).equals(0);
  });

  fakeTimeTest('an answer that never had a word stored knows its session after, '
      'and the next message may go on in it', () async {
    final row = await seeded();
    await endsMidAnswer(_Api([_running]));
    await (database.update(database.messages)
          ..where((t) => t.id.equals('answer')))
        .write(MessagesCompanion(content: Value(row.content), payload: Value(row.payload)));
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    start(_Api([_done])).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    final whole = await stored();
    check(whole.content).equals(_whole);
    final metadata = whole.payload['metadata'] as Map<String, dynamic>;
    check(metadata)
      ..has((it) => it['hermesSessionId'], 'session').equals('session-1')
      ..has((it) => it['hermesRunId'], 'run').equals('run-1');
    check(
      HermesMixedSessionBindingTrustStore.trusts(
        storageAccountIdentity:
            HermesMixedSessionBindingTrustStore.runtimeStorageAccountIdentity(
              database: database,
              authSessionEpoch: session,
            ),
        conversationId: 'chat-1',
        assistantMessageId: 'answer',
        sessionId: 'session-1',
        connectionIdentity:
            metadata[kHermesConnectionIdentityMetadataKey] as String,
        runId: 'run-1',
      ),
    ).isTrue();
  });

  for (final what in ['whose chat is gone', "that is another turn's by now"]) {
    fakeTimeTest('an answer $what does not show as being written, and nothing is '
        'written for it', () async {
      await endsMidAnswer(_Api([_running]));
      final shown = await reopened();
      if (what == 'whose chat is gone') {
        await (database.delete(database.chats)
              ..where((t) => t.id.equals('chat-1')))
            .go();
      } else {
        final payload = (await stored()).payload;
        (payload['metadata'] as Map)['hermesRunId'] = 'run-2';
        await (database.update(database.messages)
              ..where((t) => t.id.equals('answer')))
            .write(MessagesCompanion(content: const Value('High tide'), payload: Value(jsonEncode(payload))));
      }
      final app = start(_Api([_running]));
      app.read(chatMessagesProvider);
      app.read(activeConversationProvider.notifier).set(shown);
      await untilQuiet();
      check(app.read(chatMessagesProvider).last)
        ..has((it) => it.isStreaming, 'isStreaming').isFalse()
        ..has((it) => it.content.trim(), 'content').equals('Low tide')
        ..has((it) => it.error?.turnMayHaveRun, 'note').equals(true);
      if (what == 'whose chat is gone') {
        check(await database.chatsDao.getChat('chat-1')).isNull();
      } else {
        check((await stored()).content).equals('High tide');
      }
    });
  }

  fakeTimeTest('a turn that could not be kept at first is kept as the app leaves '
      'the front', () async {
    await seeded();
    await database.customStatement(
      "CREATE TRIGGER full BEFORE INSERT ON sync_meta WHEN NEW.key LIKE "
      "'open_hermes_turn:%' BEGIN SELECT RAISE(FAIL, 'disk full'); END",
    );
    final app = await answering(_Api([_running]));
    check(await open()).equals(0);
    await database.customStatement('DROP TRIGGER full');
    await app.read(chatMessagesProvider.notifier).persistPauseCheckpoint();
    check(await open()).equals(1);
  });

  for (final native in [false, true]) {
    for (final back in ['the network', 'the app']) {
      fakeTimeTest('the note under a run goes as Hermes can say more, once $back is '
          'back, ${native ? 'in a Hermes chat' : 'in an Open WebUI chat'}',
          () async {
        await endsMidAnswer(_Api([_running]));
        final half = await reopened();
        final lifecycle = FakeAppLifecycle();
        final hermes = _Api([const SocketException('unreachable')]);
        final app = start(
          hermes,
          more: [
            isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
            appLifecycleProvider.overrideWithValue(lifecycle),
          ],
        )
          ..listen(chatMessagesProvider, (_, _) {})
          ..listen(isOnlineProvider, (_, _) {})
          ..listen(hermesOpenTurnsProvider, (_, _) {});
        app.read(activeConversationProvider.notifier).set(
          native ? hermesChat(half) : half,
        );
        ChatMessage answer() => app.read(chatMessagesProvider).last;
        await untilQuiet();
        check(answer().error?.turnMayHaveRun).equals(true);

        // Nothing changes while it stays away.
        app.read(_online.notifier).set(false);
        app.read(_online.notifier).set(true);
        await Future<void>.delayed(const Duration(minutes: 3));
        check(answer())
          ..has((it) => it.error?.turnMayHaveRun, 'note').equals(true)
          ..has((it) => it.isStreaming, 'isStreaming').isFalse();

        hermes.later
          ..clear()
          ..addAll([for (var i = 0; i < 20; i++) _running, _done]);
        if (back == 'the network') {
          app.read(_online.notifier).set(false);
          await pumpEventQueue();
          app.read(_online.notifier).set(true);
        } else {
          lifecycle
            ..emit(AppLifecyclePhase.paused)
            ..emit(AppLifecyclePhase.resumed);
        }
        await Future<void>.delayed(const Duration(seconds: 5));
        check(answer())
          ..has((it) => it.error, 'note').isNull()
          ..has((it) => it.isStreaming, 'isStreaming').isTrue()
          ..has((it) => it.content.trim(), 'content').equals('Low tide');
        await untilQuiet();
        check(answer())
          ..has((it) => it.error, 'note').isNull()
          ..has((it) => it.isStreaming, 'isStreaming').isFalse()
          ..has((it) => it.content, 'content').equals(_whole);
      });
    }
  }

  for (final native in [false, true]) {
    fakeTimeTest('the note of an answer that broke off here goes, too, as the '
        'network is back, ${native ? 'in a Hermes chat' : 'in an Open WebUI chat'}',
        () async {
      await seeded();
      final hermes = _Api([const SocketException('unreachable')]);
      final app = await answering(hermes, native: native);
      app
        ..listen(chatMessagesProvider, (_, _) {})
        ..listen(isOnlineProvider, (_, _) {})
        ..listen(hermesOpenTurnsProvider, (_, _) {});
      ChatMessage answer() => app.read(chatMessagesProvider).last;
      hermes.events.addError(const SocketException('gone'));
      await untilQuiet();
      check(answer().error?.turnMayHaveRun).equals(true);

      hermes.later
        ..clear()
        ..addAll([for (var i = 0; i < 20; i++) _running, _done]);
      app.read(_online.notifier).set(false);
      await pumpEventQueue();
      app.read(_online.notifier).set(true);
      await Future<void>.delayed(const Duration(seconds: 5));
      check(answer())
        ..has((it) => it.error, 'note').isNull()
        ..has((it) => it.isStreaming, 'isStreaming').isTrue();
      await untilQuiet();
      check(answer())
        ..has((it) => it.error, 'note').isNull()
        ..has((it) => it.isStreaming, 'isStreaming').isFalse()
        ..has((it) => it.content, 'content').equals(_whole);
      // Still so as the chat's messages are set anew.
      app.read(chatMessagesProvider.notifier).setMessages([
        ...app.read(chatMessagesProvider),
      ]);
      check(answer())
        ..has((it) => it.error, 'note').isNull()
        ..has((it) => it.content, 'content').equals(_whole);
    });
  }

  fakeTimeTest('an answer written again in a copy of the chat leaves the one asked '
      'after alone', () async {
    await endsMidAnswer(_Api([_running]));
    // A copy has the same answer ids.
    await seeded(chatId: 'chat-2');
    final hermes = _Api([for (var i = 0; i < 6; i++) _running, _done])
      ..creates = 'run-2';
    final app = start(hermes);
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await Future<void>.delayed(const Duration(seconds: 2));
    app
        .read(activeConversationProvider.notifier)
        .set(chat([question, placeholder], id: 'chat-2'));
    app.read(chatMessagesProvider.notifier).setMessages([question, placeholder]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: placeholder.id,
        assistantSeed: placeholder,
        input: _asked,
        existingMessages: const [],
      ),
    );
    await Future<void>.delayed(const Duration(minutes: 1));
    check((await stored()).content).equals(_whole);
    check((await database.syncMetaDao.openHermesTurns()).map((it) => it.chatId))
        .deepEquals(['chat-2']);
  });

  fakeTimeTest('an ask that is replaced as it stores leaves the turn to the next',
      () async {
    await endsMidAnswer(_Api([_running]));
    final first = _Api([_done]);
    final app = start(first);
    // The chat is written to while the first has the whole answer already.
    final busy = Completer<void>();
    final written = app
        .read(chatLocksProvider)
        .runExclusive('chat-1', () => busy.future);
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await Future<void>.delayed(const Duration(seconds: 2));
    check(first.asked).equals(1);

    final next = _Api([_running]);
    app.read(_client.notifier).use(next);
    await pumpEventQueue();
    busy.complete();
    await written;
    await Future<void>.delayed(const Duration(seconds: 5));
    check(next.asked).isGreaterThan(0);
    check((await stored()).content.trim()).equals('Low tide');
    check(await open()).equals(1);
  });

  fakeTimeTest('an answer that waited for a run, and is gone, waits no more, in the '
      'open chat either', () async {
    await endsMidAnswer(_Api([_running]));
    final half = await reopened();
    await (database.delete(database.chats)..where((t) => t.id.equals('chat-1')))
        .go();
    final app = start(_Api([_running]));
    app.read(chatMessagesProvider);
    app.read(activeConversationProvider.notifier).set(
      half.copyWith(
        messages: [
          half.messages.first,
          half.messages.last.copyWith(
            isStreaming: false,
            metadata: {
              ...?half.messages.last.metadata,
              kHermesRunAwaitingAnswerKey: true,
            },
          ),
        ],
      ),
    );
    await untilQuiet();
    for (final answer in [
      app.read(chatMessagesProvider).last,
      app.read(activeConversationProvider)!.messages.last,
    ]) {
      check(answer.metadata?[kHermesRunAwaitingAnswerKey]).isNull();
      check(answer.error?.turnMayHaveRun).equals(true);
    }
  });

  fakeTimeTest('a chat deleted meanwhile stays deleted', () async {
    await endsMidAnswer(_Api([_running]));
    await (database.delete(database.chats)
          ..where((t) => t.id.equals('chat-1')))
        .go();
    final hermes = _Api([_done]);
    start(hermes).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    check(hermes.asked).equals(0);
    check(await database.chatsDao.getChat('chat-1')).isNull();
    check(await open()).equals(0);
  });

  fakeTimeTest('a chat that got its server id meanwhile has the whole answer',
      () async {
    await endsMidAnswer(_Api([_running]));
    await IdRemapper(database).remapChat(
      localId: 'chat-1',
      serverId: 'chat-2',
      serverCreatedAt: 1,
      serverUpdatedAt: 1,
    );
    start(_Api([_done])).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    check(await database.messagesDao.getMessage('chat-2', 'answer'))
        .isNotNull()
        .has((it) => it.content, 'content')
        .equals(_whole);
    check(await open()).equals(0);
  });

  fakeTimeTest('a run that Hermes no longer knows leaves the words so far, and is '
      'not asked after again', () async {
    await endsMidAnswer(_Api([_running]));
    final request = RequestOptions();
    final hermes = _Api([
      DioException.badResponse(
        statusCode: 404,
        requestOptions: request,
        response: Response<Object>(requestOptions: request, statusCode: 404),
      ),
    ]);
    start(hermes).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    check(hermes.asked).isGreaterThan(0);
    check((await stored()).content.trim()).equals('Low tide');
    check(await open()).equals(0);
  });

  fakeTimeTest('a gateway that never had the question leaves the words so far',
      () async {
    await endsMidAnswer(_Gateway([_rows(ended: false)]));
    final hermes = _Gateway([_rows(ended: false).sublist(0, 2)]);
    start(hermes).listen(hermesOpenTurnsProvider, (_, _) {});
    await untilQuiet();
    check((await stored()).content.trim()).equals('Low tide');
    check(await open()).equals(0);
  });

  fakeTimeTest('a turn that ends while the app runs leaves nothing to ask',
      () async {
    final hermes = _Api([_running]);
    await endsMidAnswer(hermes);
    hermes.events
      ..add(const HermesFinalOutput(_whole))
      ..add(const HermesRunDone());
    await untilQuiet();
    check(await stored())
      ..has((it) => it.content, 'content').equals(_whole)
      ..has((it) => it.done, 'done').isTrue();
    check(await open()).equals(0);
  });
}
