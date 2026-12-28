/// Hermes keeps every chat as a session: a new chat meant to be temporary does
/// not start there, and an open temporary one asks before it goes on there.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/account_change_chats.dart' show asToldTo;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

part 'temporary_chat_hermes_session_cases.dart';

const _home = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example.test',
);
const _harbor = Model(id: 'harbor', name: 'Harbor');
final _reef = DirectConnectionProfile(
  id: 'reef',
  name: 'The reef',
  adapterKey: kOllamaAdapterKey,
  baseUrl: 'http://reef.example.test:11434',
);

HermesConfig _configOf(HermesBackendMode mode) => HermesConfig(
  enabled: true,
  mode: mode,
  baseUrl: 'https://heron.example.test',
  apiKey: 'key',
  sessionKey: 'memory',
  connectionId: 'heron',
  name: 'Heron',
);

final class _Config extends HermesConfigController {
  _Config(this.mode);
  final HermesBackendMode mode;

  void use(String? profile) =>
      state = _configOf(mode).copyWith(desktopProfile: profile);

  @override
  HermesConfig build() => _configOf(mode);

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

/// The sessions a Hermes keeps: what was asked in each, oldest first.
mixin _Sessions on HermesApiService {
  final kept = <String, List<Map<String, dynamic>>>{};

  /// The session each turn went to.
  final wentTo = <String?>[];
  HermesConfig? inUse;
  int _made = 0;

  @override
  HermesConfig get config => inUse ?? super.config;
  int _rows = 0;

  String make() {
    final id = 'session-${++_made}';
    kept[id] = [];
    return id;
  }

  void take(String? id, String question, {int? before}) {
    wentTo.add(id);
    final rows = kept[id];
    if (rows == null) return;
    if (before != null) rows.removeWhere((row) => row['id'] as int >= before);
    rows
      ..add({'id': ++_rows, 'role': 'user', 'content': question})
      ..add({'id': ++_rows, 'role': 'assistant', 'content': 'Low at six.'});
  }

  List<Object?> asked(String id) => [
    for (final row in kept[id] ?? const [])
      if (row['role'] == 'user') row['content'],
  ];

  @override
  Future<Map<String, dynamic>?> getSession(String id) async =>
      kept.containsKey(id) ? {'id': id} : null;
}

/// The Hermes API: keeps what each run was told before its question.
final class _Api extends HermesApiService with _Sessions {
  _Api([HermesConfig? config])
    : super(
        config: config ?? _configOf(HermesBackendMode.responsesApi),
        dio: Dio(),
      );

  final runs = <(List<String> before, String question)>[];

  /// What comes back for a run's start, in place of the run.
  Object? startFails;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => make();

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    runs.add((
      [
        for (final said in conversationHistory ?? const [])
          '${said['content']}',
      ],
      input,
    ));
    if (startFails case final error?) throw error;
    take(sessionId, input);
    return 'run-${runs.length}';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream.fromIterable(const [
    HermesTokenDelta('Low at six.'),
    HermesRunDone(),
  ]);
}

/// Hermes Desktop: keeps what it was asked, and of which model.
final class _Desktop extends HermesApiService
    with _Sessions
    implements HermesDesktopTurnService {
  _Desktop()
    : super(config: _configOf(HermesBackendMode.desktopGateway), dio: Dio());

  final models = <String?>[];
  bool opensSessions = true;

  /// Whether the gateway took the prompt; where not, the turn ends without it.
  bool takesPrompts = true;

  /// Whether an edit cut the session, though the answer to that was lost.
  bool losesCuts = false;

  /// What the start of a turn waits for.
  Future<void>? hold;

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => [...?kept[id]];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async =>
      opensSessions ? make() : throw StateError('No session was opened.');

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
    models.add(options.model);
    await hold;
    if (takesPrompts) {
      take(
        sessionId,
        (input as HermesTextChatInput).text,
        before: truncateBeforeRowId,
      );
    } else if (losesCuts && truncateBeforeRowId != null) {
      kept[sessionId]!.removeWhere(
        (row) => row['id'] as int >= truncateBeforeRowId,
      );
    }
    return HermesResponseStream(
      events: Stream.fromIterable([
        if (takesPrompts) const HermesTokenDelta('Low at six.'),
        const HermesRunDone(),
      ]),
      sessionId: sessionId,
      promptAccepted: () => takesPrompts,
    );
  }
}

final class _Ollama implements DirectProviderAdapter {
  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) => DirectCompletionRun(
    id: 'run',
    profileId: profile.id,
    remoteModelId: request.remoteModelId,
    events: Stream.fromIterable(const [
      DirectContentDelta('At ten.'),
      DirectStreamDone(),
    ]),
    cancelToken: CancelToken(),
    done: Future.value(),
  );
}

final class _Connections extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => [_reef];
}

