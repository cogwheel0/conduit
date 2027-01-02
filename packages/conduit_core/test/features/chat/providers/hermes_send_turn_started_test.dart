import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _FixedHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
    sessionKey: 'memory',
  );

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _FixedHermesConnectionConfig extends _FixedHermesConfig {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
    sessionKey: 'memory',
    connectionId: 'connection-one',
  );

  @override
  String documentTrustPrincipalId() => 'harbour';

  @override
  List<HermesConnectionProfile> get connections => const [
    HermesConnectionProfile(
      id: 'connection-one',
      name: 'Harbour',
      baseUrl: 'https://hermes.example',
      documentTrustPrincipalId: 'harbour',
    ),
  ];
}

/// A Hermes whose run waits, as one does on an approval, until [events]
/// ends.
final class _WaitingHermesApi extends HermesApiService {
  _WaitingHermesApi(this.events)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final Stream<HermesRunEvent> events;
  var runs = 0;

  /// Completes when the first run is asked for.
  final started = Completer<void>();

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
  }) async {
    if (!started.isCompleted) started.complete();
    return 'run-${++runs}';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => events;
}

/// A Hermes with a stream for each run, which ends as the test says.
final class _RunsHermesApi extends _WaitingHermesApi {
  _RunsHermesApi() : super(const Stream.empty());

  final runEnds = <StreamController<HermesRunEvent>>[];
  final stopped = <String>[];
  void Function()? onStop;

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) {
    runEnds.add(StreamController<HermesRunEvent>());
    return runEnds.last.stream;
  }

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {
    stopped.add(runId);
    onStop?.call();
  }
}

/// A Desktop Gateway whose new sessions cannot be made: the turn fails its
/// preflight, before Hermes has its words.
final class _NoNewSessionDesktopApi extends HermesApiService
    implements HermesDesktopTurnService {
  _NoNewSessionDesktopApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  var turns = 0;

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => throw StateError('Hermes could not open a session.');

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
    turns++;
    return const HermesResponseStream(events: Stream.empty());
  }
}

/// A Desktop Gateway whose turn throws [failure] before its prompt is sent; by
/// default the user kept it off a held model switch.
final class _UnsentDesktopApi extends HermesApiService
    implements HermesDesktopTurnService {
  _UnsentDesktopApi([
    this.failure = const HermesModelSwitchDeclined(
      model: 'pricier-model',
      previousModel: 'other-model',
      previousProvider: 'synthetic-provider',
    ),
  ]) : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final Object failure;

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => 'session-1';

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async => throw failure;
}

/// A Hermes API server that never answers a run's start.
final class _SilentRunsApi extends HermesApiService {
  _SilentRunsApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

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
  }) async => throw _noAnswer;
}

final _noAnswer = DioException(
  requestOptions: RequestOptions(path: '/api/status'),
  type: DioExceptionType.receiveTimeout,
);

/// A Hermes over Responses that records what each turn asked and answers at
/// once.
final class _AnsweringResponsesHermesApi extends HermesApiService {
  _AnsweringResponsesHermesApi({String baseUrl = 'https://hermes.example'})
    : super(
        config: HermesConfig(enabled: true, baseUrl: baseUrl, apiKey: 'key'),
        dio: Dio(),
      );

  final inputs = <HermesChatInput>[];

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    inputs.add(input);
    return HermesResponseStream(
      events: Stream<HermesRunEvent>.fromIterable(const [HermesRunDone()]),
      sessionId: 'session-1',
    );
  }
}

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

final _pricierModel = hermesDesktopModel(
  modelId: 'pricier-model',
  name: 'Pricier',
  provider: 'synthetic-provider',
);
final _otherModel = hermesDesktopModel(
  modelId: 'other-model',
  name: 'Other',
  provider: 'synthetic-provider',
);

final class _HermesModels extends Models {
  @override
  Future<List<Model>> build() async => [_pricierModel, _otherModel];
}

final class _SelectedPricierModel extends SelectedModel {
  @override
  Model build() => _pricierModel;
}

final class _SelectedHermesModel extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

