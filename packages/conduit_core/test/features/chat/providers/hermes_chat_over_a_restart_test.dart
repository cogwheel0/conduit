import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sync_meta_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _asked = 'When is low tide?';
const _whole = 'Low tide is at noon.';
const _chatId = 'local:hermes_session-1';

final class _Config extends HermesConfigController {
  _Config(this.config, this.principal);

  final HermesConfig config;
  final String principal;

  @override
  HermesConfig build() => config;

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  Future<void> waitForSecretsHydration() async {}

  @override
  String documentTrustPrincipalId() => principal;
}

final class _OpenDatabase extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Sync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => const Stream.empty();
}

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool online) => state = online;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

/// An API server whose run says "Low tide " and goes on. Looked at later, the run is
/// each of [later] in turn, an error thrown; the last one stays.
final class _Api extends HermesApiService {
  _Api(this.later, {String url = 'https://harbour.example'})
    : super(
        config: HermesConfig(
          enabled: true,
          baseUrl: url,
          apiKey: 'key',
          sessionKey: 'memory',
        ),
        dio: Dio(),
      );

  final List<Object> later;
  final events = StreamController<HermesRunEvent>();
  final stopped = <String>[];
  final sent = <String>[];
  var looks = 0;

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
    sent.add(input);
    return creates;
  }

  /// The run that a message sent now becomes.
  String creates = 'run-1';

  /// What a look at a run waits for.
  Future<void>? held;

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => events.stream;

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      stopped.add(runId);

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {}

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    looks++;
    await held;
    check(runId).equals('run-1');
    final answer = later.length > 1 ? later.removeAt(0) : later.single;
    if (answer is! Map<String, dynamic>) throw answer;
    return answer;
  }
}

const _running = <String, dynamic>{'id': 'run-1', 'status': 'running'};
const _done = <String, dynamic>{
  'id': 'run-1',
  'status': 'completed',
  'output': _whole,
};
final _unavailable = DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.badResponse,
  response: Response<void>(requestOptions: RequestOptions(), statusCode: 503),
);
final _forgotten = DioException(
  requestOptions: RequestOptions(),
  type: DioExceptionType.badResponse,
  response: Response<void>(requestOptions: RequestOptions(), statusCode: 404),
);

