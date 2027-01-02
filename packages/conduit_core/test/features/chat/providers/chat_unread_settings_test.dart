import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2, isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show systemLanguageTagsProvider;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ContinueAnswerStopped, kSettingsUnreadMessage;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/location_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/outbox_drainer.dart'
    show OutboxDeferralException;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

part 'chat_own_terminal_cases.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Server',
  url: 'https://example.com',
);
const _chatId = 'chat-1';
const _answerId = 'answer-1';
const _otherAnswerId = 'answer-2';

const _allOn = {
  'title_generation': true,
  'tags_generation': true,
  'follow_up_generation': true,
};

/// A server that answers each read of the account's settings with the next of
/// [settings], and keeps the completion requests it is sent.
class _Server implements HttpClientAdapter {
  _Server(this.settings);

  final List<Future<Object?> Function()> settings;
  int settingsReads = 0;
  final secondRead = Completer<void>();
  final completions = <Map<String, dynamic>>[];
  final asked = Completer<void>();

  ResponseBody _json(Object? body, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json; charset=utf-8'],
        },
      );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    switch (options.path) {
      case '/api/v1/users/user/settings':
        final read = settings[settingsReads++];
        if (settingsReads == 2) secondRead.complete();
        final answer = await read();
        // The server's own document always has `ui`.
        return _json(
          answer is Map<String, dynamic>
              ? {'ui': const <String, dynamic>{}, ...answer}
              : answer,
        );
      case '/api/chat/completions':
        completions.add(
          jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
        );
        if (!asked.isCompleted) asked.complete();
        return _json({
          'choices': [
            {
              'message': {'content': 'An answer'},
            },
          ],
        });
    }
    return _json(const <String, dynamic>{}, 404);
  }

  @override
  void close({bool force = false}) {}
}

/// Whether personal connections are allowed.
final _allowed = NotifierProvider<_Allowed, bool>(_Allowed.new);

class _Allowed extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool allowed) => state = allowed;
}

/// Whether the device is online, until it drops.
final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void drop() => state = false;
}

/// Connects as the turn asks it to.
class _Socket extends SocketService {
  _Socket(this._connecting) : super(serverConfig: _server);

  /// Called as a turn connects: its settings are read, its request not built.
  final void Function()? _connecting;

  bool _connected = false;

  @override
  bool get isConnected => _connected;

  @override
  String? get sessionId => 'socket-1';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _connecting?.call();
    return _connected = true;
  }
}

/// Says when a turn asks for the location, its last question before the
/// request.
class _Location extends LocationService {
  _Location([this.meanwhile]);

  /// Runs while a turn waits for the answer.
  final Future<void> Function()? meanwhile;

  final asked = Completer<void>();

  /// How often the device was asked where it is.
  int lookups = 0;

  @override
  Future<UserLocationResult> resolveCurrentLocation() async {
    lookups++;
    return const UserLocationResult.success(_place);
  }

  @override
  Future<String?> resolveLocationForRequest(
    Map<String, dynamic>? userSettings, {
    ApiService? api,
    Iterable<String?> prompts = const <String?>[],
  }) async {
    asked.complete();
    await meanwhile?.call();
    return super.resolveLocationForRequest(
      userSettings,
      api: api,
      prompts: prompts,
    );
  }
}

class _Active extends ActiveConversationNotifier {
  _Active(this.chat);

  final Conversation? chat;

  @override
  Conversation? build() => chat;
}

/// The transcript without its listeners, which close a chat no account is
/// signed in for.
class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) => state = messages;
}

/// Counts how often an op is read by its seq, as who waits for it does.
class _OpReads extends QueryInterceptor {
  int count = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('"outbox_ops"') &&
        statement.contains('"seq" = ?')) {
      count++;
    }
    return super.runSelect(executor, statement, args);
  }
}

class _Quiet extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String requestedChatId) async => null;

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

/// The account signed in.
class _Account extends Notifier<User> {
  @override
  User build() => _user('user-1');

  void change(String id) => state = _user(id);

  static User _user(String id) =>
      User(id: id, username: id, email: '$id@example.com', role: 'user');
}

final _account = NotifierProvider<_Account, User>(_Account.new);

ChatMessage _message(String id, String role, String content, {bool? running}) =>
    ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime.utc(2026),
      model: role == 'assistant' ? 'model-1' : null,
      isStreaming: running ?? false,
    );

final _question = _message('question-1', 'user', 'Name a prime number.');
final _finished = [_question, _message(_answerId, 'assistant', 'Seventeen')];
final _waiting = [
  _question,
  _message(_answerId, 'assistant', '', running: true),
];

Conversation _chat(List<ChatMessage> messages) => withChatStorageProvenance(
  Conversation(
    id: _chatId,
    title: 'New Chat',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    messages: messages,
  ),
  ChatStorageKind.openWebUi,
);

