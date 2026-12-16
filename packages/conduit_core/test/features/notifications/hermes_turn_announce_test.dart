import 'dart:async';
import 'dart:collection';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart'
    show kHermesBotTitleMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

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

  /// What the run's status reports as its session, when not the one asked.
  Object? runSession;

  /// The run's status read fails as a body that is not an object does:
  /// `getRun` cancels the token it was given, then throws.
  bool runStatusMalformed = false;

  int runStatusReads = 0;
  CancelToken? runToken;
  CancelToken? runStatusToken;

  /// Completes once the run's session has been read from its status, or the
  /// read has failed: the lookup has done what it does with it.
  final Completer<void> statusHandled = Completer<void>();

  /// Completes when a session's messages are read: a copy's carry reads
  /// its own before it saves them for the new session.
  final Completer<void> sessionRead = Completer<void>();

  /// The open run's events, once it streams, when [events] is null.
  final Completer<StreamController<HermesRunEvent>> streaming = Completer();

  /// The title Hermes lists for each session once its run streams, as it
  /// titles a chat at the start of a turn.
  String? titleOnceRun;
  bool _titled = false;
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

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    runToken = cancelToken;
    if (!started.isCompleted) started.complete();
    return 'run-1';
  }

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {}

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    runStatusReads++;
    runStatusToken = cancelToken;
    if (runStatusMalformed) {
      cancelToken?.cancel('Hermes returned malformed JSON');
      statusHandled.complete();
      throw const FormatException('Hermes returned malformed JSON');
    }
    return _SessionReadMap(<String, dynamic>{
      'run_id': runId,
      'status': 'running',
      'session_id': runSession ?? 's-1',
    }, onSessionRead: statusHandled.complete);
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    if (!sessionRead.isCompleted) sessionRead.complete();
    return const <Map<String, dynamic>>[];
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
    final scripted = events;
    _titled = true;
    if (scripted != null) return Stream<HermesRunEvent>.fromIterable(scripted);
    final open = StreamController<HermesRunEvent>();
    addTearDown(open.close);
    if (!streaming.isCompleted) streaming.complete(open);
    return open.stream;
  }
}

/// A run status that tells when its session is read.
final class _SessionReadMap extends MapView<String, dynamic> {
  _SessionReadMap(super.map, {required this.onSessionRead});

  final void Function() onSessionRead;

  @override
  dynamic operator [](Object? key) {
    if (key == 'session_id') onSessionRead();
    return super[key];
  }
}

ProviderContainer _container(
  HermesApiService service, {
  List<String>? watched,
  bool pushOn = true,
  HermesCopiedHistoryStore? copiedHistory,
}) => ProviderContainer(
  overrides: [
    if (copiedHistory != null)
      hermesCopiedHistoryStoreProvider.overrideWithValue(copiedHistory),
    // A copy's earlier messages are read from the device's own database.
    directLocalDatabaseProvider.overrideWith((ref) {
      final database = AppDatabase(NativeDatabase.memory());
      ref.onDispose(() => unawaited(database.close()));
      return database;
    }),
    if (watched != null)
      pushHermesSessionWatchProvider.overrideWithValue((
        connectionId,
        sessionId,
      ) {
        watched.add('$connectionId $sessionId');
        return pushOn;
      }),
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
  ],
);

