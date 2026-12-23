import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2, isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kSettingsUnreadMessage;
import 'package:conduit_core/services/location_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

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
        return _json(await read());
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

/// Connects as the turn asks it to.
class _Socket extends SocketService {
  _Socket() : super(serverConfig: _server);

  bool _connected = false;

  @override
  bool get isConnected => _connected;

  @override
  String? get sessionId => 'socket-1';

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => _connected = true;
}

/// Says when a turn asks for the location, its last question before the
/// request.
class _Location extends LocationService {
  final asked = Completer<void>();

  @override
  Future<String?> resolveLocationForRequest(
    Map<String, dynamic>? userSettings, {
    ApiService? api,
    Iterable<String?> prompts = const <String?>[],
  }) async {
    asked.complete();
    return null;
  }
}

class _Active extends ActiveConversationNotifier {
  _Active(this.chat);

  final Conversation chat;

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

class _Quiet extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String requestedChatId) async => null;

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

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
        run: (container, tools, {terminal}) => runComparisonCompletion(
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
          live: false,
          toolIds: tools,
          terminalId: terminal,
          recoveryAttempts: 1,
          recoveryDelay: Duration.zero,
        ),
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

Future<Object?> _unreachable() async => throw StateError('unreachable');

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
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
  });

  tearDown(() => db.close());

  /// The app with [messages] open, on [server].
  Future<ProviderContainer> open(
    List<ChatMessage> messages,
    _Server server, {
    String? terminal,
    Model model = const Model(id: 'model-1', name: 'Model 1'),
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
        activeConversationProvider.overrideWith(() => _Active(_chat(messages))),
        chatMessagesProvider.overrideWith(_Messages.new),
        // The composer's switches read the settings too, for themselves.
        rawUserSettingsProvider.overrideWith((ref) async => const {}),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        selectedModelProvider.overrideWithValue(model),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(_Socket()),
        locationServiceProvider.overrideWithValue(_Location()),
        selectedFilterIdsProvider.overrideWithValue(const <String>[]),
        selectedTerminalIdProvider.overrideWithValue(terminal),
        syncEngineProvider.overrideWith(_Quiet.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    container.read(chatMessagesProvider.notifier).setMessages(messages);
    return container;
  }

  /// The tasks [turn] asks for on [server]. With [atTheLast], that runs once
  /// everything but the request itself is prepared, and the request waits for
  /// it, as it does for a Stop under way in its chat.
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
    _Server server, {
    Future<void> Function()? atTheLast,
  }) async {
    final container = await open(turn.messages, server);

    if (atTheLast != null) {
      final location = container.read(locationServiceProvider) as _Location;
      unawaited(
        container.read(apiServiceProvider)!.holdingChatCompletions(
          _chatId,
          () async {
            await location.asked.future;
            await pumpEventQueue();
            check(server.completions).isEmpty();
            await atTheLast();
            await pumpEventQueue();
          },
        ),
      );
    }

    // How the answer lands is not what is asked here, but a turn that ends
    // before it asked for one fails the test.
    await Future.any([server.asked.future, turn.run(container, const [])]);
    await pumpEventQueue();
    return server.completions.single['background_tasks'];
  }

  Map<String, dynamic> choices(bool on) => {
    'ui': {
      'title': {'auto': on},
      'autoTags': on,
      'autoFollowUps': on,
    },
  };

  for (final turn in _turns) {
    group(turn.name, () {
      test('asks for nothing when the settings cannot be read', () async {
        final server = _Server([_unreachable, _unreachable]);

        check(await tasksOf(turn, server))
            .isA<Map<String, dynamic>>()
            .isEmpty();
        check(server.settingsReads).equals(2);
      });

      test('follows a second read that ends just before the request', () async {
        final again = Completer<Object?>();
        final server = _Server([_unreachable, () => again.future]);

        final tasks = await tasksOf(
          turn,
          server,
          atTheLast: () async => again.complete(choices(true)),
        );
        check(tasks).isA<Map<String, dynamic>>().deepEquals(turn.tasks);
      });

      for (final (what, tools, terminal) in [
        ('tool', _picked, null),
        ('terminal', const <String>[], _terminal),
      ]) {
        test('keeps a personal $what and does not go out without it', () async {
          final server = _Server([_unreachable, _unreachable]);
          final container = await open(
            turn.messages,
            server,
            terminal: terminal,
          );
          container.read(selectedToolIdsProvider.notifier).set(tools);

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

  /// Has [container]'s account seen its settings before.
  void seen(ProviderContainer container) =>
      container.read(openWebUiUserSettingsCacheProvider).remember(
        openWebUiSettingsOwnerKey(
          container,
          container.read(apiServiceProvider),
        )!,
        const {
          'ui': {
            'system': 'Be brief.',
            'params': {'temperature': 0.3},
          },
        },
      );

  Future<void> seconds(int count) => Future.delayed(Duration(seconds: count));

  for (final turn in _turns) {
    test('${turn.name} waits three seconds at most, then goes out with the '
        'settings last seen', () {
      onFakeTime(() async {
        final server = _Server([() => Completer<Object?>().future]);
        final container = await open(turn.messages, server);
        seen(container);

        turn.run(container, const []).ignore();
        await seconds(2);
        check(server.completions).isEmpty();
        await seconds(2);

        final sent = server.completions.single;
        check((sent['messages'] as List).first)
            .isA<Map<String, dynamic>>()
            .deepEquals({'role': 'system', 'content': 'Be brief.'});
        check(sent['params'])
            .isA<Map<String, dynamic>>()
            .deepEquals({'temperature': 0.3});
        check(sent['background_tasks']).isA<Map<String, dynamic>>().isEmpty();
        check(server.settingsReads).equals(1);
      });
    });
  }

  for (final (what, copy, tools, terminal) in [
    ('nothing seen of them yet', false, const <String>[], null),
    ('a personal tool', true, _picked, null),
    ('a personal terminal', true, const <String>[], _terminal),
  ]) {
    test('a turn with $what waits for the settings', () {
      onFakeTime(() async {
        final read = Completer<Object?>();
        final server = _Server([() => read.future]);
        final container = await open(_turns.first.messages, server);
        if (copy) seen(container);

        _turns.first.run(container, tools, terminal: terminal).ignore();
        await seconds(20);
        check(server.completions).isEmpty();

        read.complete(_withTool);
        await seconds(1);
        check(server.completions).length.equals(1);
      });
    });
  }

  test('a queued turn stored with its settings waits three seconds at most, '
      'though nothing was seen of them', () {
    onFakeTime(() async {
      final server = _Server([() => Completer<Object?>().future]);
      final container = await open(_waiting, server);

      runQueuedCompletion(
        container,
        chatId: _chatId,
        assistantMessageId: _answerId,
        model: 'model-1',
        chatSettings: OpenWebUiChatSettingsSnapshot(
          params: const {},
          baseline: OpenWebUiAdmittedBaseline(systemMessage: 'As admitted.'),
        ),
      ).ignore();
      await seconds(4);

      check((server.completions.single['messages'] as List).first)
          .isA<Map<String, dynamic>>()['content']
          .equals('As admitted.');
    });
  });

  test("a terminal of the server's own does not need the settings", () async {
    final server = _Server([_unreachable, _unreachable]);
    final container = await open(_waiting, server, terminal: 'terminal-1');

    await Future.any([
      server.asked.future,
      _turns.first.run(container, const [], terminal: 'terminal-1'),
    ]);
    check(server.completions).length.equals(1);
  });

  // The other turns are given their terminal, these read the picker.
  for (final turn in _turns.skip(3)) {
    test('${turn.name} does not wait for a terminal its model cannot use', () {
      onFakeTime(() async {
        final server = _Server([() => Completer<Object?>().future]);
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
        seen(container);

        turn.run(container, const []).ignore();
        await seconds(4);
        check(server.completions).length.equals(1);
      });
    });
  }

  // One reader decides these for every turn.
  test('a turn goes out while the settings are read again', () async {
    final server = _Server([_unreachable, () => Completer<Object?>().future]);

    check(await tasksOf(_turns.first, server))
        .isA<Map<String, dynamic>>()
        .isEmpty();
    check(server.settingsReads).equals(2);
  });

  test('a second read that finds the tasks off asks for none', () async {
    final again = Completer<Object?>();
    final server = _Server([_unreachable, () => again.future]);

    final tasks = await tasksOf(
      _turns.first,
      server,
      atTheLast: () async => again.complete(choices(false)),
    );
    check(tasks).isA<Map<String, dynamic>>().isEmpty();
  });

  test('an account that saved nothing gets the defaults', () async {
    final server = _Server([() async => null]);

    check(await tasksOf(_turns.first, server))
        .isA<Map<String, dynamic>>()
        .deepEquals(_turns.first.tasks);
    check(server.settingsReads).equals(1);
  });
}