/// Asks two models at once, in the open chat when [live].
Future<void> _compare(
  ProviderContainer container,
  List<String> tools, {
  String? terminal,
  bool live = false,
}) => runComparisonCompletion(
  container,
  chatId: _chatId,
  group: const ComparisonGroupSnapshot(
    userMessageId: 'question-1',
    slots: [
      ComparisonSlotSnapshot(
        assistantMessageId: _answerId,
        model: 'model-1',
        modelIdx: 0,
      ),
      ComparisonSlotSnapshot(
        assistantMessageId: _otherAnswerId,
        model: 'model-2',
        modelIdx: 1,
      ),
    ],
  ),
  messages: _waiting,
  conversation: _chat(_waiting),
  live: live,
  toolIds: tools,
  terminalId: terminal,
  recoveryAttempts: 1,
  recoveryDelay: Duration.zero,
);

/// Each way a turn asks the server for an answer: the transcript it starts
/// from, what it runs, and what it asks for with every task switched on.
final _turns =
    <
      ({
        String name,
        List<ChatMessage> messages,
        Future<void> Function(
          ProviderContainer container,
          List<String> tools, {
          String? terminal,
        })
        run,
        Map<String, bool> tasks,
        // Whether a refusal is said on the answer, not only to the caller.
        bool onAnswer,
      })
    >[
      (
        name: 'a queued answer',
        messages: _waiting,
        run: (container, tools, {terminal}) => runQueuedCompletion(
          container,
          chatId: _chatId,
          assistantMessageId: _answerId,
          model: 'model-1',
          toolIds: tools,
          terminalId: terminal,
        ),
        tasks: _allOn,
        onAnswer: false,
      ),
      (
        name: 'an answer in a chat that is not open',
        messages: _waiting,
        run: (container, tools, {terminal}) => runHeadlessCompletion(
          container,
          chatId: _chatId,
          assistantMessageId: _answerId,
          messages: _waiting,
          conversation: _chat(_waiting),
          model: 'model-1',
          toolIds: tools,
          terminalId: terminal,
        ),
        tasks: _allOn,
        onAnswer: false,
      ),
      (
        name: 'a comparison',
        messages: _waiting,
        run: _compare,
        tasks: _allOn,
        onAnswer: false,
      ),
      (
        name: 'Regenerate',
        messages: _finished,
        run: (container, tools, {terminal}) =>
            container.read(regenerateLastMessageProvider)(),
        tasks: _allOn,
        onAnswer: true,
      ),
      (
        name: 'Continue',
        messages: _finished,
        run: (container, tools, {terminal}) =>
            continueOpenWebUiAnswer(container, _answerId),
        tasks: const {'follow_up_generation': true},
        onAnswer: false,
      ),
      (
        name: 'a message sent in the open chat',
        messages: _finished,
        run: (container, tools, {terminal}) =>
            sendMessageWithContainer(container, 'And?', null, tools),
        tasks: const {'follow_up_generation': true},
        onAnswer: true,
      ),
    ];

/// Where the device says it is.
const _place = '12.000, 34.000 (lat, long)';

/// A tool server of the account's own, picked in the composer.
const _picked = ['direct_server:weather'];

/// A terminal of the account's own, picked by its address.
const _terminal = 'https://terminal.example';
final _withTool = {
  'ui': {
    'toolServers': [
      {
        'url': 'https://tools.example',
        'spec_type': 'json',
        'spec': jsonEncode({
          'openapi': '3.1.0',
          'info': {'title': 'Weather', 'version': '1'},
          'paths': <String, dynamic>{},
        }),
        'config': {'enable': true},
        'info': {'id': 'weather', 'name': 'Weather'},
      },
    ],
  },
};

/// A terminal of the account's own that is switched on, its key along.
final _withTerminal = {
  'ui': {
    'terminalServers': [
      {
        'url': _terminal,
        'key': 'synthetic-key',
        'enabled': true,
        'spec_type': 'json',
        'spec': jsonEncode({
          'openapi': '3.1.0',
          'info': {'title': 'Terminal', 'version': '1'},
          'paths': <String, dynamic>{},
        }),
      },
    ],
  },
};
final _withServers = {
  'ui': {..._withTool['ui']!, ..._withTerminal['ui']!},
};

const _plain = {
  'ui': {'system': 'Answer briefly.'},
};
const _sharing = {
  'ui': {'system': 'Answer briefly.', 'userLocation': true},
};

Future<Object?> _unreachable() async => throw StateError('unreachable');