void main() {
  late AppDatabase device;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = AppDatabase(NativeDatabase.memory());
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await device.close();
  });

  ProviderContainer start(
    _Api hermes, {
    String principal = 'principal-1',
    AppDatabase? account,
  }) {
    final app = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        directLocalDatabaseProvider.overrideWithValue(device),
        appDatabaseProvider.overrideWithValue(account),
        if (account != null) ...[
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabase.new),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          syncEngineProvider.overrideWith(_Sync.new),
        ],
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        hermesConfigProvider.overrideWith(
          () => _Config(hermes.config, principal),
        ),
        hermesApiServiceProvider.overrideWithValue(hermes),
      ],
    );
    addTearDown(app.dispose);
    app
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(isOnlineProvider, (_, _) {})
      ..listen(hermesOpenTurnsProvider, (_, _) {});
    return app;
  }

  ChatMessage row(int id, String role, String content) => ChatMessage(
    id: 'row-$id',
    role: role,
    content: content,
    timestamp: DateTime.utc(2026, 12, 31),
    metadata: {kHermesRowIdMeta: id},
  );

  /// The chat as Hermes has it, up to the question, or to the answer's end.
  void opens(ProviderContainer app, {bool ended = false}) =>
      app.read(activeConversationProvider.notifier).set(
        markNativeHermesConversation(
          Conversation(
            id: _chatId,
            title: 'Tides',
            createdAt: DateTime.utc(2026, 12, 31),
            updatedAt: DateTime.utc(2026, 12, 31),
            messages: [
              row(4, 'user', _asked),
              if (ended) row(5, 'assistant', _whole),
            ],
            metadata: {
              'backend': 'hermes',
              'hermesSessionId': 'session-1',
              kHermesConnectionIdentityMetadataKey:
                  ?hermesConnectionIdentityInUse(app),
            },
          ),
        ),
      );

  Future<List<Map<String, dynamic>>> kept() async => [
    for (final open in await device.syncMetaDao.openHermesTurns()) open.turn,
  ];

  /// The app sends the question, and ends in the middle of the answer.
  /// With [account], in a temporary chat.
  Future<ProviderContainer> asks(_Api hermes, {AppDatabase? account}) async {
    final app = start(hermes, account: account);
    if (account == null) {
      opens(app);
    } else {
      app.read(activeConversationProvider.notifier).set(
        Conversation(
          id: 'local:temporary-1',
          title: 'Tides',
          createdAt: DateTime.utc(2026, 12, 31),
          updatedAt: DateTime.utc(2026, 12, 31),
        ),
      );
    }
    final placeholder = ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 12, 31),
      isStreaming: true,
      metadata: const {'transport': kHermesTransport},
    );
    app.read(chatMessagesProvider.notifier).setMessages([
      row(4, 'user', _asked),
      placeholder,
    ]);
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

  Future<void> endsMidAnswer() async {
    await asks(_Api([_running]));
    final turn = (await kept()).single;
    check(turn['run']).equals('run-1');
    check(turn.toString())
      ..not((it) => it.contains('tide'))
      ..not((it) => it.contains('harbour'));
  }

  List<(String, String, bool, bool)> shown(ProviderContainer app) => [
    for (final message in app.read(chatMessagesProvider))
      (
        message.role,
        message.content,
        message.isStreaming,
        message.error != null,
      ),
  ];
  const question = ('user', _asked, false, false);

  fakeTimeTest('an answer that still runs shows as being written after a start, '
      'and is there whole once it ends', () async {
    await endsMidAnswer();
    final hermes = _Api([for (var i = 0; i < 100; i++) _running, _done]);
    final app = start(hermes);
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', '', true, false)]);

    await Future<void>.delayed(const Duration(minutes: 5));
    check(shown(app))
        .deepEquals([question, ('assistant', _whole, false, false)]);
    check(await kept()).isEmpty();
  });

  fakeTimeTest('a message queued behind it goes out as it ends, and is answered '
      'below it', () async {
    await endsMidAnswer();
    final hermes = _Api([_running]);
    final app = start(hermes);
    opens(app);
    app.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    app.listen(chatDraftQueueProvider, (_, _) {});
    await Future<void>.delayed(const Duration(minutes: 1));
    check(
      app.read(chatDraftQueueProvider.notifier).enqueue('And high tide?'),
    ).isNotNull();
    await Future<void>.delayed(const Duration(minutes: 1));
    check(hermes.sent).isEmpty();

    hermes.later
      ..clear()
      ..add(_done);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(hermes.sent).deepEquals(['And high tide?']);
    hermes.events.add(const HermesTokenDelta('At six'));
    await Future<void>.delayed(const Duration(seconds: 1));
    app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
    check(shown(app)).deepEquals([
      question,
      ('assistant', _whole, false, false),
      ('user', 'And high tide?', false, false),
      ('assistant', 'At six', true, false),
    ]);
  });

  fakeTimeTest('one that ended while the chat was read is there, too', () async {
    await endsMidAnswer();
    final app = start(_Api([_done]));
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', _whole, false, false)]);
    check(await kept()).isEmpty();
  });

  for (final (what, said) in [
    ('has ended', _done),
    ('Hermes no longer knows', _forgotten),
  ]) {
    fakeTimeTest('a run that $what adds nothing to the chat, and is forgotten',
        () async {
      await endsMidAnswer();
      final app = start(_Api([said]));
      opens(app, ended: true);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(shown(app))
          .deepEquals([question, ('assistant', _whole, false, false)]);
      check(await kept()).isEmpty();
    });
  }

  fakeTimeTest('a run is not asked after by an id with a secret of the connection in '
      'it', () async {
    await endsMidAnswer();
    await device.syncMetaDao.keepOpenHermesTurn(_chatId, 'answer', {
      ...(await kept()).single,
      'run': 'run-key',
    });
    final hermes = _Api([_running]);
    final app = start(hermes);
    opens(app);
    await Future<void>.delayed(const Duration(seconds: 5));
    check(hermes.looks).equals(0);
    check(shown(app)).deepEquals([question]);
    check(await kept()).isEmpty();
  });

  fakeTimeTest('an answer that still runs is before a message sent while Hermes was '
      'asked for it', () async {
    await endsMidAnswer();
    final held = Completer<void>();
    final hermes = _Api([_running])
      ..held = held.future
      ..creates = 'run-2';
    final app = start(hermes);
    opens(app);
    await pumpEventQueue();
    check(hermes.looks).isGreaterThan(0);

    final sent = [
      ChatMessage(
        id: 'next',
        role: 'user',
        content: 'And high tide?',
        timestamp: DateTime.utc(2026, 12, 31),
      ),
      ChatMessage(
        id: 'later',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 12, 31),
        isStreaming: true,
        metadata: const {'transport': kHermesTransport},
      ),
    ];
    app.read(chatMessagesProvider.notifier).addMessages(sent);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: 'later',
        assistantSeed: sent.last,
        input: sent.first.content,
        existingMessages: const [],
      ),
    );
    await pumpEventQueue();
    hermes.events.add(const HermesTokenDelta('High tide '));
    await pumpEventQueue();
    held.complete();
    hermes.held = null;
    await Future<void>.delayed(const Duration(minutes: 1));
    List<(String, String, bool, bool)> trimmed() {
      // The words of an answer that streams wait beside the list.
      app.read(chatMessagesProvider.notifier).syncStreamingBuffer();
      return [
        for (final (role, content, streaming, failed) in shown(app))
          (role, content.trim(), streaming, failed),
      ];
    }

    const next = ('user', 'And high tide?', false, false);
    const later = ('assistant', 'High tide', true, false);
    check(trimmed())
        .deepEquals([question, ('assistant', '', true, false), next, later]);

    hermes.later
      ..clear()
      ..add(_done);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(trimmed())
        .deepEquals([question, ('assistant', _whole, false, false), next, later]);
    check((await kept()).map((turn) => turn['run'])).deepEquals(['run-2']);
  });

  fakeTimeTest('Stop ends the run', () async {
    await endsMidAnswer();
    final hermes = _Api([_running]);
    final app = start(hermes);
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    app.read(stopGenerationProvider)();
    await Future<void>.delayed(const Duration(minutes: 1));
    check(hermes.stopped).deepEquals(['run-1']);
    check(app.read(chatMessagesProvider).any((m) => m.isStreaming)).isFalse();
    check(await kept()).isEmpty();
  });

  fakeTimeTest('a chat left and opened again while it runs goes on', () async {
    await endsMidAnswer();
    final hermes = _Api([_running]);
    final app = start(hermes);
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    app.read(activeConversationProvider.notifier).clear();
    await Future<void>.delayed(const Duration(minutes: 1));
    check(await kept()).length.equals(1);
    final before = hermes.looks;
    await Future<void>.delayed(const Duration(minutes: 1));
    check(hermes.looks).equals(before);

    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', '', true, false)]);
    hermes.later
      ..clear()
      ..add(_done);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', _whole, false, false)]);
    check(await kept()).isEmpty();
  });

  fakeTimeTest('without a network at first, it is looked for once there is one',
      () async {
    await endsMidAnswer();
    final app = start(_Api([const SocketException('unreachable'), _running]));
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app)).deepEquals([question]);
    check(await kept()).length.equals(1);

    app.read(_online.notifier).set(false);
    await pumpEventQueue();
    app.read(_online.notifier).set(true);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', '', true, false)]);
  });

  for (final (how, away) in [
    ('out of reach', const SocketException('unreachable')),
    ('failing', _unavailable),
  ]) {
    fakeTimeTest('an answer goes on in the open chat after Hermes was $how for '
        'long', () async {
      await endsMidAnswer();
      final hermes = _Api([_running]);
      final app = start(hermes);
      opens(app);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(shown(app)).deepEquals([question, ('assistant', '', true, false)]);

      hermes.later
        ..clear()
        ..add(away);
      await Future<void>.delayed(const Duration(minutes: 5));
      check(shown(app)).deepEquals([question, ('assistant', '', false, true)]);
      check(await kept()).length.equals(1);

      hermes.later
        ..clear()
        ..add(_running);
      app.read(_online.notifier).set(false);
      await pumpEventQueue();
      app.read(_online.notifier).set(true);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(shown(app)).deepEquals([question, ('assistant', '', true, false)]);

      // What Hermes asks meanwhile shows.
      hermes.later
        ..clear()
        ..add({
          ..._running,
          'pending_controls': [
            {
              'kind': 'approval',
              'prompt_id': 'ask-1',
              'execution_generation': 1,
              'command': 'read the tide table',
            },
          ],
        });
      await Future<void>.delayed(const Duration(minutes: 1));
      check(app.read(chatMessagesProvider).last.metadata.toString())
          .contains('ask-1');

      hermes.later
        ..clear()
        ..add(_done);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(shown(app))
          .deepEquals([question, ('assistant', _whole, false, false)]);
      check(await kept()).isEmpty();
    });
  }

  for (final (what, hermes, principal) in [
    (
      'another server',
      () => _Api([_running], url: 'https://quay.example'),
      'principal-1',
    ),
    ('another person there', () => _Api([_running]), 'principal-2'),
  ]) {
    fakeTimeTest('$what is never asked for it, and it is forgotten', () async {
      await endsMidAnswer();
      final other = hermes();
      final app = start(other, principal: principal);
      opens(app);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(other.looks).equals(0);
      check(shown(app)).deepEquals([question]);
      check(await kept()).isEmpty();
    });
  }

  fakeTimeTest('a turn that ends while the app runs leaves nothing', () async {
    final hermes = _Api([_running]);
    await asks(hermes);
    check(await kept()).length.equals(1);
    hermes.events
      ..add(const HermesTokenDelta('is at noon.'))
      ..add(const HermesRunDone());
    await pumpEventQueue();
    check(await kept()).isEmpty();
  });

  fakeTimeTest('a temporary chat leaves nothing', () async {
    final account = AppDatabase(NativeDatabase.memory());
    addTearDown(account.close);
    final app = await asks(_Api([_running]), account: account);
    check(app.read(chatMessagesProvider).last)
      ..has((it) => it.isStreaming, 'runs').isTrue()
      ..has((it) => it.metadata?['hermesRunId'], 'run').equals('run-1');
    check(await kept()).isEmpty();
    check(await account.syncMetaDao.openHermesTurns()).isEmpty();
  });

  fakeTimeTest('a deleted chat leaves nothing', () async {
    await endsMidAnswer();
    final app = start(_Api([_running]));
    await app.read(hermesSessionsProvider.notifier).delete('session-1');
    check(await kept()).isEmpty();
  });

  fakeTimeTest('a turn that was kept without a time is kept from its first reading '
      'on, for as long as any', () async {
    final turns = device.syncMetaDao;
    await turns.setValue(
      'open_hermes_turn:a/b',
      '{"chat":"a","answer":"b","turn":{"connection":"c"}}',
    );
    Future<int> open() async => (await turns.openHermesTurns()).length;
    Future<void> after(Duration time, int left) => withClock(
      Clock.fixed(clock.now().add(time)),
      () async => check(await open()).equals(left),
    );
    check(await open()).equals(1);
    await after(SyncMetaDao.openHermesTurnLife - const Duration(days: 1), 1);
    await after(SyncMetaDao.openHermesTurnLife + const Duration(days: 1), 0);
    // Read as past, it is gone.
    check(await turns.getValue('open_hermes_turn:a/b')).isNull();
  });

  fakeTimeTest('only so many turns are kept, and only for so long', () async {
    final turns = device.syncMetaDao;
    await turns.setValue('open_hermes_turn:broken', 'no record');
    await turns.setValue(
      'open_hermes_turn:newer',
      '{"chat":"a","answer":"b","turn":{"connection":"c","session":"d","run":[1]}}',
    );
    for (var i = 0; i <= SyncMetaDao.maxOpenHermesTurns; i++) {
      await turns.keepOpenHermesTurn(_chatId, 'answer-$i', {'connection': 'c'});
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final open = await turns.openHermesTurns();
    check(open).length.equals(SyncMetaDao.maxOpenHermesTurns);
    check(open.map((turn) => turn.answerId)).not((it) => it.contains('answer-0'));

    final later = clock.now().add(SyncMetaDao.openHermesTurnLife);
    await withClock(Clock.fixed(later), () async {
      check(await turns.openHermesTurns()).isEmpty();
    });
  });

  fakeTimeTest('what another version kept is no fault', () async {
    await endsMidAnswer();
    await device.syncMetaDao.setValue('open_hermes_turn:broken', 'no record');
    await device.syncMetaDao.setValue(
      'open_hermes_turn:newer',
      '{"chat":"$_chatId","answer":"b","turn":{"connection":"c","session":"d","run":[1]}}',
    );
    final app = start(_Api([_running]));
    opens(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    check(shown(app))
        .deepEquals([question, ('assistant', '', true, false)]);
  });
}