final class _NoWebSearch extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImageGeneration extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoCodeInterpreter extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  test('a question to Hermes in a stored chat its server has not made yet is '
      'kept in it, and the chat noted as on that connection', () async {
    const chatId = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final stored = ChatBlobMapper.blobToRows(
      chatId: chatId,
      title: 'Herons',
      createdAt: 1,
      updatedAt: 1,
      blob: const {'title': 'Herons'},
    );
    await database.chatsDao.insertLocalChatWithCreateOp(
      chat: stored.chat,
      messages: stored.messages,
      blobRows: stored,
      contentHash: 'herons',
    );
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(
          _FixedHermesConnectionConfig.new,
        ),
        hermesApiServiceProvider.overrideWithValue(
          _WaitingHermesApi(Stream.fromIterable(const [HermesRunDone()])),
        ),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container
      ..read(hermesConfigProvider)
      ..read(activeConversationProvider.notifier).set(
        withChatStorageProvenance(
          Conversation(
            id: chatId,
            title: 'Herons',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
          ChatStorageKind.openWebUi,
        ),
      );

    await durableSend(container, 'Any herons?', null);

    final rows = await database.messagesDao.getForChat(chatId);
    check(rows.where((row) => row.role == 'user').map((row) => row.content))
        .deepEquals(['Any herons?']);
    check(
      container.read(chatConnectionNotesProvider.notifier).allOf(chatId).values,
    ).deepEquals([
      const ChatConnectionNote.onDevice(
        kHermesDefaultModelId,
        connection: 'connection-one',
      ),
    ]);
  });

  // The composer gives up a sent message's words when the turn starts. A
  // Hermes send returns only when its run ends, which an approval holds
  // open, so the composer kept showing the sent words until then.
  test('a Hermes send says its turn started while the run waits', () async {
    final events = StreamController<HermesRunEvent>();
    final service = _WaitingHermesApi(events.stream);
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);

    final steps = <String>[];
    var sent = false;
    final send = durableSend(
      container,
      'Remove the scratch folder',
      null,
      onAssistantPlaceholderCreated: (_) => steps.add('placeholder'),
      onTurnStarted: () => steps.add('started'),
    ).whenComplete(() => sent = true);
    for (var turn = 0; turn < 100 && service.runs == 0; turn++) {
      await pumpEventQueue();
    }

    check(service.runs).equals(1);
    check(steps).deepEquals(['placeholder', 'started']);
    check(sent).isFalse();

    events.add(const HermesRunDone());
    await events.close();
    await send;
    check(steps).deepEquals(['placeholder', 'started']);
  });

  ProviderContainer waitingContainer(HermesApiService service) {
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConnectionConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);
    return container;
  }

  group('in a voice call, words over an answer', () {
    Future<void> say(ProviderContainer container, String words) => container
        .read(chatVoiceSendProvider)(container, words, isVoiceMode: true)
        .then((_) => pumpEventQueue());

    List<String> said(ProviderContainer container) => [
      for (final message in container.read(chatMessagesProvider))
        if (message.role == 'user') message.content,
    ];

    test('stop its run, and go out once that is over', () async {
      final service = _RunsHermesApi();
      final container = waitingContainer(service);
      await say(container, 'Any herons?');
      service.runEnds.single.add(const HermesTokenDelta('Two of them, and'));
      await pumpEventQueue();

      await say(container, 'And egrets?');
      check(service.stopped).deepEquals(['run-1']);
      check(service.runs).equals(2);
      check(said(container)).deepEquals(['Any herons?', 'And egrets?']);
      check(container.read(chatDraftQueueProvider)).isEmpty();
    });

    test('go out once where the run ends as it is stopped', () async {
      final service = _RunsHermesApi();
      service.onStop = () {
        service.runEnds.first.add(const HermesRunDone());
        unawaited(service.runEnds.first.close());
      };
      final container = waitingContainer(service);
      await say(container, 'Any herons?');
      await say(container, 'And egrets?');
      check(service.runs).equals(2);
      check(said(container)).deepEquals(['Any herons?', 'And egrets?']);
      check(container.read(chatDraftQueueProvider)).isEmpty();
    });

    test('a run that fails after its start says so on the answer', () async {
      final service = _RunsHermesApi();
      final container = waitingContainer(service);
      await say(container, 'Any herons?');
      service.runEnds.single.add(const HermesRunError('synthetic'));
      await service.runEnds.single.close();
      await pumpEventQueue();
      check(container.read(chatMessagesProvider).last.error).isNotNull();
    });
  });

  group('New Chat while a Hermes run waits', () {
    test('leaves the run in its session going to its end', () async {
      final events = StreamController<HermesRunEvent>();
      final service = _WaitingHermesApi(events.stream);
      final container = waitingContainer(service);
      final completions = <HermesTurnCompletion>[];
      final listening = container
          .read(hermesRunRegistryProvider)
          .completions
          .listen(completions.add);
      addTearDown(listening.cancel);

      final send = durableSend(container, 'List the invented moons', null);
      await service.started.future;
      check(service.runs).equals(1);

      startNewChat(container, modelForNewConversation: hermesSyntheticModel());

      events
        ..add(const HermesTokenDelta('Io and Europa'))
        ..add(const HermesRunDone());
      await events.close();
      await send;
      await pumpEventQueue();

      check(completions.single.message.content).equals('Io and Europa');
      check(container.read(activeConversationProvider)).isNull();
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(hermesActiveSessionProvider)).isNull();
    });

    // Until the run has its session, it takes "no chat open" for its own
    // chat, so left running it would answer into the new one.
    test('stops a run that has no session yet', () async {
      final service = _WaitingHermesApi(const Stream.empty());
      final container = waitingContainer(service);

      await durableSend(
        container,
        'List the invented rings',
        null,
        onAssistantPlaceholderCreated: (_) => scheduleMicrotask(
          () => startNewChat(
            container,
            modelForNewConversation: hermesSyntheticModel(),
          ),
        ),
      );

      check(service.runs).equals(0);
      check(container.read(activeConversationProvider)).isNull();
      check(container.read(chatMessagesProvider)).isEmpty();
    });
  });

  // The words left the composer as the send began, so a turn whose new
  // session could not be made lost them: Hermes never had them, and a new
  // chat had nothing to keep them in.
  test('a Hermes send whose preflight fails never says its turn started',
      () async {
    final service = _NoNewSessionDesktopApi();
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);

    final steps = <String>[];
    await durableSend(
      container,
      'Remove the scratch folder',
      null,
      onAssistantPlaceholderCreated: (_) => steps.add('placeholder'),
      onTurnStarted: () => steps.add('started'),
    );

    check(service.turns).equals(0);
    check(steps).deepEquals(['placeholder']);
  });

  // Kept on its model over a switch Hermes held, the chat had sent nothing:
  // its words go back to the composer, and its picker to the model the
  // session is on, so sending again stays there.
  test(
    'a Hermes send kept off a held switch gives its words and model back',
    () async {
      final container = ProviderContainer(
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWith((ref) {
            final database = AppDatabase(NativeDatabase.memory());
            ref.onDispose(() => unawaited(database.close()));
            return database;
          }),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
          hermesApiServiceProvider.overrideWithValue(_UnsentDesktopApi()),
          modelsProvider.overrideWith(_HermesModels.new),
          selectedModelProvider.overrideWith(_SelectedPricierModel.new),
          reviewerModeProvider.overrideWithValue(false),
          webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
          codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesConfigProvider);
      await container.read(modelsProvider.future);

    await durableSend(container, 'Remove the scratch folder', null);

    final givenBack = container.read(composerTextInsertionProvider);
    check(givenBack?.text).equals('Remove the scratch folder');
    // Never into a draft begun since.
    check(givenBack?.onlyIntoEmpty).equals(true);
    check(container.read(selectedModelProvider)).identicalTo(_otherModel);
    // Chosen for this chat, as a pick is: no list read later changes it back.
    check(
      container
          .read(isManualModelSelectionProvider.notifier)
          .pickIn(container.read(activeConversationProvider)),
    ).identicalTo(_otherModel);
    // The note names the model the chat stayed on, and marks its prompt as
    // never sent.
    final note = container.read(chatMessagesProvider).last;
    check(note.model).equals(_otherModel.id);
    check(note.metadata?['modelName']).equals('Other');
    check(note.metadata?[kHermesModelSwitchKeptKey]).equals(true);
  });

  // A chat begun with only a picture is named for it, not "New Hermes chat".
  // The gateway's status or session timed out before the prompt was sent: that
  // warned that Hermes may have finished it. From the API server the same error
  // is the run's own.
  for (final (name, service, code, mayHaveRun) in [
    (
      'the Desktop gateway',
      _UnsentDesktopApi(_noAnswer),
      AnswerErrorCode.timedOut,
      false,
    ),
    ('the API server', _SilentRunsApi(), AnswerErrorCode.hermesUnsure, true),
  ]) {
    test('a send that $name does not answer says ${code.name}', () async {
      final container = ProviderContainer(
        overrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWith((ref) {
            final database = AppDatabase(NativeDatabase.memory());
            ref.onDispose(() => unawaited(database.close()));
            return database;
          }),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
          hermesApiServiceProvider.overrideWithValue(service),
          selectedModelProvider.overrideWith(_SelectedHermesModel.new),
          reviewerModeProvider.overrideWithValue(false),
          webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
          imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
          codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
        ],
      );
      addTearDown(container.dispose);
      container.read(hermesConfigProvider);

      await durableSend(container, 'Sort the scratch folder', null);

      final error = container.read(chatMessagesProvider).last.error!;
      check(error.failure!.known).equals(code);
      check(error.turnMayHaveRun).equals(mayHaveRun);
    });
  }

  test('a Hermes send without words is titled by its files', () async {
    final image = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
    final service = _AnsweringResponsesHermesApi();
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        attachedFilesProvider.overrideWith(
          () => _Tray([
            FileUploadState(
              file: File('/synthetic/tray/chart.png'),
              fileName: 'chart.png',
              fileSize: 3,
              progress: 1,
              status: FileUploadStatus.completed,
              fileId: image,
              isImage: true,
              base64DataUrl: image,
            ),
          ]),
        ),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);
    await container.read(hermesCapabilitiesProvider.future);

    await durableSend(container, '', [image]);

    final asked = service.inputs.single as HermesMultimodalChatInput;
    check(asked.parts.single).isA<HermesInputImagePart>();
    check(container.read(chatMessagesProvider).first.content).equals('');
    check(
      container.read(activeConversationProvider)?.title,
    ).equals('chart.png');
  });

  // Files a host held for one Hermes connection go to that connection's
  // gateway only: a send that would reach another is refused before Hermes
  // hears anything.
  test('files held for another Hermes connection are not sent', () async {
    final image = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
    final service = _AnsweringResponsesHermesApi();
    final other = _AnsweringResponsesHermesApi(
      baseUrl: 'https://other-hermes.example',
    );
    // The same connection's client, built again (a setting of it changed).
    final rebuilt = _AnsweringResponsesHermesApi();
    final container = ProviderContainer(
      overrides: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
        hermesApiServiceProvider.overrideWithValue(service),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => const HermesCapabilities(inputImages: true),
        ),
        selectedModelProvider.overrideWith(_SelectedHermesModel.new),
        reviewerModeProvider.overrideWithValue(false),
        webSearchEnabledProvider.overrideWith(_NoWebSearch.new),
        imageGenerationEnabledProvider.overrideWith(_NoImageGeneration.new),
        codeInterpreterEnabledProvider.overrideWith(_NoCodeInterpreter.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesConfigProvider);
    await container.read(hermesCapabilitiesProvider.future);
    final states = [
      FileUploadState(
        file: File('/synthetic/held/chart.png'),
        fileName: 'chart.png',
        fileSize: 3,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: image,
        isImage: true,
        base64DataUrl: image,
      ),
    ];

    await check(
      durableSend(
        container,
        'What does the chart show?',
        [image],
        attachmentStates: states,
        filesHermesConnection: hermesConnectionIdentity(other.config),
      ),
    ).throws<HermesChatInputException>();
    check(service.inputs).isEmpty();
    check(other.inputs).isEmpty();

    await durableSend(
      container,
      'What does the chart show?',
      [image],
      attachmentStates: states,
      filesHermesConnection: hermesConnectionIdentity(rebuilt.config),
    );
    check(service.inputs).length.equals(1);
  });
}
