import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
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
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

final class _Config extends HermesConfigController {
  _Config(this._secrets);

  final Future<void> Function() _secrets;

  @override
  HermesConfig build() => _config;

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

final class _Client extends Notifier<_Api> {
  @override
  _Api build() => _Api();

  void use(_Api client) => state = client;
}

final _client = NotifierProvider<_Client, _Api>(_Client.new);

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
  /// follows it.
  Future<void> keep(String id, String run, {bool next = false}) async {
    await database.chatsDao.upsertLocalOnlyChat(
      rows: ChatBlobMapper.blobToRows(
        blob: {
          'title': 'Tides',
          'history': {
            'currentId': next ? 'next' : 'answer',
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
                  'childrenIds': <String>[],
                  'role': 'user',
                  'content': 'And high tide?',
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
    await database.syncMetaDao.keepOpenHermesTurn(id, 'answer', {
      'connection': hermesConnectionIdentityInUse(app),
      'session': 'session-$run',
      'run': run,
    });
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
    final hermes = app.read(_client);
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

  /// Ordering: the chat's tasks are known while what is kept is still being read. The
  /// connection gets another client then, and a second reading begins.
  fakeTimeTest('an earlier answer is not taken for finished where what is '
      'kept is read twice', () async {
    final server = _Server();
    start(server: server);
    await keep('chat-1', 'run-1', next: true);
    final (first, second) = (Completer<void>(), Completer<void>());
    secrets = first.future;
    final more = [
      ChatMessage(
        id: 'next',
        role: 'user',
        content: 'And high tide?',
        timestamp: DateTime.utc(2026, 12, 31),
        metadata: const {'parentId': 'answer'},
      ),
    ];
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