/// Runs one turn in the native Hermes chat of session `s-1`, and returns
/// what the run registry announced.
Future<List<HermesTurnCompletion>> _runTurn(
  ProviderContainer container, {
  Future<void> Function(HermesRunRegistry registry)? whileRunning,
  bool inOpenWebUiChat = false,
  Map<String, Object> metadata = const <String, Object>{},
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
  final conversation = inOpenWebUiChat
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
  );
  await whileRunning?.call(registry);
  await dispatch;
  await Future<void>.delayed(Duration.zero);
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
      _ScriptedHermesApi(const <HermesRunEvent>[
        HermesTokenDelta('Done. Tests pass.'),
        HermesRunDone(),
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

  test('a turn in a native Hermes chat is watched for push', () async {
    final watched = <String>[];
    final container = _container(
      _ScriptedHermesApi(const <HermesRunEvent>[HermesRunDone()]),
      watched: watched,
    );
    addTearDown(container.dispose);

    await _runTurn(container);

    check(watched).isNotEmpty();
    check(watched.first).startsWith('conn-1 ');
  });

  /// Runs one turn that is still going until [until] (by default, until
  /// [service]'s status has been handled), then ends it with [end].
  Future<List<HermesTurnCompletion>> runLongTurn(
    ProviderContainer container,
    _ScriptedHermesApi service, {
    String reply = 'Here is the plan.',
    List<HermesRunEvent>? end,
    Future<void> Function()? until,
  }) => _runTurn(
    container,
    whileRunning: (_) async {
      final events = await service.streaming.future;
      await (until ?? () => service.statusHandled.future)();
      for (final event
          in end ?? [HermesTokenDelta(reply), const HermesRunDone()]) {
        events.add(event);
      }
      await events.close();
    },
  );

  /// Until the open chat is the one of [sessionId].
  Future<void> Function() movedTo(
    ProviderContainer container,
    String sessionId,
  ) => () async {
    final moved = Completer<void>();
    final subscription = container.listen(activeConversationProvider, (
      _,
      chat,
    ) {
      if (chat?.metadata['hermesSessionId'] == sessionId &&
          !moved.isCompleted) {
        moved.complete();
      }
    }, fireImmediately: true);
    await moved.future;
    subscription.close();
  };

  // Hermes runs a compressed chat's turn in the session it continues in,
  // and its push plugin pushes that one: the chat moves there, as a
  // Responses chain does, so the push and the app's own alert name the
  // same session, and a tap opens this chat.
  test('a turn Hermes runs in another session moves the chat there and is '
      'watched there', () async {
    final watched = <String>[];
    final service = _ScriptedHermesApi(null)..runSession = 's-1-tip';
    final container = _container(service, watched: watched);
    addTearDown(container.dispose);

    final announced = await runLongTurn(
      container,
      service,
      until: movedTo(container, 's-1-tip'),
    );

    check(watched).deepEquals(['conn-1 s-1', 'conn-1 s-1-tip']);
    final chat = container.read(activeConversationProvider)!;
    check(chat.id).equals('local:hermes_s-1-tip');
    check(chat.metadata['hermesSessionId']).equals('s-1-tip');
    final notification = appNotificationForHermesTurn(announced.single)!;
    check(notification.sourceId).equals('s-1-tip');
    check(notification.group).equals('hermes:s-1-tip');
    // On screen: nothing alerts.
    check(container.read(activeViewProvider).isViewing(notification)).isTrue();
  });

  test('a turn with no push watch reads no run status', () async {
    final service = _ScriptedHermesApi(null)..runSession = 's-1-tip';
    final container = _container(service, watched: <String>[], pushOn: false);
    addTearDown(container.dispose);

    // No status is read, so there is no milestone to wait for.
    await runLongTurn(container, service, until: () async {});

    check(service.runStatusReads).equals(0);
    check(container.read(activeConversationProvider)!.id)
        .equals('local:hermes_s-1');
  });

  // The status read had the run's own token, which `getRun` cancels on a
  // bad answer: the reply stopped short while Hermes kept running.
  test('a status read that fails leaves the reply whole', () async {
    final service = _ScriptedHermesApi(null)..runStatusMalformed = true;
    final container = _container(service, watched: <String>[]);
    addTearDown(container.dispose);

    final announced = await runLongTurn(container, service, reply: 'All of it');

    check(service.runStatusReads).equals(1);
    check(identical(service.runStatusToken, service.runToken)).isFalse();
    check(announced.single.message.content).equals('All of it');
    check(container.read(activeConversationProvider)!.id)
        .equals('local:hermes_s-1');
  });

  test('a status read naming no usable session changes nothing', () async {
    final watched = <String>[];
    final service = _ScriptedHermesApi(null)..runSession = 123;
    final container = _container(service, watched: watched);
    addTearDown(container.dispose);

    final announced = await runLongTurn(container, service);

    check(watched).deepEquals(['conn-1 s-1']);
    check(announced.single.sessionId).equals('s-1');
  });

  // The failed run was remembered for the session the chat left, so the
  // chat reopened in its new one would not acknowledge it, and Hermes would
  // hold that session's turns behind it.
  test('a failed run in a chat that moved is remembered where the chat '
      'is', () async {
    final service = _ScriptedHermesApi(null)..runSession = 's-1-tip';
    final container = _container(service, watched: <String>[]);
    addTearDown(container.dispose);

    await runLongTurn(
      container,
      service,
      until: movedTo(container, 's-1-tip'),
      end: const <HermesRunEvent>[HermesRunError('model overloaded')],
    );

    check(
      container.read(hermesUnsettledRunsProvider),
    ).deepEquals({'s-1-tip': 'run-1'});
  });

  group('a REST copy whose run Hermes moves', () {
    const earlier = <Map<String, dynamic>>[
      {'id': 'earlier-1', 'role': 'user', 'content': 'Sort the books.'},
    ];

    String connection(ProviderContainer container) =>
        HermesLocalDocumentTrustStore.connectionIdentity(
          endpointIdentity: HermesConfigController.connectionEndpoint(
            _config.baseUrl,
          )!,
          principalId: container
              .read(hermesConfigProvider.notifier)
              .documentTrustPrincipalId(),
        );

    // Its earlier messages live only on this device, under its session:
    // the moved chat reopened without them.
    test('takes its earlier messages along', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final copiedHistory = HermesCopiedHistoryStore(database);
      final service = _ScriptedHermesApi(null)..runSession = 's-1-tip';
      final container = _container(
        service,
        watched: <String>[],
        copiedHistory: copiedHistory,
      );
      addTearDown(container.dispose);
      await copiedHistory.save(
        connectionIdentity: connection(container),
        sessionId: 's-1',
        messages: earlier,
      );

      await runLongTurn(
        container,
        service,
        until: movedTo(container, 's-1-tip'),
      );

      final carried = await copiedHistory.load(
        connectionIdentity: connection(container),
        sessionId: 's-1-tip',
      );
      check(
        carried?.map((message) => message['content']).toList(),
      ).isNotNull().deepEquals(['Sort the books.']);
    });

    test('stays where they are when they cannot follow it, and is watched in '
        'both', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final copiedHistory = HermesCopiedHistoryStore(database);
      final watched = <String>[];
      final service = _ScriptedHermesApi(null)..runSession = 's-1-tip';
      final container = _container(
        service,
        watched: watched,
        copiedHistory: copiedHistory,
      );
      addTearDown(container.dispose);
      final identity = connection(container);
      await copiedHistory.save(
        connectionIdentity: identity,
        sessionId: 's-1',
        messages: earlier,
      );
      // Saving them for the new session is the step that fails.
      await database.customStatement(
        'CREATE TRIGGER refuse_moved_copy BEFORE INSERT ON app_cache '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );

      await runLongTurn(
        container,
        service,
        until: () async {
          // The carry is under way once it reads the copy's own turns (or
          // the chat moved without one); a store read queues behind the
          // save that fails.
          await Future.any([
            service.sessionRead.future,
            movedTo(container, 's-1-tip')(),
          ]);
          await copiedHistory.load(
            connectionIdentity: identity,
            sessionId: 's-1',
          );
        },
      );

      check(watched).deepEquals(['conn-1 s-1', 'conn-1 s-1-tip']);
      check(container.read(activeConversationProvider)!.id)
          .equals('local:hermes_s-1');
      check(
        await copiedHistory.load(
          connectionIdentity: identity,
          sessionId: 's-1',
        ),
      ).isNotNull();
    });
  });

  test('a Hermes turn in an Open WebUI chat is never watched, and shows '
      'that chat answering until it ends', () async {
    final watched = <String>[];
    final service = _ScriptedHermesApi(null);
    final container = _container(service, watched: watched);
    addTearDown(container.dispose);

    var answeringWhileRunning = false;
    final announced = await _runTurn(
      container,
      inOpenWebUiChat: true,
      whileRunning: (registry) async {
        final events = await service.streaming.future;
        answeringWhileRunning = conversationIsAmong(
          container.read(activeConversationProvider)!,
          container.read(answeringChatIdsProvider),
        );
        events.add(const HermesRunDone());
        await events.close();
      },
    );

    // It belongs to that chat, which Open WebUI notifies about.
    check(watched).isEmpty();
    check(announced).isEmpty();
    check(answeringWhileRunning).isTrue();
    check(container.read(answeringChatIdsProvider)).isEmpty();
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
