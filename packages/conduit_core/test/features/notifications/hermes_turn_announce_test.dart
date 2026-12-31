import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart'
    show kHermesBotTitleMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/features/push/services/hermes_push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:conduit_core/features/push/services/push_backend_factory.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDashboardResponse;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

part 'hermes_turn_announce_plugin.dart';

const _config = HermesConfig(
  enabled: true,
  connectionId: 'conn-1',
  name: 'Home',
  baseUrl: 'https://hermes.example',
  apiKey: 'key',
  sessionKey: 'memory',
);

final class _FixedHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => _config;

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// A Runs-mode Hermes that answers [events] for every run, or keeps the run
/// going until it is stopped when [events] is null.
final class _ScriptedHermesApi extends HermesApiService {
  _ScriptedHermesApi(this.events) : super(config: _config, dio: Dio());

  final List<HermesRunEvent>? events;
  final Completer<void> started = Completer<void>();

  /// The open run's events, once it streams, when [events] is null.
  final Completer<StreamController<HermesRunEvent>> streaming = Completer();

  /// The title Hermes lists for each session once its run streams, as it
  /// titles a chat at the start of a turn.
  String? titleOnceRun;
  bool _titled = false;

  /// What the run ended with, for a check of it.
  String? output;
  int listed = 0;

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async {
    listed++;
    final title = _titled ? titleOnceRun : null;
    return [
      for (final id in ['s-1', 'session-new'])
        <String, dynamic>{'id': id, 'title': ?title},
    ];
  }

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session-new';

  /// What comes back for a run that is asked for, in place of one.
  DioException? runFails;

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    if (runFails case final failure?) throw failure;
    if (!started.isCompleted) started.complete();
    return 'run-1';
  }

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {}

  /// How many checks of a run don't reach Hermes.
  int outOfReach = 0;

  /// How long the first check of a run takes: the turn's check of an
  /// earlier one.
  Duration getRunDelay = Duration.zero;

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) {
    if (outOfReach > 0) {
      outOfReach--;
      return Future.error(const SocketException('Network is unreachable'));
    }
    final delay = getRunDelay;
    getRunDelay = Duration.zero;
    return Future<Map<String, dynamic>>.delayed(
      delay,
      () => <String, dynamic>{
        'id': runId,
        'status': 'completed',
        'output': ?output,
      },
    );
  }

  @override
  Future<void> renameSession(String id, String title) async {}

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) {
    // Resumed after a drop, the stream has nothing more.
    final scripted = _titled && events != null
        ? const <HermesRunEvent>[]
        : events;
    _titled = true;
    if (scripted != null) return Stream<HermesRunEvent>.fromIterable(scripted);
    final open = StreamController<HermesRunEvent>();
    addTearDown(open.close);
    if (!streaming.isCompleted) streaming.complete(open);
    return open.stream;
  }
}

/// The list as [account] has it: the server's chat has another name by now.
final class _Listed extends Conversations {
  _Listed(this.account);

  final String account;

  @override
  Future<List<Conversation>> build() async => [
    withChatStorageProvenance(
      Conversation(
        id: 'server-chat',
        title: 'High tide',
        createdAt: DateTime.utc(2026, 10, 10),
        updatedAt: DateTime.utc(2026, 10, 10),
      ),
      ChatStorageKind.openWebUi,
    ),
  ];

  @override
  String? openWebUiAccountOf(List<Conversation> rows) => account;
}

final class _Host implements BackgroundExecutionPort {
  final asked = <String>[];

  @override
  Future<void> begin(List<String> ids) async => asked.add('begin');

  @override
  Future<void> end(List<String> ids) async => asked.add('end');
}

/// A Desktop Gateway connection: not an API server service. Only what a
/// turn reads before its run is answered; the run itself is never reached.
final class _DesktopTurns
    implements HermesBackendService, HermesDesktopTurnService {
  @override
  HermesConfig get config => _config;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

ProviderContainer _container(
  HermesBackendService service, {
  List<String>? watched,
  List<String>? unwatched,
  PushHermesSessionWatch? watch,
  HermesPushWatches? watches,
  PushState? push,
  List<Override> host = const [],
  bool callLive = false,
  DatabaseManager? databases,
}) => ProviderContainer(
  overrides: [
    ...host,
    if (callLive) chatVoiceModeControllerProvider.overrideWith(_LiveCall.new),
    if (watches != null) hermesPushWatchesProvider.overrideWithValue(watches),
    if (push != null) pushStateIfUsedProvider.overrideWithValue(push),
    if (watched != null)
      pushHermesSessionWatchProvider.overrideWithValue(
        (connectionId, sessionId) => watched.add('$connectionId $sessionId'),
      )
    else if (watch != null)
      pushHermesSessionWatchProvider.overrideWithValue(watch),
    if (unwatched != null)
      pushHermesSessionUnwatchProvider.overrideWithValue(
        (connectionId, sessionId) => unwatched.add('$connectionId $sessionId'),
      ),
    openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
    if (databases != null) databaseManagerProvider.overrideWithValue(databases),
    appDatabaseProvider.overrideWith((ref) {
      if (databases != null) return databases.openForServerId('account-1');
      final database = AppDatabase(NativeDatabase.memory());
      ref.onDispose(() => unawaited(database.close()));
      return database;
    }),
    apiServiceProvider.overrideWithValue(null),
    socketServiceProvider.overrideWithValue(null),
    hermesConfigProvider.overrideWith(_FixedHermesConfig.new),
    hermesApiServiceProvider.overrideWithValue(service),
  ],
);

/// Stores that belong to an account.
DatabaseManager _accountDatabases() => DatabaseManager(
  databaseDirectory: () => throw StateError('no files here'),
  openDatabase: (_) => AppDatabase(NativeDatabase.memory()),
);

/// Push is on for the connection, and asks for [events].
PushState _pushOf(List<String> events) => PushState(
  enabled: true,
  targets: {
    PushTarget.hermesScope('conn-1'): PushTargetState(
      target: const HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.responsesApi,
      ),
      status: PushStatus.on,
      events: events,
    ),
  },
);

