import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kMessageServerUnfinishedMetadataKey,
        kMessageUnfinishedAnswersMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

final class _Config extends HermesConfigController {
  _Config(this._secrets);

  final Future<void> Function() _secrets;

  @override
  HermesConfig build() => _config;

  void use(HermesConfig config) => state = config;

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  Future<void> waitForSecretsHydration() => _secrets();

  @override
  String documentTrustPrincipalId() => 'principal-1';
}

const _config = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
);

final class _Open extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Sync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => const Stream.empty();
}

/// An API server whose runs go on; one [asks] for an approval.
final class _Api extends HermesApiService {
  _Api() : super(config: _config, dio: Dio());

  final asks = <String>{};

  /// The runs it was asked after.
  final looked = <String>{};

  /// What the run of a message sent now says.
  final events = StreamController<HermesRunEvent>();

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-2';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async => 'run-2';

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => events.stream;

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {}

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    looked.add(runId);
    return {
      'id': runId,
      'status': 'running',
      if (asks.contains(runId))
        'pending_controls': [
          {
            'kind': 'approval',
            'prompt_id': 'ask-$runId',
            'execution_generation': 1,
            'command': 'read the tide table',
          },
        ],
    };
  }
}

/// A gateway whose sessions go on, but for the [forgotten] ones; one [waits].
final class _Gateway extends Fake
    implements HermesDesktopTurnService, HermesSessionPrompts, HermesSessionTurns {
  final forgotten = <String>{};
  final _waiting = <HermesPendingDesktopDecision>[];
  final _changes = StreamController<String>.broadcast();

  void waits(String session) {
    _waiting.add(
      HermesPendingDesktopDecision(
        origin: _config.baseUrl,
        storedSessionId: session,
        runtimeId: 'live-1',
        requestId: 'ask-$session',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: clock.now().toUtc().add(const Duration(hours: 1)),
        prompt: 'At which pier?',
      ),
    );
    _changes.add(session);
  }

  @override
  HermesConfig get config => _config;

  @override
  void close() {}

  @override
  Stream<String> get transcriptChanges => _changes.stream;

  @override
  Future<List<HermesPendingDesktopDecision>> pendingDecisionsForSession(
    String storedId,
  ) async => [
    for (final it in _waiting)
      if (it.storedSessionId == storedId) it,
  ];

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => forgotten.contains(id)
      ? throw const HermesDesktopHttpException(404)
      : const [];

  @override
  HermesDesktopTurnState turnStateFor(String storedId) =>
      HermesDesktopTurnState.running;
}

/// The chat's server, which runs no task.
final class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'pier',
          name: 'Pier',
          url: 'https://pier.example',
        ),
        workerManager: WorkerManager(),
      );

  var asked = 0;

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    asked++;
    return const [];
  }
}

final class _Client extends Notifier<HermesBackendService> {
  @override
  HermesBackendService build() => _Api();

  void use(HermesBackendService client) => state = client;
}

final _client = NotifierProvider<_Client, HermesBackendService>(_Client.new);