final class _Models extends Models {
  _Models(this.all);
  final List<Model> all;

  @override
  Future<List<Model>> build() async => all;
}

final class _Picked extends SelectedModel {
  @override
  Model? build() => null;
}

const _chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
const _begun = [
  ('user', 'High tide?'),
  ('assistant', 'At noon.'),
  ('user', 'And low?'),
  ('assistant', 'At six.'),
];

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

  final heron = hermesDesktopModel(
    modelId: 'heron-large',
    name: 'Heron Large',
    provider: 'marsh',
  );
  final egret = hermesDesktopModel(
    modelId: 'egret-small',
    name: 'Egret Small',
    provider: 'marsh',
  );
  late Model reef;

  /// The account's temporary chat, with [service] as the Hermes in use; a new
  /// chat where not [begun].
  Future<ProviderContainer> opened(
    HermesApiService service, {
    bool begun = true,
    bool enforced = false,
  }) async {
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    final models = DirectModelRegistry();
    reef = models.replaceProfileModels(_reef, [
      DirectRemoteModel(id: 'tides'),
    ]).single;
    final container = ProviderContainer(
      overrides: [
        directLocalDatabaseProvider.overrideWith((ref) {
          final database = AppDatabase(NativeDatabase.memory());
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        ...openWebUiStorageOpenOverrides(database: store),
        isAuthenticatedProvider2.overrideWithValue(true),
        activeServerProvider.overrideWith((_) async => _home),
        apiServiceProvider.overrideWithValue(
          ApiService(serverConfig: _home, workerManager: WorkerManager()),
        ),
        socketServiceProvider.overrideWithValue(null),
        hermesConfigProvider.overrideWith(() => _Config(service.config.mode)),
        hermesApiServiceProvider.overrideWithValue(service),
        temporaryChatEnforcedProvider.overrideWithValue(enforced),
        selectedModelProvider.overrideWith(_Picked.new),
        reviewerModeProvider.overrideWithValue(false),
        modelsProvider.overrideWith(
          () => _Models([_harbor, reef, heron, egret]),
        ),
        directConnectionProfilesProvider.overrideWith(_Connections.new),
        directModelRegistryProvider.overrideWithValue(models),
        directRunRegistryProvider.overrideWithValue(DirectRunRegistry()),
        directProviderAdapterRegistryProvider.overrideWithValue(
          DirectProviderAdapterRegistry([_Ollama()]),
        ),
        webSearchEnabledProvider.overrideWithBuild((_, _) => false),
        imageGenerationEnabledProvider.overrideWithBuild((_, _) => false),
        codeInterpreterEnabledProvider.overrideWithBuild((_, _) => false),
      ],
    );
    addTearDown(container.dispose);
    container
      ..read(hermesConfigProvider)
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {});
    await container.read(
      effectiveDirectConnectionProfilesFutureProvider.future,
    );
    await container.read(activeServerProvider.future);
    await container.read(modelsProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_home.id);
    if (begun) {
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: _chatId,
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: [
                for (final (index, (role, content)) in _begun.indexed)
                  ChatMessage(
                    id: 'm$index',
                    role: role,
                    content: content,
                    timestamp: DateTime.utc(2026),
                    metadata: {if (index > 0) 'parentId': 'm${index - 1}'},
                  ),
              ],
            ),
          );
    }
    return container;
  }

  void pick(ProviderContainer container, Model model) {
    container.read(selectedModelProvider.notifier).set(model);
    container.read(isManualModelSelectionProvider.notifier).set(true);
  }

  /// What the refused [turn] asks about.
  Future<EarlierMessages> askedBy(Future<void> turn) async {
    late final EarlierMessages earlier;
    await check(turn).throws<EarlierMessagesNotSent>(
      (it) => it.has((e) => earlier = e.earlier, 'earlier'),
    );
    return earlier;
  }

  final starts =
      <
        String,
        (
          Future<void> Function(ProviderContainer, EarlierMessagesYes?),
          (List<String>, String),
        )
      >{
        'message': (
          (c, yes) => durableSend(c, 'Low tide?', null, agreed: yes),
          (['High tide?', 'At noon.', 'And low?', 'At six.'], 'Low tide?'),
        ),
        'edit': (
          (c, yes) => resendEditedUserMessage(
            c,
            messageId: c
                .read(chatMessagesProvider)
                .where((message) => message.role == 'user')
                .elementAt(1)
                .id,
            newText: 'Spring tide?',
            agreed: yes,
          ),
          (['High tide?', 'At noon.'], 'Spring tide?'),
        ),
      };

  for (final MapEntry(key: what, value: (start, told)) in starts.entries) {
    test(
      'a $what takes the chat to the Hermes API only after a yes, the next '
      'one goes unasked, and what Hermes said asks before it goes on',
      () async {
        final service = _Api();
        final container = await opened(service);
        pick(container, heron);
        final earlier = await askedBy(start(container, null));
        check((
          earlier.server,
          earlier.model,
          earlier.goAlong,
          earlier.hermesKeeps,
        )).equals(('Heron', 'Heron Large', true, true));
        check(service.runs).isEmpty();

        // Another one is picked while the question is up.
        pick(container, reef);
        await start(container, EarlierMessagesYes(earlier));
        final (before, question) = service.runs.single;
        check(before).deepEquals(told.$1);
        check(question).equals(told.$2);
        check(container.read(activeConversationProvider)?.id).equals(_chatId);

        pick(container, heron);
        await durableSend(container, 'And neap?', null);
        check(service.runs).length.equals(2);
        for (final (model, server) in [(_harbor, 'Home'), (reef, 'The reef')]) {
          final next = earlierMessagesNotSent(container, model: model)!;
          check((next.server, next.hermesKeeps)).equals((server, false));
        }

        // With somebody else's answer in it, the chat is new to Hermes again.
        pick(container, reef);
        final onReef = await askedBy(
          durableSend(container, 'And there?', null),
        );
        await durableSend(
          container,
          'And there?',
          null,
          agreed: EarlierMessagesYes(onReef),
        );
        pick(container, heron);
        check(earlierMessagesNotSent(container)?.goAlong).equals(true);
      },
    );

    test('a $what on Hermes Desktop, which takes nothing along, says once in a '
        'chat that Hermes keeps it', () async {
      final service = _Desktop();
      final container = await opened(service);
      pick(container, heron);
      final earlier = await askedBy(start(container, null));
      check((earlier.server, earlier.goAlong, earlier.hermesKeeps))
          .equals(('Heron', false, true));
      check(service.models).isEmpty();

      pick(container, egret);
      await start(container, EarlierMessagesYes(earlier));
      check(service.models).deepEquals(['heron-large']);
      await durableSend(container, 'And neap?', null);
      check(service.models).deepEquals(['heron-large', 'egret-small']);

      pick(container, reef);
      final onReef = await askedBy(durableSend(container, 'And there?', null));
      await durableSend(
        container,
        'And there?',
        null,
        agreed: EarlierMessagesYes(onReef),
      );
      pick(container, heron);
      check(earlierMessagesNotSent(container)).isNull();
      // An edit cuts Hermes's answers away. It has kept them all the same.
      await resendEditedUserMessage(
        container,
        messageId: container.read(chatMessagesProvider).first.id,
        newText: 'Any tide?',
      );
      check(service.models).length.equals(3);
    });
  }

  test('what Hermes answers or asks in such a chat is not announced while the '
      'chat is on screen, and is once it is not', () async {
    final container = await opened(_Desktop());
    final finished = <AppNotification>[];
    final completions = container
        .read(hermesRunRegistryProvider)
        .completions
        .listen((turn) => finished.add(appNotificationForHermesTurn(turn)!));
    addTearDown(completions.cancel);
    // Begun on a connection of this device's.
    final open = container.read(activeConversationProvider.notifier);
    open.set(asToldTo(container.read(activeConversationProvider)!, _reef));
    void show(String? chat) =>
        container.read(shownChatsProvider.notifier).show('page', chat);
    show(_chatId);
    pick(container, heron);
    final earlier = await askedBy(durableSend(container, 'Low tide?', null));
    await durableSend(
      container,
      'Low tide?',
      null,
      agreed: EarlierMessagesYes(earlier),
    );
    await pumpEventQueue();
    final waiting = appNotificationForWaitingPrompt(
      const WaitingPromptOpened(
        'heron:1',
        scope: NotificationScope.hermes('heron'),
        chatId: 'session-1',
        group: 'hermes:session-1',
      ),
      '1',
    );
    final alerts = [finished.single, waiting];
    List<bool> viewing() => [
      for (final alert in alerts)
        container.read(activeViewProvider).isViewing(alert),
    ];
    check(finished.single.sourceId).equals('session-1');
    check(viewing()).deepEquals([true, true]);
    // Under another page, or with the app away.
    show(null);
    check(viewing()).deepEquals([false, false]);
    show(_chatId);
    check(viewing()).deepEquals([true, true]);
    // Another chat has nothing to do with the session.
    open.clear();
    check(viewing()).deepEquals([false, false]);
  });

  test('Hermes gives no answer again in such a chat, so nothing is asked '
      'about', () async {
    final service = _Api();
    final container = await opened(service);
    pick(container, heron);
    await check(regenerateHistoricalMessageById(container, 'm3'))
        .throws<ChatBackendNotReadyException>();
    check(container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals([for (final (_, words) in _begun) words]);
    check(service.runs).isEmpty();
  });

  test(
    'a turn Hermes Desktop never began leaves the chat told to no one new',
    () async {
      final service = _Desktop()..opensSessions = false;
      final container = await opened(service);
      pick(container, heron);
      final earlier = await askedBy(durableSend(container, 'Low tide?', null));
      try {
        await durableSend(
          container,
          'Low tide?',
          null,
          agreed: EarlierMessagesYes(earlier),
        );
      } catch (_) {}
      check(service.models).isEmpty();
      check(earlierMessagesNotSent(container)?.hermesKeeps).equals(true);
      // Its words are in the chat, and were for Hermes alone.
      check(container.read(chatMessagesProvider).map((m) => m.content))
          .contains('Low tide?');
      check(earlierMessagesNotSent(container, model: _harbor)).isNotNull();
    },
  );

  test('a turn that ends before Hermes Desktop takes its prompt leaves the '
      'chat told to no one new', () async {
    final service = _Desktop()..takesPrompts = false;
    final container = await opened(service);
    pick(container, heron);
    final earlier = await askedBy(durableSend(container, 'Low tide?', null));
    await durableSend(
      container,
      'Low tide?',
      null,
      agreed: EarlierMessagesYes(earlier),
    );
    check(service.models).length.equals(1);
    check(earlierMessagesNotSent(container)?.hermesKeeps).equals(true);
    check(earlierMessagesNotSent(container, model: _harbor)).isNotNull();
  });

  test('an answer to a stopped turn that comes late leaves the chat to whoever '
      'was asked since', () async {
    final taken = Completer<void>();
    final service = _Desktop()..hold = taken.future;
    final container = await opened(service);
    pick(container, heron);
    final earlier = await askedBy(durableSend(container, 'Low tide?', null));
    final stopped = durableSend(
      container,
      'Low tide?',
      null,
      agreed: EarlierMessagesYes(earlier),
    );
    while (service.models.isEmpty) {
      await pumpEventQueue();
    }
    container.read(stopGenerationProvider)();
    await pumpEventQueue();

    pick(container, reef);
    final onReef = await askedBy(durableSend(container, 'And there?', null));
    await durableSend(
      container,
      'And there?',
      null,
      agreed: EarlierMessagesYes(onReef),
    );
    taken.complete();
    await stopped;
    check(earlierMessagesNotSent(container)).isNull();
    check(earlierMessagesNotSent(container, model: _harbor)).isNotNull();
  });

  DioException failed(DioExceptionType type, {int? status}) {
    final request = RequestOptions(path: '/v1/runs');
    return DioException(
      requestOptions: request,
      type: type,
      response: status == null
          ? null
          : Response(requestOptions: request, statusCode: status),
    );
  }

  for (final (what, error, told) in [
    ('refuses', failed(DioExceptionType.badResponse, status: 422), false),
    ('is never reached for', failed(DioExceptionType.connectionTimeout), false),
    ('says nothing about', failed(DioExceptionType.receiveTimeout), true),
    (
      'saves for later',
      HermesApiException(
        requestOptions: RequestOptions(path: '/v1/runs'),
        statusCode: 503,
        code: HermesApiErrorCode.admissionQueued,
      ),
      true,
    ),
  ]) {
    test('a run the Hermes API $what leaves the chat '
        '${told ? 'told to it' : 'told to no one new'}', () async {
      final service = _Api()..startFails = error;
      final container = await opened(service);
      pick(container, heron);
      final earlier = await askedBy(durableSend(container, 'Low tide?', null));
      await durableSend(
        container,
        'Low tide?',
        null,
        agreed: EarlierMessagesYes(earlier),
      );
      check(service.runs).length.equals(1);
      check(earlierMessagesNotSent(container) == null).equals(told);
      check(earlierMessagesNotSent(container, model: _harbor)).isNotNull();
    });
  }

  _sessionCases(
    opened: opened,
    pick: pick,
    askedBy: askedBy,
    heron: heron,
    reef: () => reef,
  );

  group('a new chat with Temporary Chat on', () {
    test('is not started, and goes once the switch is off', () async {
      final service = _Api();
      final container = await opened(service, begun: false);
      pick(container, heron);
      container.read(temporaryChatEnabledProvider.notifier).set(true);
      await check(durableSend(container, 'Low tide?', null))
          .throws<HermesTemporaryChatException>();
      check(service.runs).isEmpty();
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(activeConversationProvider)).isNull();

      container.read(temporaryChatEnabledProvider.notifier).set(false);
      await durableSend(container, 'Low tide?', null);
      check(service.runs).length.equals(1);
    });

    test('starts where the account may have no other: its server\'s rule is '
        'not about Hermes, and the switch can\'t be turned off', () async {
      final service = _Api();
      final container = await opened(service, begun: false, enforced: true);
      pick(container, heron);
      await durableSend(container, 'Low tide?', null);
      check(service.runs).length.equals(1);
    });
  });
}