/// Runs one turn in the native Hermes chat of session `s-1`, and returns
/// what the run registry announced.
Future<List<HermesTurnCompletion>> _runTurn(
  ProviderContainer container, {
  Future<void> Function(HermesRunRegistry registry)? whileRunning,
  bool inOpenWebUiChat = false,
  bool temporary = false,
  Map<String, Object> metadata = const <String, Object>{},
  bool voiceCall = false,
}) async {
  final registry = container.read(hermesRunRegistryProvider);
  final announced = <HermesTurnCompletion>[];
  final subscription = registry.completions.listen(announced.add);
  addTearDown(subscription.cancel);
  final placeholder = ChatMessage(
    id: 'assistant-1',
    role: 'assistant',
    content: '',
    timestamp: DateTime.utc(2026, 10, 10),
    isStreaming: true,
    metadata: const <String, dynamic>{'transport': kHermesTransport},
  );
  final conversation = temporary
      ? Conversation(
          id: 'local:temporary-1',
          title: 'Tides',
          createdAt: DateTime.utc(2026, 10, 10),
          updatedAt: DateTime.utc(2026, 10, 10),
          messages: <ChatMessage>[placeholder],
        )
      : inOpenWebUiChat
      ? withChatStorageProvenance(
          Conversation(
            id: 'server-chat',
            title: 'Server chat',
            createdAt: DateTime.utc(2026, 10, 10),
            updatedAt: DateTime.utc(2026, 10, 10),
            messages: <ChatMessage>[placeholder],
          ),
          ChatStorageKind.openWebUi,
        )
      : markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_s-1',
            title: 'Refactor plan',
            createdAt: DateTime.utc(2026, 10, 10),
            updatedAt: DateTime.utc(2026, 10, 10),
            messages: <ChatMessage>[placeholder],
            metadata: <String, dynamic>{
              'backend': 'hermes',
              'hermesSessionId': 's-1',
              ...metadata,
            },
          ),
        );
  container.read(activeConversationProvider.notifier).set(conversation);
  container.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
    placeholder,
  ]);
  final dispatch = dispatchHermesRunFromChatForTest(
    container,
    assistantMessageId: placeholder.id,
    assistantSeed: placeholder,
    input: 'go',
    existingMessages: const <ChatMessage>[],
    voiceCall: voiceCall,
  );
  await whileRunning?.call(registry);
  await dispatch;
  await Future<void>.delayed(Duration.zero);
  // However it ended, nothing holds the app for it any more.
  check(container.read(localChatGenerationActiveProvider)).isFalse();
  return announced;
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
  });
  tearDown(() {
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  test('a finished turn is announced with its connection', () async {
    final container = _container(
      _ScriptedHermesApi(<HermesRunEvent>[
        // More than a notification reads of an answer.
        HermesReasoningDelta('Which tests? ' * 400),
        const HermesTokenDelta('Done. Tests pass.'),
        const HermesRunDone(),
      ]),
    );
    addTearDown(container.dispose);

    final announced = await _runTurn(container);

    check(announced).length.equals(1);
    final turn = announced.single;
    check(turn.connectionId).equals('conn-1');
    check(turn.sessionId).isNotEmpty();
    check(turn.failed).isFalse();
    check(turn.message.content).contains('Done. Tests pass.');

    final notification = appNotificationForHermesTurn(turn)!;
    check(notification.body).equals('Done. Tests pass.');
    check(notification.kind).equals(NotificationKind.chatCompletion);
    check(notification.scope).equals('hermes:conn-1');
    check(notification.sourceId).equals(turn.sessionId);
    check(notification.group).equals('hermes:${turn.sessionId}');
    check(notification.dedupKey).equals(
      'hermes:conn-1|hermes:${turn.sessionId}:assistant-1:${turn.runId}',
    );
    // The push for this turn keys on the server's turn id.
    check(notification.sharesPushDedupKey).isFalse();
  });

  // A run ends with the agent's last message alone.
  for (final (how, end) in [
    ('told by its stream', const [
      HermesFinalOutput('Low tide is at noon.'),
      HermesRunDone(),
    ]),
    ('read after a lost stream', const <HermesRunEvent>[]),
  ]) {
    test('words before a tool stay in the chat and are announced, the end '
        '$how', () async {
      final service = _ScriptedHermesApi(<HermesRunEvent>[
        const HermesTokenDelta('I look it up.'),
        const HermesToolProgress(toolName: 'web_search', done: false),
        const HermesToolProgress(toolName: 'web_search', done: true),
        const HermesTokenDelta('\n\nLow tide'),
        ...end,
      ])..output = 'Low tide is at noon.';
      final container = _container(service);
      addTearDown(container.dispose);

      final turn = (await _runTurn(container)).single;

      const whole = 'I look it up.\n\nLow tide is at noon.';
      check(turn.message.content).equals(whole);
      check(container.read(activeConversationProvider)!.messages.last.content)
          .equals(whole);
    });
  }

  fakeTimeTest('a turn whose Hermes is out of reach holds the app only while it '
      'can be reached, and is announced once, whole', () async {
    final host = _Host();
    final api = _ScriptedHermesApi(const <HermesRunEvent>[])
      ..output = 'Low tide is at noon.'
      ..outOfReach = 4;
    final container = _container(
      api,
      host: [answerHoldHostProvider.overrideWithValue(host)],
    )..listen(answerHoldProvider, (_, _) {});
    addTearDown(container.dispose);

    final turn = (await _runTurn(container)).single;
    check(turn.failed).isFalse();
    check(turn.message.content).equals('Low tide is at noon.');
    await Future<void>.delayed(kAnswerHoldTail);
    check(host.asked).deepEquals(['begin', 'end', 'begin', 'end']);
  });

  // Hermes titles a chat during its turn. A gateway that announces no title
  // still lists it once the turn is over, and the open chat takes it.
  test('a finished turn reads the session list again', () async {
    final service = _ScriptedHermesApi(const <HermesRunEvent>[
      HermesTokenDelta('Low tide is at noon.'),
      HermesRunDone(),
    ])..titleOnceRun = 'Tide pool survey';
    final container = _container(service);
    addTearDown(container.dispose);
    container.listen(hermesSessionsProvider, (_, _) {});
    await container.read(hermesSessionsProvider.future);
    final before = service.listed;

    await _runTurn(container);
    await container.read(hermesSessionsProvider.future);

    check(service.listed).isGreaterThan(before);
    check(
      container.read(activeConversationProvider)?.title,
    ).equals('Tide pool survey');
  });

  group('a finished turn names the chat as it is called by then', () {
    /// Runs a turn in `s-1` that Hermes titles [title] while it streams,
    /// [during] it before the session list is read again.
    Future<HermesTurnCompletion> titledTurn(
      ProviderContainer container,
      _ScriptedHermesApi service, {
      Map<String, Object> metadata = const <String, Object>{},
      void Function()? during,
    }) async {
      container.listen(hermesSessionsProvider, (_, _) {});
      await container.read(hermesSessionsProvider.future);
      final announced = await _runTurn(
        container,
        metadata: metadata,
        whileRunning: (_) async {
          final live = await service.streaming.future;
          during?.call();
          container.invalidate(hermesSessionsProvider);
          await container.read(hermesSessionsProvider.future);
          live
            ..add(const HermesTokenDelta('Low tide is at noon.'))
            ..add(const HermesRunDone());
          unawaited(live.close());
        },
      );
      return announced.single;
    }

    test('the open chat, by the title Hermes gave it', () async {
      final service = _ScriptedHermesApi(null)
        ..titleOnceRun = 'Tide pool survey';
      final container = _container(service);
      addTearDown(container.dispose);

      final turn = await titledTurn(container, service);

      check(
        appNotificationForHermesTurn(turn)!.title,
      ).equals('Tide pool survey');
    });

    // The session list is not read for the title: reading a list nobody
    // shows fetches it again once a turn's end has invalidated it.
    test('a turn\'s end reads no session list nobody shows', () async {
      final service = _ScriptedHermesApi(const <HermesRunEvent>[
        HermesTokenDelta('Low tide is at noon.'),
        HermesRunDone(),
      ]);
      final container = _container(service);
      addTearDown(container.dispose);
      // Listed once, as a sidebar shown earlier did, then invalidated by an
      // earlier turn's end with nobody listening.
      await container.read(hermesSessionsProvider.future);
      container.invalidate(hermesSessionsProvider);
      final before = service.listed;

      final announced = await _runTurn(container);

      check(announced).length.equals(1);
      check(service.listed).equals(before);
    });

    test('a chat no longer open, by its title in a list read', () async {
      final service = _ScriptedHermesApi(null)
        ..titleOnceRun = 'Tide pool survey';
      final container = _container(service);
      addTearDown(container.dispose);

      final turn = await titledTurn(
        container,
        service,
        during: () =>
            container.read(activeConversationProvider.notifier).set(null),
      );

      check(
        appNotificationForHermesTurn(turn)!.title,
      ).equals('Tide pool survey');
    });

    // A gateway that announces no titles (Runs mode): the name the user
    // gave the chat while it answered, though another chat is open by the
    // time it ends.
    test('a chat renamed here while it answered, then left', () async {
      final service = _ScriptedHermesApi(null);
      final container = _container(service);
      addTearDown(container.dispose);

      final announced = await _runTurn(
        container,
        whileRunning: (_) async {
          final live = await service.streaming.future;
          await container
              .read(hermesSessionsProvider.notifier)
              .rename('s-1', 'Lakeside lunch');
          container.read(activeConversationProvider.notifier).set(null);
          live
            ..add(const HermesTokenDelta('Bring a blanket.'))
            ..add(const HermesRunDone());
          unawaited(live.close());
        },
      );

      check(
        appNotificationForHermesTurn(announced.single)!.title,
      ).equals('Lakeside lunch');
    });

    // Titles are kept per connection: a switch or a sign-out gives a new
    // service, which knows none of the last one's, though a session there
    // has the same id.
    test('a title listed on another connection is not used', () async {
      final before = _ScriptedHermesApi(null)
        ..titleOnceRun = 'Tide pool survey';
      final first = _container(before);
      addTearDown(first.dispose);
      await titledTurn(first, before);

      final after = _ScriptedHermesApi(null);
      final second = _container(after);
      addTearDown(second.dispose);
      final turn = await titledTurn(
        second,
        after,
        during: () =>
            second.read(activeConversationProvider.notifier).set(null),
      );

      check(appNotificationForHermesTurn(turn)!.title).equals('Refactor plan');
    });

    test('a Bot Chat, by its bot', () async {
      final service = _ScriptedHermesApi(null)
        ..titleOnceRun = 'Tide pool survey';
      final container = _container(service);
      addTearDown(container.dispose);

      final turn = await titledTurn(
        container,
        service,
        metadata: const <String, Object>{kHermesBotTitleMetadataKey: 'Skipper'},
      );

      check(appNotificationForHermesTurn(turn)!.title).equals('Skipper');
    });
  });

  test('a regenerated reply notifies as a new one', () async {
    Future<HermesTurnCompletion> run(String reply) async {
      final container = _container(
        _ScriptedHermesApi(<HermesRunEvent>[
          HermesTokenDelta(reply),
          const HermesRunDone(),
        ]),
      );
      addTearDown(container.dispose);
      return (await _runTurn(container)).single;
    }

    // Both write into assistant-1 of the same session.
    final first = await run('First answer.');
    final regenerated = await run('Second answer.');
    check(regenerated.message.id).equals(first.message.id);
    check(
      appNotificationForHermesTurn(regenerated)!.dedupKey,
    ).not((it) => it.equals(appNotificationForHermesTurn(first)!.dedupKey));
  });

  // A desktop-mode chat on a session authority runs as a `local` session the
  // plugin can't tell from Hermes Desktop's own: the watch is what says it
  // is Conduit's.
  for (final desktop in [false, true]) {
    test('a turn in a native Hermes chat is watched for push '
        '(${desktop ? 'Desktop Gateway' : 'API server'})', () async {
      final watched = <String>[];
      final container = _container(
        desktop
            ? _DesktopTurns()
            : _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
        watched: watched,
      );
      addTearDown(container.dispose);

      await _runTurn(container);

      check(watched).deepEquals(['conn-1 s-1']);
    });

    // A spoken reply mid-call is heard: it does not also notify, by a push
    // or by the app's own alert when the call runs in the background.
    test('a voice call\'s turn in a native Hermes chat ends its watch, and '
        'is not announced '
        '(${desktop ? 'Desktop Gateway' : 'API server'})', () async {
      final watched = <String>[];
      final unwatched = <String>[];
      final container = _container(
        desktop
            ? _DesktopTurns()
            : _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
        watched: watched,
        unwatched: unwatched,
        callLive: true,
      );
      addTearDown(container.dispose);
      container.read(chatVoiceModeControllerProvider);

      final announced = await _runTurn(container, voiceCall: true);

      check(watched).isEmpty();
      check(unwatched).deepEquals(['conn-1 s-1']);
      check(announced).isEmpty();
      // The Desktop Gateway fake runs no turn; the API server's ends well.
      if (!desktop) _checkFinished(container);
    });
  }

  // Hanging up leaves a reply running: once its own call has ended it is an
  // ordinary answer, told by the app's own alert like a typed one, even when
  // a newer call is live by then.
  for (final newerCall in [false, true]) {
    test('a call\'s reply that finishes after hang-up is announced'
        '${newerCall ? ', with a newer call live' : ''}', () async {
      final service = _ScriptedHermesApi(null);
      final container = _container(
        service,
        unwatched: <String>[],
        callLive: true,
      );
      addTearDown(container.dispose);
      container.read(chatVoiceModeControllerProvider);

      final announced = await _runTurn(
        container,
        voiceCall: true,
        whileRunning: (_) async {
          final run = await service.streaming.future;
          _call(container).end();
          if (newerCall) _call(container).callAgain();
          run
            ..add(const HermesTokenDelta('Low tide is at noon.'))
            ..add(const HermesRunDone());
        },
      );

      _checkFinished(container);
      check(announced).length.equals(1);
      check(announced.single.message.content).contains('Low tide is at noon.');
    });
  }

  // The Mac holds no push subscription: its turns are watched for whichever
  // devices are subscribed on the profile, by the phone's own watch code.
  group('a host without push (the Mac)', () {
    for (final desktop in [false, true]) {
      final kind = desktop ? 'Desktop Gateway' : 'API server';
      late _PluginEndpoint endpoint;
      late _PluginDashboard dashboard;

      ProviderContainer mac() {
        endpoint = _PluginEndpoint();
        dashboard = _PluginDashboard();
        final container = _container(
          desktop
              ? _DesktopTurns()
              : _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
          host: _macHost(endpoint, dashboard, desktop: desktop),
        );
        addTearDown(container.dispose);
        return container;
      }

      List<Object?> sent() => desktop ? dashboard.bodies : endpoint.bodies;

      test('a turn it starts is watched ($kind)', () async {
        final container = mac();
        await _runTurn(container);
        await pumpEventQueue();
        check(sent()).deepEquals([
          {'op': 'watch', 'session_id': 's-1', 'ttl': 21600},
        ]);
        if (!desktop) {
          check(
            endpoint.paths,
          ).deepEquals(['https://hermes.example/api/platforms/conduit/events']);
        }
      });

      const unwatch = {'op': 'unwatch', 'session_id': 's-1'};
      const watch = {'op': 'watch', 'session_id': 's-1', 'ttl': 21600};

      // Only the plugin knows whether another device watched the chat since:
      // no earlier answer stands for a later turn.
      test('every turn of a voice call ends the watch, and the next typed '
          'turn watches again ($kind)', () async {
        final container = mac();
        await _runTurn(container, voiceCall: true);
        await _runTurn(container, voiceCall: true);
        await pumpEventQueue();
        check(sent()).deepEquals([unwatch, unwatch]);
        await _runTurn(container);
        await _runTurn(container, voiceCall: true);
        await pumpEventQueue();
        check(sent()).deepEquals([unwatch, unwatch, watch, unwatch]);
      });

      test('a plugin too old to end a watch lets the call go on, and is left '
          'alone for an hour ($kind)', () async {
        var now = DateTime.utc(2026, 12, 17, 9);
        endpoint = _PluginEndpoint()..unknownOp = true;
        dashboard = _PluginDashboard()..unknownOp = true;
        // A turn that runs to its end on either kind: the plugin's answer
        // still comes through the kind's own route.
        final container = _container(
          _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
          watches: HermesPushWatches(now: () => now),
          host: _macHost(endpoint, dashboard, desktop: desktop),
        );
        addTearDown(container.dispose);
        await _runTurn(container, voiceCall: true);
        _checkFinished(container);
        await _runTurn(container, voiceCall: true);
        await pumpEventQueue();
        check(sent()).deepEquals([unwatch]);
        now = now.add(HermesPushWatches.unwatchRetryAfter);
        await _runTurn(container, voiceCall: true);
        await pumpEventQueue();
        check(sent()).deepEquals([unwatch, unwatch]);
      });

      test('a refused watch leaves the turn to finish ($kind)', () async {
        final container = mac();
        endpoint.refuse = true;
        dashboard.refuse = true;
        final announced = await _runTurn(container);
        await pumpEventQueue();
        check(announced).length.equals(1);
        check(sent()).length.equals(1);
      });
    }
  });

  // The daemon keeps a connection's id across an edit: an answer its old
  // server sends late must not count for the new one.
  test('a late answer from an edited Mac connection\'s old server leaves the '
      'new one alone', () async {
    final held = Completer<void>();
    final dashboard = _PluginDashboard()
      ..unknownOp = true
      ..holding = held.future;
    final container = _editableMac(
      _PluginFactory(_PluginEndpoint(), dashboard),
    );
    addTearDown(container.dispose);
    final unwatch = container.read(pushHermesSessionUnwatchProvider);
    final answered = unwatch('conn-1', 's-1');
    await pumpEventQueue();
    check(dashboard.bodies).length.equals(1);
    container
        .read(_dashboardAddress.notifier)
        .moveTo('https://hermes-new.example/v1');
    await pumpEventQueue();
    held.complete();
    await answered;
    dashboard
      ..unknownOp = false
      ..holding = null;
    check(unwatch('conn-1', 's-1')).isNotNull();
  });

  // A request still queued behind the session's previous one when the
  // connection moves belongs to the old server: it is dropped, with no
  // request and no client opened for it.
  test('a request queued when a Mac connection moves is dropped', () async {
    final held = Completer<void>();
    final dashboard = _PluginDashboard()
      ..unknownOp = true
      ..holding = held.future;
    final factory = _PluginFactory(_PluginEndpoint(), dashboard);
    final container = _editableMac(factory);
    addTearDown(container.dispose);
    final unwatch = container.read(pushHermesSessionUnwatchProvider);
    final first = unwatch('conn-1', 's-1');
    final queued = unwatch('conn-1', 's-1');
    await pumpEventQueue();
    check(dashboard.bodies).length.equals(1);
    container
        .read(_dashboardAddress.notifier)
        .moveTo('https://hermes-new.example/v1');
    await pumpEventQueue();
    held.complete();
    await first;
    await queued;
    await pumpEventQueue();
    check(dashboard.bodies).length.equals(1);
    check(factory.opens).equals(1);
    dashboard.unknownOp = false;
    check(unwatch('conn-1', 's-1')).isNotNull();
  });

  test('a watch the old server answers after a Mac connection moved '
      'records nothing', () async {
    final held = Completer<void>();
    final dashboard = _PluginDashboard()..holding = held.future;
    final watches = HermesPushWatches();
    final container = _editableMac(
      _PluginFactory(_PluginEndpoint(), dashboard),
      watches: watches,
    );
    addTearDown(container.dispose);
    container.read(pushHermesSessionWatchProvider)('conn-1', 's-1');
    await pumpEventQueue();
    check(dashboard.bodies).length.equals(1);
    container
        .read(_dashboardAddress.notifier)
        .moveTo('https://hermes-new.example/v1');
    await pumpEventQueue();
    held.complete();
    await pumpEventQueue();
    check(watches.isWatched('conn-1', 's-1')).isFalse();
  });

  // A session's watch and unwatch reach the plugin in the order the turns
  // sent them, each once the one before has answered: an unwatch landing
  // late would otherwise end a newer turn's watch.
  group('a call turn and a typed turn whose requests overlap (Mac)', () {
    _Overlap run({required bool callFirst}) {
      late _Overlap result;
      fakeAsync((async) {
        final held = Completer<void>();
        final dashboard = _PluginDashboard()..holding = held.future;
        final watches = HermesPushWatches();
        final container = _container(
          _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
          watches: watches,
          host: _macHost(_PluginEndpoint(), dashboard, desktop: true),
        );
        // Each turn's run starts at the wait's cap, its request unanswered.
        unawaited(_runTurn(container, voiceCall: callFirst));
        async.elapse(const Duration(seconds: 5));
        unawaited(_runTurn(container, voiceCall: !callFirst));
        async.elapse(const Duration(seconds: 5));
        final whileHeld = [...dashboard.bodies];
        held.complete();
        async.elapse(const Duration(seconds: 1));
        result = (
          whileHeld: whileHeld,
          sent: [...dashboard.bodies],
          watched: watches.isWatched('conn-1', 's-1'),
        );
        container.dispose();
        async.flushTimers();
      });
      return result;
    }

    const unwatch = {'op': 'unwatch', 'session_id': 's-1'};
    const watch = {'op': 'watch', 'session_id': 's-1', 'ttl': 21600};

    // The plugin may already have ended the watch: a typed turn starting
    // while the call's unwatch is unanswered can't count on it, so it waits
    // for its own watch and alerts itself if that comes too late.
    test('a typed turn while a call\'s unwatch is unanswered counts as '
        'unwatched', () {
      fakeAsync((async) {
        final held = Completer<void>();
        final dashboard = _PluginDashboard();
        final watches = HermesPushWatches();
        final container = _container(
          _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
          watches: watches,
          host: _macHost(_PluginEndpoint(), dashboard, desktop: true),
        );
        unawaited(_runTurn(container));
        async.elapse(const Duration(seconds: 5));
        check(watches.isWatched('conn-1', 's-1')).isTrue();
        dashboard.holding = held.future;
        unawaited(_runTurn(container, voiceCall: true));
        async.elapse(const Duration(seconds: 5));
        unawaited(_runTurn(container));
        async.elapse(const Duration(seconds: 5));
        check(watches.watchedForTurn('conn-1', 's-1')).isFalse();
        held.complete();
        async.elapse(const Duration(seconds: 1));
        check(watches.isWatched('conn-1', 's-1')).isTrue();
        container.dispose();
        async.flushTimers();
      });
    });

    test('a typed turn\'s watch waits for a call\'s late unwatch', () {
      final (:whileHeld, :sent, :watched) = run(callFirst: true);
      check(whileHeld).deepEquals([unwatch]);
      check(sent).deepEquals([unwatch, watch]);
      check(watched).isTrue();
    });

    test('a call\'s unwatch waits for a typed turn\'s late watch', () {
      final (:whileHeld, :sent, :watched) = run(callFirst: false);
      check(whileHeld).deepEquals([watch]);
      check(sent).deepEquals([watch, unwatch]);
      check(watched).isFalse();
    });
  });

  // Its plugin version unread, a dashboard's first watch is still waited
  // for: a short reply could otherwise end before the plugin holds it.
  group('a Mac turn on a dashboard and its first watch', () {
    Duration? runStartsAt(
      Future<void> Function() answered, {
      bool voiceCall = false,
    }) {
      Duration? startedAt;
      fakeAsync((async) {
        final dashboard = _PluginDashboard()..holding = answered();
        final service = _ScriptedHermesApi(const <HermesRunEvent>[
          HermesRunDone(),
        ]);
        final container = _container(
          service,
          host: _macHost(_PluginEndpoint(), dashboard, desktop: true),
        );
        unawaited(
          service.started.future.then((_) => startedAt ??= async.elapsed),
        );
        unawaited(_runTurn(container, voiceCall: voiceCall));
        async.elapse(const Duration(seconds: 5));
        container.dispose();
        async.flushTimers();
      });
      return startedAt;
    }

    test('a call\'s turn starts once the dashboard ends the watch', () {
      check(
        runStartsAt(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
          voiceCall: true,
        ),
      ).equals(const Duration(milliseconds: 50));
      check(
        runStartsAt(() => Completer<void>().future, voiceCall: true),
      ).equals(kHermesFirstWatchWait);
    });

    test('starts once the dashboard takes the watch', () {
      check(
        runStartsAt(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        ),
      ).equals(const Duration(milliseconds: 50));
    });

    test('starts at the cap when the watch never answers', () {
      check(
        runStartsAt(() => Completer<void>().future),
      ).equals(kHermesFirstWatchWait);
    });
  });

  // The plugin decides a reply (or a prompt) against the watches it holds
  // then: a first turn's run starts once its watch is acknowledged, or after
  // a short cap.
  group('a first turn and its watch', () {
    /// Runs a turn whose watch answers with [ack] (null: nothing to wait
    /// for), and returns when its run started, in fake time.
    Duration? runStartsAt(
      FutureOr<void> Function(FakeAsync async) ack, {
      Duration? stopAt,
    }) {
      Duration? startedAt;
      fakeAsync((async) {
        final service = _ScriptedHermesApi(const <HermesRunEvent>[
          HermesRunDone(),
        ]);
        final container = _container(service, watch: (_, _) => ack(async));
        unawaited(
          service.started.future.then((_) => startedAt ??= async.elapsed),
        );
        if (stopAt != null) {
          Timer(stopAt, () {
            unawaited(
              Future.wait(
                container.read(hermesRunRegistryProvider).cancelAll(),
              ),
            );
          });
        }
        unawaited(_runTurn(container));
        async.elapse(const Duration(seconds: 5));
        container.dispose();
        async.flushTimers();
      });
      return startedAt;
    }

    test('starts as soon as the watch is acknowledged', () {
      check(
        runStartsAt(
          (async) => Future<void>.delayed(const Duration(milliseconds: 50)),
        ),
      ).equals(const Duration(milliseconds: 50));
    });

    test('starts at the cap when no acknowledgement comes', () {
      check(
        runStartsAt((async) => Completer<void>().future),
      ).equals(kHermesFirstWatchWait);
    });

    test('starts at once when there is nothing to wait for', () {
      check(runStartsAt((async) => null)).equals(Duration.zero);
    });

    test('starts at once when the watch fails', () {
      check(
        runStartsAt((async) => Future<void>.error(StateError('refused'))),
      ).equals(Duration.zero);
    });

    /// Whether a session authority's reply of a turn counts as pushed, when
    /// its watch is acknowledged (and recorded, as push does) at [ackAt]
    /// and, with [readingVersion], the plugin's version is read again from
    /// the watch until 200 ms after that. With [preflightUntil], the turn
    /// first checks an earlier unknown run of the session until then.
    bool covered(
      Duration ackAt, {
      bool readingVersion = false,
      Duration? preflightUntil,
    }) {
      late bool covered;
      fakeAsync((async) {
        final service = _ScriptedHermesApi(const <HermesRunEvent>[
          HermesRunDone(),
        ])..getRunDelay = preflightUntil ?? Duration.zero;
        final watches = HermesPushWatches();
        final container = _container(
          service,
          watch: (connectionId, sessionId) {
            watches.readingVersion(connectionId, reading: readingVersion);
            return Future<void>.delayed(ackAt, () {
              watches.record(
                connectionId,
                sessionId,
                ttl: const Duration(hours: 6),
              );
              Timer(const Duration(milliseconds: 200), () {
                watches.readingVersion(connectionId, reading: false);
              });
            });
          },
          watches: watches,
        );
        if (preflightUntil != null) {
          container
              .read(hermesUnsettledRunsProvider.notifier)
              .remember('s-1', 'run-0');
        }
        unawaited(_runTurn(container));
        async.elapse(const Duration(seconds: 10));
        covered = hermesPushCovers(
          mode: HermesBackendMode.desktopGateway,
          watched: watches.watchedForTurn('conn-1', 's-1'),
          versionSettled: watches.versionSettledForTurn('conn-1', 's-1'),
          pluginVersion: '1.1.1',
          sessionAuthority: true,
        );
        container.dispose();
        async.flushTimers();
      });
      return covered;
    }

    test('a watch acknowledged before the run starts covers its reply', () {
      check(covered(const Duration(milliseconds: 50))).isTrue();
    });

    // The plugin may have decided the reply before the watch landed: the
    // local alert stays.
    test('a watch acknowledged after the cap covers only later turns', () {
      check(covered(const Duration(seconds: 3))).isFalse();
    });

    // Covered when the run is sent, however long the turn's other checks
    // took after the wait: the plugin then pushes, and the app stays quiet.
    test('a watch acknowledged after the cap but before the run covers it', () {
      check(
        covered(
          const Duration(seconds: 3),
          preflightUntil: const Duration(seconds: 4),
        ),
      ).isTrue();
    });

    test('a version read under way as the run starts leaves the alert', () {
      check(
        covered(const Duration(milliseconds: 50), readingVersion: true),
      ).isFalse();
    });

    // The plugin queues a prompt's push only for devices asking for
    // `waiting` as it opens.
    test('a turn notes whether waiting was subscribed as its run '
        'started', () async {
      for (final subscribed in [true, false]) {
        final watches = HermesPushWatches();
        final container = _container(
          _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
          watched: <String>[],
          watches: watches,
          push: _pushOf(['reply', if (subscribed) 'waiting']),
        );
        addTearDown(container.dispose);
        await _runTurn(container);
        check(watches.waitingPushedForTurn('conn-1', 's-1')).equals(subscribed);
      }
    });

    test('a Stop during the wait starts no run', () {
      check(
        runStartsAt(
          (async) => Completer<void>().future,
          stopAt: const Duration(milliseconds: 500),
        ),
      ).isNull();
    });
  });

  test('a Hermes turn in an Open WebUI chat is never watched, and shows '
      'that chat answering until it ends', () async {
    final watched = <String>[];
    final service = _ScriptedHermesApi(null);
    final container = _container(service, watched: watched);
    addTearDown(container.dispose);

    var answeringWhileRunning = false;
    final waiting = <int>[];
    final announced = await _runTurn(
      container,
      inOpenWebUiChat: true,
      whileRunning: (registry) async {
        final events = await service.streaming.future;
        answeringWhileRunning = conversationIsAmong(
          container.read(activeConversationProvider)!,
          container.read(answeringChatIdsProvider),
        );
        waiting.add(container.read(localChatGenerationsWaitingProvider));
        events.add(const HermesApprovalRequested(approvalId: 'approval-7'));
        await pumpEventQueue();
        waiting.add(container.read(localChatGenerationsWaitingProvider));
        events.add(const HermesRunDone());
        await events.close();
      },
    );

    check(watched).isEmpty();
    // No account is known for this test's store, so there is no chat to name.
    check(announced).isEmpty();
    check(answeringWhileRunning).isTrue();
    // Nor does it hold the app while it waits for the person.
    check(waiting).deepEquals([0, 1]);
    check(container.read(answeringChatIdsProvider)).isEmpty();
  });

  // Open WebUI only stores what Hermes answers. The plugin tells of every chat
  // only on a dashboard without a session authority, and of what it is asked for.
  for (final (how, events, authority, told, end) in const [
    ('without push', null, false, true, true),
    ('with push for replies', ['reply'], false, true, false),
    ('with push for prompts', ['waiting'], false, false, true),
    ('with push for both', ['reply', 'waiting'], false, false, false),
    ('with push for what is watched', ['reply', 'waiting'], true, true, true),
  ]) {
    test('of a Hermes answer in an Open WebUI chat, $how, the app tells '
        '${[if (told) 'the prompt', if (end) 'the end'].join(' and ')} '
        'once', () async {
      final service = _ScriptedHermesApi(null);
      final container = _container(
        service,
        databases: _accountDatabases(),
        watches: HermesPushWatches()
          ..sessionAuthority('conn-1', live: authority),
        push: events == null ? null : _pushOf(events),
      );
      addTearDown(container.dispose);
      final changes = <WaitingPromptChange>[];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);

      final announced = await _runTurn(
        container,
        inOpenWebUiChat: true,
        whileRunning: (_) async {
          final live = await service.streaming.future;
          live.add(const HermesApprovalRequested(approvalId: 'approval-7'));
          await pumpEventQueue();
          check(container.read(localChatGenerationsWaitingProvider)).equals(1);
          check(changes).length.equals(told ? 1 : 0);
          live.add(const HermesRunDone());
          await live.close();
        },
      );

      check(announced).length.equals(end ? 1 : 0);
      if (end) {
        final notification = appNotificationForHermesTurn(announced.single)!;
        check(notification.scope).equals('owui:account-1');
        check(notification.sourceId).equals('server-chat');
        check(notification.group).equals('chat:server-chat');
        check(notification.title).equals('Server chat');
      }
      if (!told) return check(changes).isEmpty();
      final opened = changes.first as WaitingPromptOpened;
      check(opened.scope)
          .equals(const NotificationScope.openWebUi('account-1'));
      check(opened.chatId).equals('server-chat');
      check(opened.group).equals('chat:server-chat');
      check(opened.title).equals('Server chat');
      check(changes.skip(1).single)
          .isA<WaitingPromptSettled>()
          .has((it) => it.key, 'key')
          .equals(opened.key);
    });
  }

  for (final (what, service, stops, pushed, told)
      in <(String, HermesBackendService Function(), bool, bool, bool)>[
    ('that fails', () => _ScriptedHermesApi(null), false, false, true),
    (
      'that fails, with push for that,',
      () => _ScriptedHermesApi(null),
      false,
      true,
      false,
    ),
    // Hermes never took these two, and has nothing to push.
    ('without a session, with push for that,', _DesktopTurns.new, false, true, true),
    (
      'whose run is refused, with push for that,',
      () => _ScriptedHermesApi(null)
        ..runFails = DioException.badResponse(
          statusCode: 400,
          requestOptions: RequestOptions(),
          response: Response(requestOptions: RequestOptions(), statusCode: 400),
        ),
      false,
      true,
      true,
    ),
    // Sent, and nobody knows: it may never have become a turn.
    (
      'whose start timed out, with push for that,',
      () => _ScriptedHermesApi(null)
        ..runFails = DioException.receiveTimeout(
          timeout: const Duration(minutes: 1),
          requestOptions: RequestOptions(),
        ),
      false,
      true,
      true,
    ),
    (
      'whose start timed out',
      () => _ScriptedHermesApi(null)
        ..runFails = DioException.receiveTimeout(
          timeout: const Duration(minutes: 1),
          requestOptions: RequestOptions(),
        ),
      false,
      false,
      true,
    ),
    ('that is stopped', () => _ScriptedHermesApi(null), true, false, false),
  ]) {
    test('a Hermes answer in an Open WebUI chat $what is '
        '${told ? 'told as failed' : 'not told'} by the app', () async {
      final hermes = service();
      final container = _container(
        hermes,
        databases: _accountDatabases(),
        watches: HermesPushWatches()..sessionAuthority('conn-1', live: false),
        push: pushed ? _pushOf(['reply_failed']) : null,
      );
      addTearDown(container.dispose);
      final announced = await _runTurn(
        container,
        inOpenWebUiChat: true,
        whileRunning: (registry) async {
          if (hermes is! _ScriptedHermesApi || hermes.runFails != null) return;
          final live = await hermes.streaming.future;
          if (stops) return Future.wait(registry.cancelAll()).then((_) {});
          live.add(const HermesRunError('model overloaded'));
          await live.close();
        },
      );
      check(announced.map((turn) => turn.failed)).deepEquals([if (told) true]);
    });
  }

  for (final (whose, account, title) in [
    ('', 'account-1', 'High tide'),
    (', not as another account lists that id', 'account-2', 'Server chat'),
  ]) {
    test('a prompt and the end of a Hermes answer in an Open WebUI chat that was '
        'left are told with the name it is listed by now$whose', () async {
      final service = _ScriptedHermesApi(null);
      final container = _container(
        service,
        databases: _accountDatabases(),
        host: [conversationsProvider.overrideWith(() => _Listed(account))],
      );
      addTearDown(container.dispose);
      final changes = <WaitingPromptChange>[];
      container.read(waitingPromptChangesProvider).stream.listen(changes.add);
      await container.read(conversationsProvider.future);
      final announced = await _runTurn(
        container,
        inOpenWebUiChat: true,
        whileRunning: (_) async {
          final live = await service.streaming.future;
          container.read(activeConversationProvider.notifier).clear();
          live.add(const HermesApprovalRequested(approvalId: 'approval-7'));
          await pumpEventQueue();
          live.add(const HermesRunDone());
          await live.close();
        },
      );
      check((changes.first as WaitingPromptOpened).title).equals(title);
      check(announced.single.title).equals(title);
    });
  }

  test('neither a prompt nor the end of a Hermes answer in a temporary chat of '
      'an account is told: a tap could not open it again', () async {
    final service = _ScriptedHermesApi(null);
    final container = _container(service, databases: _accountDatabases());
    addTearDown(container.dispose);
    final changes = <WaitingPromptChange>[];
    container.read(waitingPromptChangesProvider).stream.listen(changes.add);
    final announced = await _runTurn(
      container,
      temporary: true,
      whileRunning: (_) async {
        final live = await service.streaming.future;
        live.add(const HermesApprovalRequested(approvalId: 'approval-7'));
        await pumpEventQueue();
        check(container.read(localChatGenerationsWaitingProvider)).equals(1);
        live.add(const HermesRunDone());
        await live.close();
      },
    );
    check(announced).isEmpty();
    check(changes).isEmpty();
  });

  test('a failed turn is announced as failed', () async {
    final container = _container(
      _ScriptedHermesApi(const <HermesRunEvent>[
        HermesRunError('model overloaded'),
      ]),
    );
    addTearDown(container.dispose);

    final announced = await _runTurn(container);

    check(announced).length.equals(1);
    check(announced.single.failed).isTrue();
    check(
      appNotificationForHermesTurn(announced.single)!.kind,
    ).equals(NotificationKind.replyFailed);
  });

  test('a stopped turn is not announced', () async {
    final service = _ScriptedHermesApi(null);
    final container = _container(service);
    addTearDown(container.dispose);

    final announced = await _runTurn(
      container,
      whileRunning: (registry) async {
        await service.started.future;
        // A Hermes session's own chat is listed in the Hermes tab.
        check(container.read(answeringHereChatsProvider)).isEmpty();
        await Future<void>.delayed(Duration.zero);
        await Future.wait(registry.cancelAll());
      },
    );

    check(announced).isEmpty();
  });
}