/// The answers of an Open WebUI chat that this device keeps as going on.
void main() {
  late AppDatabase database;
  late ProviderContainer app;
  // What the connection's secrets are still waited for, if they are.
  Future<void>? secrets;

  setUp(() {
    secrets = null;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    database = AppDatabase(NativeDatabase.memory());
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await database.close();
  });

  void start({ApiService? server}) {
    final container = app = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_Open.new),
        appDatabaseProvider.overrideWithValue(database),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        apiServiceProvider.overrideWithValue(server),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        syncEngineProvider.overrideWith(_Sync.new),
        hermesConfigProvider.overrideWith(() => _Config(() async => secrets)),
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_client)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(chatMessagesProvider, (_, _) {});
  }

  /// Chat [id] as stored, its answer kept as [run]. With [next], another question
  /// follows it, and with [later] an answer to that one, kept as that run.
  Future<void> keep(
    String id,
    String run, {
    bool next = false,
    String? later,
  }) async {
    await database.chatsDao.upsertLocalOnlyChat(
      rows: ChatBlobMapper.blobToRows(
        blob: {
          'title': 'Tides',
          'history': {
            'currentId': later != null
                ? 'later'
                : next
                ? 'next'
                : 'answer',
            'messages': {
              'question': {
                'id': 'question',
                'parentId': null,
                'childrenIds': ['answer'],
                'role': 'user',
                'content': 'When is low tide?',
                'timestamp': 1,
              },
              'answer': {
                'id': 'answer',
                'parentId': 'question',
                'childrenIds': [if (next) 'next'],
                'role': 'assistant',
                'content': next ? 'Low tide ' : '',
                if (next) 'done': false,
                'timestamp': 1,
              },
              if (next)
                'next': {
                  'id': 'next',
                  'parentId': 'answer',
                  'childrenIds': [if (later != null) 'later'],
                  'role': 'user',
                  'content': 'And high tide?',
                  'timestamp': 2,
                },
              if (later != null)
                'later': {
                  'id': 'later',
                  'parentId': 'next',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': 'High tide ',
                  'done': false,
                  'timestamp': 2,
                },
            },
          },
        },
        chatId: id,
        title: 'Tides',
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    for (final (answer, run) in [('answer', run), if (later != null) ('later', later)]) {
      await database.syncMetaDao.keepOpenHermesTurn(id, answer, {
        'connection': hermesConnectionIdentityInUse(app),
        'session': 'session-$run',
        'run': run,
        'after': 0,
      });
    }
  }

  /// The chat as the server has it: unfinished, and no word of Hermes.
  List<ChatMessage> copy() => [
    ChatMessage(
      id: 'question',
      role: 'user',
      content: 'When is low tide?',
      timestamp: DateTime.utc(2026, 12, 31),
    ),
    ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: 'Low tide ',
      timestamp: DateTime.utc(2026, 12, 31),
      metadata: const {
        'parentId': 'question',
        kMessageServerUnfinishedMetadataKey: true,
        kMessageUnfinishedAnswersMetadataKey: ['answer'],
      },
    ),
  ];
  ChatMessage next() => ChatMessage(
    id: 'next',
    role: 'user',
    content: 'And high tide?',
    timestamp: DateTime.utc(2026, 12, 31),
    metadata: const {'parentId': 'answer'},
  );
  ChatMessage later() => ChatMessage(
    id: 'later',
    role: 'assistant',
    content: 'High tide ',
    timestamp: DateTime.utc(2026, 12, 31),
    metadata: const {
      'parentId': 'next',
      kMessageServerUnfinishedMetadataKey: true,
      kMessageUnfinishedAnswersMetadataKey: ['later'],
    },
  );
  void opens(
    String id, {
    String title = 'Tides',
    List<ChatMessage> more = const [],
  }) =>
      app.read(activeConversationProvider.notifier).set(
        withChatStorageProvenance(
          Conversation(
            id: id,
            title: title,
            createdAt: DateTime.utc(2026, 12, 31),
            updatedAt: DateTime.utc(2026, 12, 31),
            messages: [...copy(), ...more],
          ),
          ChatStorageKind.openWebUi,
        ),
      );
  ChatMessage shown() => app.read(chatMessagesProvider).last;
  String? asked() => pendingHermesApprovalOf(app, shown())?.approvalId;
  Future<void> aWhile() => Future<void>.delayed(const Duration(minutes: 1));

  fakeTimeTest('what an answer waits on does not show in another chat with the '
      'same answer', () async {
    start();
    await keep('chat-1', 'run-1');
    await keep('chat-2', 'run-2');
    final hermes = app.read(_client) as _Api;
    opens('chat-1');
    await aWhile();
    check(shown().isStreaming).isTrue();
    opens('chat-2');
    await aWhile();
    check(shown().metadata?['hermesRunId']).equals('run-2');

    var everShown = false;
    app.listen(chatMessagesProvider, (_, messages) {
      everShown |= messages.last.metadata.toString().contains('ask-run-1');
    });
    hermes.asks.add('run-1');
    await aWhile();
    check(everShown).isFalse();

    hermes.asks.add('run-2');
    await aWhile();
    check(asked()).equals('ask-run-2');
  });

  fakeTimeTest('an answer goes on in its chat after the connection got another '
      'client', () async {
    start();
    await keep('chat-1', 'run-1');
    opens('chat-1');
    await aWhile();
    final next = _Api()..asks.add('run-1');
    app.read(_client.notifier).use(next);
    await aWhile();
    check(asked()).equals('ask-run-1');

    // The server's copy comes in again.
    opens('chat-1', title: 'Tides at noon');
    await aWhile();
    check(shown().isStreaming).isTrue();
    check(asked()).equals('ask-run-1');
  });

  /// Stops chat-1's answer while something else has the chat, so its end is not stored
  /// yet: what lets go of the chat, and the Stop.
  Future<(Completer<void>, Future<bool>)> stopsWhileBusy() async {
    start();
    await keep('chat-1', 'run-1');
    opens('chat-1');
    await aWhile();
    final busy = Completer<void>();
    app
        .read(chatLocksProvider)
        .runExclusive('chat-1', () => busy.future)
        .ignore();
    final stopped = app.read(stopGenerationSettledProvider)();
    await aWhile();
    return (busy, stopped);
  }

  Future<Object?> keptRun() async => (await database.syncMetaDao.openHermesTurn(
    'chat-1',
    'answer',
  ))?['run'];

  fakeTimeTest('a stopped answer is kept no more once its end is '
      'stored', () async {
    final (busy, stopped) = await stopsWhileBusy();
    check(await keptRun()).equals('run-1');
    busy.complete();
    await stopped;
    await aWhile();
    check(await keptRun()).isNull();
  });

  fakeTimeTest('a turn that begins while the end of a stopped one is stored '
      'stays kept', () async {
    final (busy, _) = await stopsWhileBusy();
    // Regenerate gives its answer the id of the one before.
    await database.syncMetaDao.keepOpenHermesTurn('chat-1', 'answer', {
      'connection': hermesConnectionIdentityInUse(app),
      'session': 'session-run-2',
      'run': 'run-2',
      'after': 0,
    });
    busy.complete();
    await aWhile();
    check(await keptRun()).equals('run-2');
  });

  fakeTimeTest('a stopped answer whose end the app did not get to store is '
      'asked after at the next start', () async {
    final (busy, stopped) = await stopsWhileBusy();
    stopped.ignore();
    app.dispose();
    busy.complete();
    await aWhile();
    check(await keptRun()).equals('run-1');
  });

  fakeTimeTest('Stop of a Direct answer does not wait for a Hermes one that is '
      'still being stored', () async {
    final (busy, _) = await stopsWhileBusy();
    opens('chat-2', more: [next()]);
    app
        .read(chatMessagesProvider.notifier)
        .addMessage(
          ChatMessage(
            id: 'direct',
            role: 'assistant',
            content: 'High tide ',
            timestamp: DateTime.utc(2026, 12, 31),
            isStreaming: true,
            metadata: const {'parentId': 'next', 'transport': kDirectTransport},
          ),
        );
    check(shown().isStreaming).isTrue();
    var over = false;
    app.read(stopGenerationSettledProvider)().then((_) => over = true).ignore();
    await aWhile();
    check(over).isTrue();
    busy.complete();
    await aWhile();
  });

  /// Ordering: the chat's tasks are known while what is kept is still being read. The
  /// connection gets another client then, and a second reading begins.
  fakeTimeTest('an earlier answer is not taken for finished where what is '
      'kept is read twice', () async {
    final server = _Server();
    start(server: server);
    await keep('chat-1', 'run-1', next: true);
    final (first, second) = (Completer<void>(), Completer<void>());
    secrets = first.future;
    final more = [next()];
    opens('chat-1', more: more);
    await aWhile();
    check(server.asked).isGreaterThan(0);
    secrets = second.future;
    app.read(_client.notifier).use(_Api());
    await aWhile();
    // The server's copy comes in again.
    opens('chat-1', title: 'Tides at noon', more: more);
    await aWhile();
    ChatMessage answer() => app.read(chatMessagesProvider)[1];
    first.complete();
    await aWhile();
    // Nothing takes it for finished meanwhile.
    check(answer().metadata?[kMessageUnfinishedAnswersMetadataKey]).isNotNull();
    second.complete();
    await aWhile();
    check(answer().isStreaming).isTrue();
  });

  fakeTimeTest('one whose connection and chat are both gone is kept no more, and the '
      'next is asked after', () async {
    start();
    final hermes = app.read(_client) as _Api;
    await database.syncMetaDao.keepOpenHermesTurn('chat-0', 'answer', {
      'connection': 'gone',
      'session': 'session-run-0',
      'run': 'run-0',
      'after': 0,
    });
    await keep('chat-1', 'run-1');
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await aWhile();
    check(hermes.looked).deepEquals({'run-1'});
    check([
      for (final kept in await database.syncMetaDao.openHermesTurns()) kept.chatId,
    ]).deepEquals(['chat-1']);
  });

  for (final last in [true, false]) {
    for (final removed in [true, false]) {
      fakeTimeTest('${last ? 'the last' : 'an earlier'} answer has its note once '
          '${removed ? 'its connection is removed' : 'it is kept no more'}',
          () async {
        start();
        if (removed) app.listen(hermesOpenTurnsProvider, (_, _) {});
        await keep('chat-1', 'run-1', next: !last);
        opens('chat-1', more: [if (!last) next()]);
        ChatMessage answer() => app.read(chatMessagesProvider)[1];
        await aWhile();
        check(answer().isStreaming).isTrue();

        if (removed) {
          (app.read(hermesConfigProvider.notifier) as _Config).use(
            const HermesConfig(
              enabled: true,
              baseUrl: 'https://other.example',
              apiKey: 'key',
            ),
          );
        } else {
          await database.syncMetaDao.dropOpenHermesTurn('chat-1', 'answer');
        }
        app.read(_client.notifier).use(_Api());
        await aWhile();
        check(answer())
          ..has((it) => it.isStreaming, 'isStreaming').isFalse()
          ..has((it) => it.content.trim(), 'content').equals('Low tide')
          ..has((it) => it.error?.turnMayHaveRun, 'note').equals(true);
      });
    }
  }

  fakeTimeTest('what the last answer waits on shows, though an earlier one ended '
      'that is not shown any more', () async {
    start();
    final hermes = _Gateway();
    app.read(_client.notifier).use(hermes);
    await keep('chat-1', 'run-1', next: true, later: 'run-2');
    opens('chat-1', more: [next(), later()]);
    await aWhile();
    check(shown().isStreaming).isTrue();

    // Another version of the earlier answer is shown.
    app.read(chatMessagesProvider.notifier).setMessages([
      for (final message in app.read(chatMessagesProvider))
        message.id == 'answer'
            ? message.copyWith(id: 'other', content: 'At noon.', isStreaming: false)
            : message,
    ]);
    hermes.forgotten.add('session-run-1');
    await aWhile();
    check((await database.syncMetaDao.openHermesTurns()).single.answerId)
        .equals('later');
    hermes.waits('session-run-2');
    await aWhile();
    check(shown().metadata.toString()).contains('ask-session-run-2');
  });

  fakeTimeTest('an answer is asked after while one of the same id is written in a '
      'copy of its chat', () async {
    start();
    final hermes = app.read(_client) as _Api;
    await keep('chat-2', 'run-0');
    await database.syncMetaDao.dropOpenHermesTurn('chat-2', 'answer');
    opens('chat-2');
    final [question, answer] = copy();
    final seed = answer.copyWith(
      content: '',
      isStreaming: true,
      metadata: const {'parentId': 'question', 'transport': kHermesTransport},
    );
    app.read(chatMessagesProvider.notifier).setMessages([question, seed]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: 'answer',
        assistantSeed: seed,
        input: question.content,
        existingMessages: const [],
      ),
    );
    await pumpEventQueue();
    hermes.events.add(const HermesTokenDelta('High tide '));
    await aWhile();
    check(shown())
      ..has((it) => it.isStreaming, 'isStreaming').isTrue()
      ..has((it) => it.metadata?['hermesRunId'], 'run').equals('run-2');

    await keep('chat-1', 'run-1');
    check(hermes.looked).isEmpty();
    // As the app starts, comes back, or gets another client.
    app.listen(hermesOpenTurnsProvider, (_, _) {});
    await aWhile();
    check(hermes.looked).deepEquals({'run-1'});

    opens('chat-1');
    await aWhile();
    check(shown())
      ..has((it) => it.isStreaming, 'isStreaming').isTrue()
      ..has((it) => it.metadata?['hermesRunId'], 'run').equals('run-1');
  });

  fakeTimeTest('a run whose end is not known is asked after with a new client, but '
      'by no id with a secret of the connection in it', () async {
    for (final (run, looks) in [
      ('run-1', true),
      ('run-${_config.apiKey}', false),
    ]) {
      start();
      app.listen(hermesOpenTurnsProvider, (_, _) {});
      final [question, answer] = copy();
      app.read(activeConversationProvider.notifier).set(
        markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_session-1',
            title: 'Tides',
            createdAt: DateTime.utc(2026, 12, 31),
            updatedAt: DateTime.utc(2026, 12, 31),
            messages: [
              question,
              answer.copyWith(
                error: answerErrorFor(
                  AnswerErrorCode.hermesUnsure,
                  const AnswerSource('Hermes'),
                ),
                metadata: {
                  'transport': kHermesTransport,
                  'hermesSessionId': 'session-1',
                  'hermesRunId': run,
                },
              ),
            ],
            metadata: const {
              'backend': 'hermes',
              'hermesSessionId': 'session-1',
            },
          ),
        ),
      );
      await aWhile();
      final next = _Api();
      app.read(_client.notifier).use(next);
      await aWhile();
      check(next.looked.contains(run)).equals(looks);
      check(shown().error == null).equals(looks);
    }
  });
}