void main() {
  late AppDatabase db;

  Future<void> seed() async {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: _chatId,
            title: 'New Chat',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: _answerId,
            chatId: _chatId,
            role: 'assistant',
            content: '',
            createdAt: 1,
            orderIndex: 1,
            payload: '{}',
          ),
        );
  }

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    await seed();
  });

  tearDown(() => db.close());

  /// Has the chat in a folder, and [change] made to that here.
  Future<OutboxOp> changeFolder({
    Map<String, dynamic> change = const {'system_prompt': 'Answer in verse.'},
  }) async {
    await db.foldersDao.upsertServerFolder({
      'id': 'folder-1',
      'name': 'Poems',
      'created_at': 1,
      'updated_at': 1,
    });
    await db
        .update(db.chats)
        .write(const ChatsCompanion(folderId: Value('folder-1')));
    await db.foldersDao.patchFolderDataWithOutbox(
      id: 'folder-1',
      dataPatch: change,
    );
    return db.select(db.outboxOps).getSingle();
  }

  /// The app with [messages] open, on [server].
  Future<void> Function()? whileLocated;

  Future<ProviderContainer> open(
    List<ChatMessage> messages,
    _Server server, {
    String? terminal,
    Model model = const Model(id: 'model-1', name: 'Model 1'),
    Conversation? Function(List<ChatMessage>)? active = _chat,
    TailscaleRouter? router,
    void Function()? connecting,
    ProviderListenable<bool>? personalConnections,
    List<Override> overrides = const [],
  }) async {
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        activeServerProvider.overrideWith((ref) async => _server),
        activeConversationProvider.overrideWith(
          () => _Active(active?.call(messages)),
        ),
        chatMessagesProvider.overrideWith(_Messages.new),
        // The composer's switches read the settings too, for themselves.
        rawUserSettingsProvider.overrideWith((ref) async => const {}),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWith((ref) => ref.watch(_account)),
        currentUserProvider.overrideWith((ref) => ref.watch(_account)),
        systemLanguageTagsProvider.overrideWithValue(const ['pt-BR']),
        selectedModelProvider.overrideWithValue(model),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(_Socket(connecting)),
        locationServiceProvider.overrideWithValue(_Location(whileLocated)),
        selectedFilterIdsProvider.overrideWithValue(const <String>[]),
        selectedTerminalIdProvider.overrideWithValue(terminal),
        syncEngineProvider.overrideWith(_Quiet.new),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
        if (router != null) tailscaleRouterProvider.overrideWithValue(router),
        if (personalConnections != null)
          personalConnectionsOfferedProvider.overrideWith(
            (ref) => ref.watch(personalConnections),
          ),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    // As the app does with every client it makes.
    keepOpenWebUiUserSettings(container, api);
    await container.read(activeServerProvider.future);
    container.read(chatMessagesProvider.notifier).setMessages(messages);
    return container;
  }

  test('a turn waits ten seconds for the change of its folder, and not for one '
      'that was put off, before it or meanwhile', () {
    onFakeTime(() async {
      await db.close();
      final reads = _OpReads();
      db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      await seed();
      final change = await changeFolder();
      Future<_Server> ask() async {
        final server = _Server([() async => _plain]);
        final container = await open(_waiting, server);
        unawaited(_turns.first.run(container, const []));
        await Future<void>.delayed(const Duration(milliseconds: 1));
        return server;
      }

      Future<void> due(int seconds) =>
          (db.update(
            db.outboxOps,
          )..where((op) => op.seq.equals(change.seq))).write(
            OutboxOpsCompanion(
              nextAttemptAt: Value(
                clock.now().millisecondsSinceEpoch ~/ 1000 + seconds,
              ),
            ),
          );

      final waits = await ask();
      await Future<void>.delayed(const Duration(milliseconds: 9990));
      check(waits.completions).isEmpty();
      // The connection came back: due again, and not tried.
      await due(0);
      await Future<void>.delayed(Duration.zero);
      check(waits.completions).isEmpty();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      check(waits.completions).length.equals(1);

      // Nobody looks at the change any more.
      final before = reads.count;
      check(before).isGreaterThan(0);
      await due(0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      check(reads.count).equals(before);

      final meanwhile = await ask();
      check(meanwhile.completions).isEmpty();
      await due(3600);
      await Future<void>.delayed(const Duration(milliseconds: 1));
      check(meanwhile.completions).length.equals(1);

      check((await ask()).completions).length.equals(1);
    });
  });

  // The composer's model is the first column's, the answer regenerated the
  // second's.
  for (final columnCan in [false, true]) {
    test('Regenerate of a comparison\'s column asks for the features its own '
        'model ${columnCan ? 'has' : 'lacks'}, not the composer\'s', () async {
      Model model(String id, {required bool can}) => Model(
        id: id,
        name: id,
        metadata: {
          'info': {
            'meta': {
              'capabilities': {
                'web_search': can,
                'image_generation': can,
                'code_interpreter': can,
              },
            },
          },
        },
      );
      final composer = model('model-1', can: !columnCan);
      final column = model('model-2', can: columnCan);
      final server = _Server([() async => _plain]);
      final container = await open(
        [
          _question.copyWith(
            metadata: const {
              'models': ['model-1', 'model-2'],
            },
          ),
          _message(_answerId, 'assistant', 'Seventeen').copyWith(
            model: 'model-2',
            metadata: const {kMessageModelIdxMetadataKey: 1},
          ),
        ],
        server,
        model: composer,
        overrides: [
          modelsProvider.overrideWithBuild((_, _) => [composer, column]),
          webSearchEnabledProvider.overrideWithBuild((_, _) => true),
          imageGenerationEnabledProvider.overrideWithBuild((_, _) => true),
          codeInterpreterEnabledProvider.overrideWithBuild((_, _) => true),
          backendConfigProvider.overrideWithBuild(
            (_, _) => BackendConfig(
              serverId: _server.id,
              enableCodeInterpreter: true,
              codeInterpreterEngine: 'jupyter',
            ),
          ),
          userPermissionsProvider.overrideWith(
            (ref) async => const {
              'features': {'code_interpreter': true},
            },
          ),
        ],
      );
      await container.read(modelsProvider.future);
      await container.read(backendConfigProvider.future);
      await container.read(userPermissionsProvider.future);

      await Future.any([
        server.asked.future,
        container.read(regenerateLastMessageProvider)(),
      ]);
      await pumpEventQueue();
      final request = server.completions.single;
      check(request['model']).equals('model-2');
      final features = request['features'] as Map<String, dynamic>;
      check({
        for (final feature in [
          'web_search',
          'image_generation',
          'code_interpreter',
        ])
          feature: features[feature] == true,
      }).deepEquals({
        'web_search': columnCan,
        'image_generation': columnCan,
        'code_interpreter': columnCan,
      });
    });
  }

  _ownTerminalTests(open, () => db);

  /// The tasks [turn] asks for on [server].
  Future<Object?> tasksOf(
    ({
      String name,
      List<ChatMessage> messages,
      Future<void> Function(
        ProviderContainer container,
        List<String> tools, {
        String? terminal,
      })
      run,
      Map<String, bool> tasks,
      bool onAnswer,
    })
    turn,
    _Server server,
  ) async {
    final container = await open(turn.messages, server);

    // How the answer lands is not what is asked here, but a turn that ends
    // before it asked for one fails the test.
    await Future.any([server.asked.future, turn.run(container, const [])]);
    await pumpEventQueue();
    return server.completions.single['background_tasks'];
  }

  Map<String, dynamic> choices(bool on) => {
    'ui': {
      'system': 'Answer briefly.',
      'params': {'temperature': 0.3},
      'memory': on,
      'title': {'auto': on},
      'autoTags': on,
      'autoFollowUps': on,
    },
  };

  /// Gives the account a copy of its settings.
  void keep(ProviderContainer container, {List<Object?>? terminals}) {
    container
        .read(openWebUiUserSettingsCacheProvider)
        .remember(
          openWebUiSettingsOwnerKey(
            container,
            container.read(apiServiceProvider),
          )!,
          {
            'ui': {
              ...?choices(true)['ui'] as Map<String, dynamic>?,
              'terminalServers': ?terminals,
            },
          },
        );
  }

  for (final turn in _turns) {
    group(turn.name, () {
      test('goes by the copy when the settings cannot be read', () async {
        final server = _Server([_unreachable, _unreachable]);
        final container = await open(turn.messages, server);
        keep(container);

        await Future.any([server.asked.future, turn.run(container, const [])]);
        await pumpEventQueue();
        final request = server.completions.single;
        check(request['background_tasks'])
            .isA<Map<String, dynamic>>()
            .deepEquals(turn.tasks);
        check(request['params'])
            .isA<Map<String, dynamic>>()['temperature']
            .equals(0.3);
        check(request['features'])
            .isA<Map<String, dynamic>>()['memory']
            .equals(true);
        check(jsonEncode(request['messages'])).contains('Answer briefly.');
        // Open WebUI shortens a long chat only for a request that names the
        // question by its id.
        final question = request['user_message'] as Map;
        final sent = turn.name == 'a message sent in the open chat';
        check(question['content'])
            .equals(sent ? 'And?' : _question.content);
        check(question['id']).isA<String>().isNotEmpty();
        if (!sent) check(question['id']).equals(_question.id);
      });

      test('waits for the change of its folder that is on its way', () async {
        final change = await changeFolder();
        final server = _Server([() async => _plain]);
        final container = await open(turn.messages, server);
        final going = turn.run(container, const []);
        await pumpEventQueue(times: 200);
        check(server.completions).isEmpty();

        await db.outboxDao.markDone(change.seq);
        await Future.any([server.asked.future, going]);
        await pumpEventQueue();
        check(server.completions).length.equals(1);
      });

      test('follows a second read of the settings', () async {
        final server = _Server([_unreachable, () async => choices(true)]);

        check(await tasksOf(turn, server))
            .isA<Map<String, dynamic>>()
            .deepEquals(turn.tasks);
      });

      // With a copy, but for the first: a personal connection takes none. A
      // terminal that is switched on goes along with each message, picked or
      // not.
      for (final (what, tools, terminal, kept, terminals) in [
        ('the settings', const <String>[], null, false, null),
        ('a personal tool', _picked, null, true, null),
        ('a personal terminal', const <String>[], _terminal, true, null),
        (
          'a personal terminal nobody picked',
          const <String>[],
          null,
          true,
          [
            {'url': _terminal, 'key': 'synthetic-key', 'enabled': true},
          ],
        ),
      ]) {
        test('does not go out without $what, and says so', () async {
          final server = _Server([_unreachable, _unreachable]);
          final container = await open(
            turn.messages,
            server,
            terminal: terminal,
          );
          container.read(selectedToolIdsProvider.notifier).set(tools);
          if (kept) keep(container, terminals: terminals);

          Object? refusal;
          try {
            await turn.run(container, tools, terminal: terminal);
          } catch (error) {
            refusal = error;
          }

          check(container.read(selectedToolIdsProvider)).deepEquals(tools);
          check(container.read(personalSelectionNoticeProvider)).isEmpty();
          check(server.completions).isEmpty();
          check(container.read(chatMessagesProvider).last.error?.content)
              .equals(turn.onAnswer ? kSettingsUnreadMessage : null);
          if (refusal != null || !turn.onAnswer) {
            check(chatErrorContentForException(refusal!))
                .equals(kSettingsUnreadMessage);
          }
        });
      }

      // What the turn finds at hand tells of something of the person's own:
      // the copy, a read another turn started, or nothing yet.
      for (final hand in ['the copy', 'an older read', 'nothing']) {
        for (final (what, tools, theirs) in [
          ('nothing', const <String>[], _plain),
          ('the location', const <String>[], _sharing),
          ('a tool it names', _picked, _withTool),
          ('a terminal switched on', const <String>[], _withTerminal),
        ]) {
          for (final own in what == 'nothing'
              ? const ['still says so']
              : const ['still says so', 'says it is gone', 'fails']) {
            test('with $what of their own in $hand, when its read $own',
                () async {
              final older = Completer<Object?>();
              final answers = switch (own) {
                'still says so' => () async => theirs,
                'says it is gone' => () async => _plain,
                _ => _unreachable,
              };
              final server = _Server([
                if (hand == 'an older read') () => older.future,
                answers,
                answers,
              ]);
              final container = await open(turn.messages, server);
              container.read(selectedToolIdsProvider.notifier).set(tools);
              final api = container.read(apiServiceProvider)!;
              final cache = container.read(openWebUiUserSettingsCacheProvider);
              final owner = openWebUiSettingsOwnerKey(container, api)!;
              if (hand == 'the copy') cache.remember(owner, theirs);
              if (hand == 'an older read') {
                cache
                    .read(
                      owner,
                      first: api.getUserSettings,
                      again: api.getUserSettings,
                      current: () => true,
                    )
                    .ignore();
              }

              final run = turn
                  .run(container, tools)
                  .then<void>((_) {}, onError: (Object _) {});
              await pumpEventQueue();
              older.complete(theirs);
              // Refused, it asks for nothing: with none of the settings, or
              // with a server of theirs it would need.
              final refused =
                  own == 'fails' &&
                  (hand == 'nothing' || what != 'the location');
              await (refused ? run : Future.any([server.asked.future, run]));
              await pumpEventQueue();

              check(server.completions).length.equals(refused ? 0 : 1);
              if (!refused) {
                final request = jsonEncode(server.completions.single);
                check([
                  if (request.contains(_place)) 'the location',
                  if (request.contains('https://tools.example'))
                    'a tool it names',
                  if (request.contains('synthetic-key'))
                    'a terminal switched on',
                ]).deepEquals([
                  if (own == 'still says so' && what != 'nothing') what,
                ]);
              }
              // One read more only for what is their own; a stored message
              // needs none for the rest.
              final stored = _turns.indexOf(turn) < 3;
              check(server.settingsReads).equals(
                (hand == 'an older read' ? 1 : 0) +
                    switch (what) {
                      'nothing' =>
                        hand == 'nothing' || hand == 'the copy' && !stored
                            ? 1
                            : 0,
                      _ => own == 'fails' ? 2 : 1,
                    },
              );
            });
          }
        }
      }

      test('does not go out without a terminal the settings page brings while '
          'its own read hangs', () {
        onFakeTime(() async {
          final server = _Server([() => Completer<Object?>().future]);
          final container = await open(turn.messages, server);
          final cache = container.read(openWebUiUserSettingsCacheProvider);
          final owner = openWebUiSettingsOwnerKey(
            container,
            container.read(apiServiceProvider),
          )!;
          cache.remember(owner, _sharing);

          final run = turn
              .run(container, const [])
              .then<void>((_) {}, onError: (Object _) {});
          await pumpEventQueue();
          check(server.settingsReads).equals(1);
          cache.remember(owner, _withTerminal);
          await run;

          check(server.completions).isEmpty();
        });
      });

      test('waits longer than for a copy when it names a tool', () {
        onFakeTime(() async {
          final server = _Server([
            () => Future.delayed(const Duration(seconds: 5), () => _withTool),
          ]);
          final container = await open(turn.messages, server);
          container.read(selectedToolIdsProvider.notifier).set(_picked);
          container
              .read(openWebUiUserSettingsCacheProvider)
              .remember(
                openWebUiSettingsOwnerKey(
                  container,
                  container.read(apiServiceProvider),
                )!,
                _withTool,
              );

          await Future.any([server.asked.future, turn.run(container, _picked)]);
          check(
            jsonEncode(server.completions.single),
          ).contains('https://tools.example');
        });
      });

      test('takes the location along from its one read, answered later than '
          'a copy would be waited for', () {
        onFakeTime(() async {
          final server = _Server([
            () => Future.delayed(const Duration(seconds: 5), () => _sharing),
          ]);
          final container = await open(turn.messages, server);

          await Future.any([server.asked.future, turn.run(container, const [])]);
          check(jsonEncode(server.completions.single)).contains(_place);
          check(server.settingsReads).equals(1);
        });
      });

      test('leaves the location out when its read hangs', () {
        onFakeTime(() async {
          final server = _Server([() => Completer<Object?>().future]);
          final container = await open(turn.messages, server);
          container
              .read(openWebUiUserSettingsCacheProvider)
              .remember(
                openWebUiSettingsOwnerKey(
                  container,
                  container.read(apiServiceProvider),
                )!,
                _sharing,
              );

          await Future.any([server.asked.future, turn.run(container, const [])]);
          final request = server.completions.single;
          check(jsonEncode(request['messages'])).contains('Answer briefly.');
          check(request['variables'])
              .isA<Map<String, dynamic>>()
            ..['{{USER_LOCATION}}'].equals('Unknown')
            // The account has no name: its address doesn't stand in for one.
            ..['{{USER_NAME}}'].equals('User')
            // None is chosen in the app, and the device's is not told.
            ..['{{USER_LANGUAGE}}'].equals('en-US');
          check(
            (container.read(locationServiceProvider) as _Location).lookups,
          ).equals(0);
        });
      });

      for (final before in [false, true]) {
        test('takes no personal connection along that is '
            '${before ? 'forbidden' : 'allowed'} only once its settings are '
            'read', () async {
          final server = _Server([() async => _withServers]);
          late final ProviderContainer container;
          container = await open(
            turn.messages,
            server,
            personalConnections: _allowed,
            connecting: () => container.read(_allowed.notifier).set(!before),
          );
          container.read(_allowed.notifier).set(before);
          container.read(selectedToolIdsProvider.notifier).set(_picked);
          await Future.any([server.asked.future, turn.run(container, _picked)]);
          await pumpEventQueue();
          check(container.read(personalConnectionsOfferedProvider))
              .equals(!before);
          check(server.completions.single['tool_servers'])
              .isA<List<dynamic>>()
              .isEmpty();
          check(container.read(selectedToolIdsProvider)).deepEquals(_picked);
        });
      }

      test('waits for the second read with a personal tool', () async {
        final read = Completer<Object?>();
        final server = _Server([_unreachable, () => read.future]);
        final container = await open(turn.messages, server);
        container.read(selectedToolIdsProvider.notifier).set(_picked);

        final run = turn.run(container, _picked);
        await server.secondRead.future;
        await pumpEventQueue();
        check(server.completions).isEmpty();

        read.complete(_withTool);
        await Future.any([server.asked.future, run]);
        await pumpEventQueue();
        check(server.completions.single['tool_servers'])
            .isA<List<dynamic>>()
            .single
            .isA<Map<String, dynamic>>()['url']
            .equals('https://tools.example');
        check(container.read(selectedToolIdsProvider)).deepEquals(_picked);
        check(container.read(personalSelectionNoticeProvider)).isEmpty();
      });
    });
  }

  test('a turn whose read of the settings runs out of time as Tailscale goes '
      'says that', () {
    onFakeTime(() async {
      final router = TailscaleRouter()
        ..setServerOverrides([
          (url: _server.url, routing: ServerTailscaleRouting.always),
        ])
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.connected,
            proxyPort: 4180,
            proxyUsername: 'u',
            proxyTailnetUsername: 'u-tailnet',
            proxyPassword: 'p',
          ),
        );
      final server = _Server([
        () {
          router.updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
          );
          return Completer<Object?>().future;
        },
      ]);
      final container = await open(_waiting, server, router: router);

      Object? told;
      try {
        await _turns.first.run(container, const []);
      } catch (error) {
        told = error;
      }
      check(server.completions).isEmpty();
      check(tailscaleRefusalIn(told))
          .isNotNull()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.off);
    });
  });

  // These read the picker. The copy may hold a server that is gone.
  for (final turn in _turns.where(
    (turn) => const {'Regenerate', 'Continue'}.contains(turn.name),
  )) {
    test('${turn.name} leaves a tool picked while it reads the settings for '
        'the next turn', () async {
      late final ProviderContainer container;
      Future<Object?> read() async {
        container.read(selectedToolIdsProvider.notifier).set(_picked);
        throw StateError('unreachable');
      }

      final server = _Server([read, read]);
      container = await open(turn.messages, server);
      // Too old to go by without a read.
      withClock(
        Clock.fixed(DateTime.now().subtract(const Duration(minutes: 1))),
        () => container
            .read(openWebUiUserSettingsCacheProvider)
            .remember(
              openWebUiSettingsOwnerKey(
                container,
                container.read(apiServiceProvider),
              )!,
              _withTool,
            ),
      );

      await Future.any([server.asked.future, turn.run(container, const [])]);
      await pumpEventQueue();
      check(server.completions.single['tool_servers'])
          .isA<List<dynamic>>()
          .isEmpty();
      check(container.read(selectedToolIdsProvider)).deepEquals(_picked);
    });
  }

  test('Continue stopped while its settings are read is stopped, not failed, '
      'when they cannot be had', () async {
    var stopped = false;
    Future<Object?> fails() async {
      stopped = true;
      throw StateError('unreachable');
    }

    final server = _Server([fails, fails]);
    final container = await open(_finished, server);

    await check(
      continueOpenWebUiAnswer(container, _answerId, stopped: () => stopped),
    ).throws<ContinueAnswerStopped>();
    check(server.completions).isEmpty();
  });

  for (final switched in [false, true]) {
    test('a save drops the copy of the account that asked for it, '
        '${switched ? 'not of the one in use by then' : 'read meanwhile'}',
        () async {
      final raw = Completer<Object?>();
      final server = _Server([() => raw.future, _unreachable, _unreachable]);
      final container = await open(_finished, server);
      final api = container.read(apiServiceProvider)!;

      final saving = api.updateUserMemoryEnabled(true)..ignore();
      if (switched) container.read(_account.notifier).change('user-2');
      keep(container);
      raw.complete(const <String, dynamic>{});
      await saving.then<void>((_) {}, onError: (Object _) {});

      check(
        container
            .read(openWebUiUserSettingsCacheProvider)
            .copyFor(openWebUiSettingsOwnerKey(container, api)) !=
            null,
      ).equals(switched);
    });
  }

  test("a terminal of the server's own does not need the settings", () async {
    final server = _Server([_unreachable, _unreachable]);
    final container = await open(_waiting, server, terminal: 'terminal-1');
    keep(container);

    await Future.any([
      server.asked.future,
      _turns.first.run(container, const [], terminal: 'terminal-1'),
    ]);
    check(server.completions).length.equals(1);
  });

  // The other turns are given their terminal, these read the picker.
  for (final turn in _turns.skip(3)) {
    test('${turn.name} does not wait for a terminal its model cannot use',
        () async {
      final server = _Server([_unreachable, _unreachable]);
      final container = await open(
        turn.messages,
        server,
        terminal: _terminal,
        model: const Model(
          id: 'model-1',
          name: 'Model 1',
          metadata: {
            'info': {
              'meta': {
                'capabilities': {'terminal': false},
              },
            },
          },
        ),
      );

      keep(container);
      turn.run(container, const []).ignore();
      await server.asked.future;
      await pumpEventQueue();
      check(server.completions).length.equals(1);
    });
  }

  // The turns that keep a copy of the settings for messages sent offline.
  for (final turn in _turns.take(3)) {
    test('${turn.name} keeps no settings read as the account changed',
        () async {
      late ProviderContainer container;
      final server = _Server([
        () async {
          container.read(_account.notifier).change('user-2');
          return {
            'ui': {'system': "The other account's prompt."},
          };
        },
      ]);
      container = await open(turn.messages, server);
      final api = container.read(apiServiceProvider);
      final before = openWebUiSettingsOwnerKey(container, api);

      await check(turn.run(container, const [])).throws<Object>();
      check(server.completions).isEmpty();
      final kept = container.read(openWebUiUserSettingsCacheProvider);
      for (final owner in [before, openWebUiSettingsOwnerKey(container, api)]) {
        check(owner).isNotNull();
        check(kept.copyFor(owner)).isNull();
      }
    });
  }

  for (final (name, messages, run, inOpenChat) in [
    for (final turn in _turns)
      (
        turn.name,
        turn.messages,
        turn.run,
        turn.name != 'an answer in a chat that is not open' &&
            turn.name != 'a comparison',
      ),
    (
      'a comparison in the open chat',
      [..._waiting, _message(_otherAnswerId, 'assistant', '', running: true)],
      (ProviderContainer container, List<String> tools, {String? terminal}) =>
          _compare(container, tools, terminal: terminal, live: true),
      true,
    ),
  ]) {
    test('$name ${inOpenChat ? 'switches off' : 'leaves alone the pick of'} '
        'a tool server that was removed', () async {
      final server = _Server([() async => const <String, dynamic>{}]);
      final container = await open(messages, server);
      container.read(selectedToolIdsProvider.notifier).set(_picked);

      await Future.any([server.asked.future, run(container, _picked)]);
      await pumpEventQueue();
      check(server.completions).length.equals(1);
      check(container.read(selectedToolIdsProvider))
          .deepEquals(inOpenChat ? const [] : _picked);
      check(container.read(personalSelectionNoticeProvider).isEmpty)
          .equals(!inOpenChat);
    });
  }

  // The turns that can wait for their request.
  for (final turn in _turns.take(3)) {
    test('${turn.name} asks for no title in a chat named while its request was '
        'prepared, and for the other tasks still', () async {
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: _chatId,
        payload: const RequestCompletionPayload(
          assistantMessageId: _answerId,
          model: 'model-1',
        ).toJson(),
      );
      whileLocated = () => db.outboxDao.nameCompletions(_chatId);
      addTearDown(() => whileLocated = null);
      final server = _Server([() async => choices(true)]);

      check(await tasksOf(turn, server))
          .isA<Map<String, dynamic>>()
          .deepEquals({...turn.tasks}..remove('title_generation'));
    });
  }

  test('settings with the tasks off ask for none', () async {
    final server = _Server([() async => choices(false)]);

    check(await tasksOf(_turns.first, server))
        .isA<Map<String, dynamic>>()
        .isEmpty();
  });

  // No connection is not the server's doing, however the read ends. Nothing was
  // sent then, so the outbox holds a message for it and spends no try.
  for (final (how, end) in <(String, Future<Object?> Function())>[
    (
      'fails',
      () async => throw DioException.connectionError(
        requestOptions: RequestOptions(),
        reason: 'unreachable',
      ),
    ),
    ('gets a proxy\'s words', () async => 'Bad gateway'),
    ('runs out of time', () => Completer<Object?>().future),
  ]) {
    for (final drops in [false, true]) {
      test('a turn whose read of the settings $how says '
          '${drops ? 'that the connection went meanwhile' : 'so'}', () {
        onFakeTime(() async {
          late final ProviderContainer container;
          Future<Object?> read() {
            if (drops) container.read(_online.notifier).drop();
            return end();
          }

          final server = _Server([read, read]);
          container = await open(_waiting, server);

          Object? told;
          try {
            await _turns.first.run(container, const []);
          } catch (error) {
            told = error;
          }
          check(server.completions).isEmpty();
          if (drops) {
            check(told).isA<DioException>().isA<OutboxDeferralException>();
          } else {
            check(told).isA<ChatSettingsUnread>();
          }
        });
      });
    }
  }

  for (final turn in _turns.take(3)) {
    test('${turn.name} that waited two minutes waits on, and spends no try, '
        'when the connection goes while its settings are read', () {
      onFakeTime(() async {
        late final ProviderContainer container;
        Future<Object?> read() async {
          container.read(_online.notifier).drop();
          return Completer<Object?>().future;
        }

        final server = _Server([read]);
        container = await open(turn.messages, server);
        keep(container);
        await Future<void>.delayed(const Duration(minutes: 2));

        await check(
          turn.run(container, const []),
        ).throws<OutboxDeferralException>();
        check(server.completions).isEmpty();
      });
    });

    test('${turn.name} waits 3 seconds in all for a read it joins and then one '
        'of its own', () {
      onFakeTime(() async {
        final server = _Server([
          () => Future.delayed(const Duration(milliseconds: 2900), () => _sharing),
          () => Completer<Object?>().future,
        ]);
        final container = await open(turn.messages, server);
        keep(container);
        await Future<void>.delayed(const Duration(minutes: 2));

        // Another message's read, which this one joins.
        final cache = container.read(openWebUiUserSettingsCacheProvider);
        final api = container.read(apiServiceProvider)!;
        unawaited(
          cache.read(
            openWebUiSettingsOwnerKey(container, api),
            first: () => api.getUserSettings(),
            again: () => api.getUserSettings(),
            current: () => true,
            stored: true,
          ),
        );
        final waited = clock.stopwatch()..start();
        await Future.any([server.asked.future, turn.run(container, const [])]);
        check(server.settingsReads).equals(2);
        check(server.completions).length.equals(1);
        check(waited.elapsed).isLessThan(const Duration(milliseconds: 3500));
      });
    });

    test('${turn.name} with a copy of the settings waits, and spends no try, '
        'when the connection goes while they are read', () async {
      late final ProviderContainer container;
      Future<Object?> read() async {
        container.read(_online.notifier).drop();
        throw StateError('unreachable');
      }

      final server = _Server([read, read]);
      container = await open(turn.messages, server);
      container
          .read(openWebUiUserSettingsCacheProvider)
          .remember(
            openWebUiSettingsOwnerKey(
              container,
              container.read(apiServiceProvider),
            )!,
            _sharing,
          );

      await check(
        turn.run(container, const []),
      ).throws<OutboxDeferralException>();
      check(server.completions).isEmpty();
    });
  }

  // It has no chat yet when the settings are asked for.
  test('a refused first message of a temporary chat stays in it', () async {
    final server = _Server([_unreachable, _unreachable]);
    final container = await open(const [], server, active: null);
    container.read(temporaryChatEnabledProvider.notifier).set(true);

    try {
      await sendMessageWithContainer(container, 'And?', null, const []);
    } catch (_) {}

    check(server.completions).isEmpty();
    final [question, answer] = container.read(chatMessagesProvider);
    check(question.content).equals('And?');
    check(answer.error?.content).equals(kSettingsUnreadMessage);
    check(container.read(activeConversationProvider)).isNotNull();
  });

  test('an account that saved nothing gets the defaults', () async {
    final server = _Server([() async => null]);

    check(await tasksOf(_turns.first, server))
        .isA<Map<String, dynamic>>()
        .deepEquals(_turns.first.tasks);
    check(server.settingsReads).equals(1);
  });
}
