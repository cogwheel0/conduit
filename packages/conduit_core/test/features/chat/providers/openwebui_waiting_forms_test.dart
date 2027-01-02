import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSessionScope, openChatAnswersProvider;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show uiRequestPortProvider;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/testing.dart' show openWebUiStorageOpenOverrides;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

part 'openwebui_form_holder_cases.dart';

const _ada = User(
  id: 'user-ada',
  username: 'ada',
  email: 'ada@example.test',
  role: 'user',
);

class _Account extends Notifier<User?> {
  @override
  User? build() => _ada;

  void signInAs(User? user) => state = user;
}

final _accountProvider = NotifierProvider<_Account, User?>(_Account.new);

/// Stands for the saved servers, which the active server reads: read again
/// when an account is added or removed.
class _Servers extends Notifier<int> {
  @override
  int build() => 0;

  void readAgain() => state++;
}

final _serversProvider = NotifierProvider<_Servers, int>(_Servers.new);

class _Person extends Notifier<String?> {
  @override
  String? build() => 'user-ada';

  void become(String? id) => state = id;
}

/// The account's socket, which says when it has been closed.
class _Socket extends SocketService {
  _Socket(String token) : super(serverConfig: server, authToken: token);

  static const server = ServerConfig(
    id: 'server-1',
    name: 'Harbour',
    url: 'https://owui.example',
  );

  bool closed = false;

  @override
  void connectBestEffort({bool force = false, required String reason}) {}

  @override
  void dispose() {
    closed = true;
    super.dispose();
  }
}

Map<String, dynamic> _form(String interaction) => <String, dynamic>{
  'mode': 'form',
  'message': 'Which berth?',
  'server_name': 'harbour',
  'interaction_id': interaction,
  'requestedSchema': <String, dynamic>{
    'type': 'object',
    'properties': <String, dynamic>{
      'berth': {
        'type': 'string',
        'enum': ['n', 's'],
      },
    },
  },
};

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Berths',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

/// A socket service on a socket that never connects for real: what it
/// sends stays in the socket's buffer, and the test plays Open WebUI's
/// answers.
({SocketService service, List<io.Socket> sockets}) _socketService() {
  final sockets = <io.Socket>[];
  final service = SocketService(
    serverConfig: const ServerConfig(
      id: 'server-1',
      name: 'Harbour',
      url: 'https://owui.example',
    ),
    authToken: 'token-ada',
    socketFactory: (base, builder, serverConfig) {
      final socket = io.io('http://localhost:19000', <String, dynamic>{
        'autoConnect': false,
        'forceNew': true,
        'reconnection': false,
      });
      sockets.add(socket);
      return socket;
    },
  );
  return (service: service, sockets: sockets);
}

void main() {
  late InMemoryKeyValueStore prefs;

  setUp(() {
    prefs = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(prefs);
    addTearDown(PreferencesStore.debugReset);
  });

  ProviderContainer container({
    SocketService? socket,
    List<Override> overrides = const [],
  }) {
    final container = ProviderContainer(
      overrides: [
        currentUserProvider2.overrideWith((ref) => ref.watch(_accountProvider)),
        socketServiceProvider.overrideWithValue(socket),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('a form whose connection goes waits, paused, and sent again with its '
      'id is the same form, answered once over the new connection', () async {
    final first = _socketService();
    final second = _socketService();
    addTearDown(second.service.dispose);
    final c = container();
    final notifier = c.read(openWebUiLivePromptProvider.notifier);
    final overFirst = <Object?>[];
    final overSecond = <Object?>[];
    notifier.handleSocketRequest(
      conversationId: 'chat-1',
      type: 'request:elicitation',
      data: _form('i-1'),
      acknowledge: overFirst.add,
      socket: first.service,
    );
    final identity = c.read(openWebUiLivePromptProvider)!.prompt.identity;

    first.service.dispose();
    await Future<void>.value();
    final paused = c.read(openWebUiLivePromptProvider)!;
    check(paused.reconnecting).isTrue();
    check(paused.prompt.identity).equals(identity);
    // Nothing can carry an answer now.
    notifier.respondElicitation(identity, const {'action': 'decline'});
    check(c.read(openWebUiLivePromptProvider)).isNotNull();

    notifier.handleSocketRequest(
      conversationId: 'chat-1',
      type: 'request:elicitation',
      data: _form('i-1'),
      acknowledge: overSecond.add,
      socket: second.service,
    );
    final back = c.read(openWebUiLivePromptProvider)!;
    check(back.reconnecting).isFalse();
    check(back.prompt.identity).equals(identity);
    notifier.respondElicitation(identity, const {'action': 'decline'});

    check(overFirst).isEmpty();
    check(overSecond).deepEquals([
      {'action': 'decline'},
    ]);
    check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
  });

  for (final inWindow in [true, false]) {
    test('a call hears what is asked in the chat of '
        '${inWindow ? 'its window alone' : "the app's page"}, also once the '
        'chat has another id', () async {
      final app = container(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      final window = ChatSessionScope.open(app);
      addTearDown(window.dispose);
      final (here, there) = inWindow
          ? (window.container, app)
          : (app, window.container);
      bool asks(ProviderContainer chat) => chat.read(openWebUiAsksHereProvider);
      for (final chat in [here, there]) {
        chat.read(activeConversationProvider.notifier).set(_chat('local:one'));
      }
      here
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'local:one',
            type: 'confirmation',
            data: const {'title': 'Close the lock?', 'message': 'Now'},
            acknowledge: (_) {},
          );
      check((asks(here), asks(there))).equals((true, false));
      here
          .read(activeConversationProvider.notifier)
          .remapIdInPlace(fromId: 'local:one', toId: 'chat-1');
      check(asks(here)).isTrue();
      await pumpEventQueue();
      check(asks(here)).isTrue();
    });
  }

  group('a form in a window\'s chat', () {
    late ProviderContainer app;
    late ChatSessionScope window;
    late ({SocketService service, List<io.Socket> sockets}) socket;
    late List<Object?> replies;

    /// Open WebUI sends the form of chat-1, with nobody streaming its answer.
    void sent() => socket.service.debugHandleChatEvent(<String, dynamic>{
      'chat_id': 'chat-1',
      'message_id': 'answer-1',
      'data': <String, dynamic>{
        'type': 'request:elicitation',
        'data': _form('i-1'),
      },
    }, replies.add);

    setUp(() {
      replies = <Object?>[];
      socket = _socketService();
      addTearDown(socket.service.dispose);
      app = container(
        socket: socket.service,
        overrides: [openWebUiLeftQuestionsProvider.overrideWithValue(false)],
      );
      app.read(openWebUiWaitingFormsProvider);
      window = ChatSessionScope.open(app);
      addTearDown(window.dispose);
      final first = _socketService();
      window.container
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'chat-1',
            type: 'request:elicitation',
            data: _form('i-1'),
            acknowledge: replies.add,
            socket: first.service,
          );
      first.service.dispose();
    });

    test('waits for the next connection, and is answered over it', () async {
      await pumpEventQueue();
      OpenWebUiLivePromptState? held() =>
          window.container.read(openWebUiLivePromptProvider);
      final identity = held()!.prompt.identity;
      check(held()!.reconnecting).isTrue();
      check(app.read(awaitingApprovalChatIdsProvider)).contains('chat-1');

      sent();
      check(held()!.reconnecting).isFalse();
      check(held()!.prompt.identity).equals(identity);
      check(app.read(openWebUiLivePromptProvider)).isNull();
      window.container
          .read(openWebUiLivePromptProvider.notifier)
          .respondElicitation(identity, const {'action': 'decline'});
      check(replies).deepEquals([
        {'action': 'decline'},
      ]);
      check(app.read(openWebUiWaitingFormsProvider)).isEmpty();
    });

    test('goes on in the app\'s own once the window\'s chat closes', () async {
      await pumpEventQueue();
      sent();
      window.dispose();
      await pumpEventQueue();
      check(replies).isEmpty();
      final held = app.read(openWebUiLivePromptProvider);
      check(held?.conversationId).equals('chat-1');
      app
          .read(openWebUiLivePromptProvider.notifier)
          .respondElicitation(held!.prompt.identity, const {
            'action': 'decline',
          });
      check(replies).deepEquals([
        {'action': 'decline'},
      ]);
    });

    test('is left unanswered, and its chat kept, as the app closes', () async {
      await pumpEventQueue();
      sent();
      window.dispose();
      app.dispose();
      await pumpEventQueue();
      check(replies).isEmpty();
      check(
        jsonDecode(prefs.getString(PreferenceKeys.openWebUiWaitingForms)!)
            as Map,
      ).keys.deepEquals(['chat-1']);
    });
  });

  _holderCases(container);

  test('a form not sent again within a minute of its connection going is '
      'let go', () {
    fakeAsync((time) {
      final first = _socketService();
      final c = container();
      c
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'chat-1',
            type: 'request:elicitation',
            data: _form('i-1'),
            acknowledge: (_) {},
            socket: first.service,
          );
      first.service.dispose();
      time.flushMicrotasks();
      check(c.read(openWebUiLivePromptProvider)?.reconnecting).equals(true);

      time.elapse(const Duration(seconds: 59));
      check(c.read(openWebUiLivePromptProvider)).isNotNull();
      time.elapse(const Duration(seconds: 1));

      check(c.read(openWebUiLivePromptProvider)).isNull();
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
    });
  });

  test('a connection that drops again before the form is sent again keeps '
      'it waiting for the next one, with its first deadline', () {
    fakeAsync((time) {
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final c = container(socket: socket.service);
      c.read(openWebUiWaitingFormsProvider);
      socket.service.connect();
      time.flushMicrotasks();
      final io = socket.sockets.single;
      void answerLast(Object? reply) => io.onack(<String, dynamic>{
        'id': io.acks.keys.last,
        'data': <Object?>[reply],
      });
      void connects() {
        io.emitReserved('connect');
        answerLast(<String, dynamic>{'id': 'user-ada', 'name': 'Ada'});
      }

      void drops() {
        io
          ..connected = false
          ..emitReserved('disconnect', 'transport close');
        time.flushMicrotasks();
      }

      connects();
      final notifier = c.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: _form('i-1'),
        acknowledge: (_) {},
        socket: socket.service,
      );
      answerLast(true);
      final first = c.read(openWebUiLivePromptProvider)!;

      drops();
      connects();
      answerLast(true);
      // Gone again before Open WebUI sends the form over this one.
      time.elapse(const Duration(seconds: 2));
      drops();
      time.elapse(const Duration(seconds: 10));
      check(c.read(openWebUiLivePromptProvider)?.reconnecting).equals(true);
      check(c.read(openWebUiWaitingFormsProvider).keys).deepEquals(['chat-1']);

      connects();
      answerLast(true);
      final replies = <Object?>[];
      socket.service.debugHandleChatEvent(<String, dynamic>{
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': <String, dynamic>{
          'type': 'request:elicitation',
          'data': _form('i-1'),
        },
      }, replies.add);
      final back = c.read(openWebUiLivePromptProvider)!;
      check(back.reconnecting).isFalse();
      check(back.prompt.identity).equals(first.prompt.identity);
      check(back.expiresAt).equals(first.expiresAt);
      notifier.respondElicitation(back.prompt.identity, const {
        'action': 'decline',
      });
      check(replies).deepEquals([
        {'action': 'decline'},
      ]);

      // The minute counts from the first drop, however many follow.
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: _form('i-2'),
        acknowledge: (_) {},
        socket: socket.service,
      );
      answerLast(true);
      drops();
      time.elapse(const Duration(seconds: 30));
      connects();
      answerLast(true);
      time.elapse(const Duration(seconds: 2));
      drops();
      time.elapse(const Duration(seconds: 27));
      check(c.read(openWebUiLivePromptProvider)?.reconnecting).equals(true);
      time.elapse(const Duration(seconds: 1));
      check(c.read(openWebUiLivePromptProvider)).isNull();
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
    });
  });

  // The answer of the first of two waiting messages has no stream here.
  for (final (name, app, window, shown, stopped, takes) in [
    ('of the open chat is taken', 'chat-1', null, true, false, 'app'),
    (
      'goes past a fork with the same answer to the chat itself',
      'chat-fork',
      'chat-1',
      true,
      false,
      'window',
    ),
    (
      'of a chat whose last window closed is cancelled',
      null,
      'chat-1',
      false,
      false,
      null,
    ),
    ('of a stopped answer is cancelled', 'chat-1', null, true, true, null),
  ]) {
    for (final (type, data) in [
      ('request:elicitation', _form('i-1')),
      ('confirmation', {'title': 'Close the lock?', 'message': 'Now'}),
      ('input', {'title': 'Which berth?'}),
      (
        'request:user_input',
        {
          'questions': [
            {
              'id': 'berth',
              'header': 'Berth',
              'question': 'Which berth?',
              'options': [
                {'label': 'North', 'description': 'By the lock'},
                {'label': 'South', 'description': 'By the pier'},
              ],
            },
          ],
        },
      ),
    ]) {
    test('a $type no stream takes $name', () async {
      final dialogs = _Dialogs();
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'chat-1',
        payload: RequestCompletionPayload(
          assistantMessageId: 'answer-1',
          model: 'model-0',
          submitted: true,
          stopped: stopped,
        ).toJson(),
      );
      final c = container(
        socket: socket.service,
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isOnlineProvider.overrideWithValue(true),
          uiRequestPortProvider.overrideWithValue(dialogs),
          // As a host of windows: a chat no window shows keeps nothing.
          openWebUiLeftQuestionsProvider.overrideWithValue(false),
        ],
      );
      c.read(openWebUiWaitingFormsProvider);
      final scope = ChatSessionScope.open(c, isShown: () => shown);
      addTearDown(scope.dispose);
      for (final (container, chat) in [(c, app), (scope.container, window)]) {
        if (chat == null) continue;
        container
            .read(activeConversationProvider.notifier)
            .set(
              _chat(chat),
            );
        container.listen(openChatAnswersProvider, (_, _) {});
      }
      await pumpEventQueue();

      final replies = <Object?>[];
      socket.service.debugHandleChatEvent(<String, dynamic>{
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': <String, dynamic>{
          'type': type,
          'data': data,
        },
      }, replies.add);
      await pumpEventQueue();

      // A text question is a dialog of the host's, not a prompt of the chat's.
      final dialog = type == 'input';
      check({
        if (c.read(openWebUiLivePromptProvider) != null) 'app',
        if (scope.container.read(openWebUiLivePromptProvider) != null) 'window',
      }).deepEquals({if (!dialog) ?takes});
      check(dialogs.asked).deepEquals([
        if (dialog && takes != null) 'Which berth? chat-1',
      ]);
      check(replies).deepEquals([
        if (takes == null && type == 'request:elicitation')
          {'action': 'cancel'},
        if (dialog && takes != null) 'North',
      ]);
    });
    }
  }

  test('a waiting form\'s chat is kept by its id and deadline only, marked '
      'in the chat list, and let go once it is answered', () {
    fakeAsync((time) {
      final c = container();
      final notifier = c.read(openWebUiLivePromptProvider.notifier);
      final arrived = clock.now();
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: _form('i-1'),
        acknowledge: (_) {},
      );
      final deadline = arrived.add(const Duration(minutes: 2));
      check(c.read(openWebUiWaitingFormsProvider))
          .deepEquals({'chat-1': deadline});
      check(
        jsonDecode(prefs.getString(PreferenceKeys.openWebUiWaitingForms)!)
            as Map,
      ).deepEquals({'chat-1': deadline.millisecondsSinceEpoch});
      check(c.read(awaitingApprovalChatIdsProvider)).contains('chat-1');

      notifier.respondElicitation(
        c.read(openWebUiLivePromptProvider)!.prompt.identity,
        const {'action': 'cancel'},
      );
      time.flushMicrotasks();

      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(prefs.getString(PreferenceKeys.openWebUiWaitingForms)).isNull();
      check(c.read(awaitingApprovalChatIdsProvider))
          .not((it) => it.contains('chat-1'));
    });
  });

  test('after a relaunch the kept chat is joined, a form sent again is held '
      'with its first deadline, and one not sent within seconds of the join '
      'lets the chat go', () {
    fakeAsync((time) {
      // As kept: to the millisecond.
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        clock.now().add(const Duration(seconds: 90)).millisecondsSinceEpoch,
      );
      prefs.setString(
        PreferenceKeys.openWebUiWaitingForms,
        jsonEncode({
          'chat-1': deadline.millisecondsSinceEpoch,
          'chat-2': deadline.millisecondsSinceEpoch,
        }),
      );
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final c = container(socket: socket.service);
      check(c.read(openWebUiWaitingFormsProvider).keys)
          .unorderedEquals(['chat-1', 'chat-2']);
      check(c.read(awaitingApprovalChatIdsProvider)).contains('chat-2');

      socket.service.connect();
      time.flushMicrotasks();
      final io = socket.sockets.single
        ..id = 'session-1'
        ..emitReserved('connect');
      void answerLast(Object? reply) => io.onack(<String, dynamic>{
        'id': io.acks.keys.last,
        'data': <Object?>[reply],
      });
      answerLast(<String, dynamic>{'id': 'user-ada', 'name': 'Ada'});
      // Both chats' joins are out; Open WebUI takes them.
      for (final _ in [1, 2]) {
        answerLast(true);
      }

      // The server sends chat-1's form again; no stream follows it.
      final replies = <Object?>[];
      socket.service.debugHandleChatEvent(<String, dynamic>{
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': <String, dynamic>{
          'type': 'request:elicitation',
          'data': _form('i-1'),
        },
      }, replies.add);
      check(replies).isEmpty();
      final held = c.read(openWebUiLivePromptProvider)!;
      check(held.conversationId).equals('chat-1');
      check(held.expiresAt).equals(deadline);

      time.elapse(kOpenWebUiFormResendWait);
      check(c.read(openWebUiWaitingFormsProvider).keys).deepEquals(['chat-1']);
      check(c.read(awaitingApprovalChatIdsProvider))
          .not((it) => it.contains('chat-2'));
    });
  });

  test('another account removed reads the active server again, and leaves '
      'its waiting forms; another server made active lets them go', () {
    fakeAsync((time) {
      const lab = ServerConfig(
        id: 'server-lab',
        name: 'Lab',
        url: 'https://lab.example',
      );
      const shed = ServerConfig(
        id: 'server-shed',
        name: 'Shed',
        url: 'https://shed.example',
      );
      final reads = <Completer<ServerConfig?>>[];
      final c = container(
        overrides: [
          activeServerProvider.overrideWith((ref) {
            ref.watch(_serversProvider);
            final read = Completer<ServerConfig?>();
            reads.add(read);
            return read.future;
          }),
        ],
      );
      c.read(openWebUiWaitingFormsProvider);
      reads.last.complete(lab);
      time.flushMicrotasks();
      c
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'chat-1',
            type: 'request:elicitation',
            data: _form('i-1'),
            acknowledge: (_) {},
          );

      // Removing an account that is not the active one reads the servers
      // again: the active one is the same throughout.
      c.read(_serversProvider.notifier).readAgain();
      c.read(activeServerProvider);
      time.elapse(Duration.zero);
      check(reads).length.equals(2);
      reads.last.complete(lab);
      time.elapse(Duration.zero);
      check(c.read(openWebUiWaitingFormsProvider).keys).deepEquals(['chat-1']);
      check(c.read(openWebUiLivePromptProvider)).isNotNull();

      c.read(_serversProvider.notifier).readAgain();
      c.read(activeServerProvider);
      time.elapse(Duration.zero);
      reads.last.complete(shed);
      time.elapse(Duration.zero);
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(c.read(openWebUiLivePromptProvider)).isNull();
    });
  });

  test('a kept chat no live prompt holds is let go a minute after its '
      'first drop, a relaunch counting as one, however many follow', () {
    fakeAsync((time) {
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        clock.now().add(const Duration(seconds: 100)).millisecondsSinceEpoch,
      );
      prefs.setString(
        PreferenceKeys.openWebUiWaitingForms,
        jsonEncode({'chat-1': deadline.millisecondsSinceEpoch}),
      );
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final c = container(socket: socket.service);
      c.read(openWebUiWaitingFormsProvider);
      socket.service.connect();
      time.flushMicrotasks();
      final io = socket.sockets.single;
      void answerLast(Object? reply) => io.onack(<String, dynamic>{
        'id': io.acks.keys.last,
        'data': <Object?>[reply],
      });
      void connects() {
        io.emitReserved('connect');
        answerLast(<String, dynamic>{'id': 'user-ada', 'name': 'Ada'});
        // The kept chat joined again, and Open WebUI takes it.
        answerLast(true);
      }

      void drops() {
        io
          ..connected = false
          ..emitReserved('disconnect', 'transport close');
        time.flushMicrotasks();
      }

      // Joined after the relaunch, and gone before Open WebUI sends the
      // form; again half a minute later.
      connects();
      time.elapse(const Duration(seconds: 2));
      drops();
      time.elapse(const Duration(seconds: 28));
      connects();
      time.elapse(const Duration(seconds: 2));
      drops();
      time.elapse(const Duration(seconds: 27));
      check(c.read(openWebUiWaitingFormsProvider).keys).deepEquals(['chat-1']);
      check(c.read(awaitingApprovalChatIdsProvider)).contains('chat-1');

      time.elapse(const Duration(seconds: 1));
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(c.read(awaitingApprovalChatIdsProvider))
          .not((it) => it.contains('chat-1'));
    });
  });

  group('one live prompt at a time', () {
    /// A socket service, connected and signed in, whose answers to the
    /// joins it sends Open WebUI takes as they come.
    ({SocketService service, void Function(Object? reply) answerLast}) signedIn(
      FakeAsync time,
    ) {
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      socket.service.connect();
      time.flushMicrotasks();
      final io = socket.sockets.single..emitReserved('connect');
      void answerLast(Object? reply) => io.onack(<String, dynamic>{
        'id': io.acks.keys.last,
        'data': <Object?>[reply],
      });
      answerLast(<String, dynamic>{'id': 'user-ada', 'name': 'Ada'});
      return (service: socket.service, answerLast: answerLast);
    }

    /// Open WebUI sends [chatId]'s waiting form [interaction] again; no
    /// answer's stream follows that chat.
    List<Object?> resend(
      SocketService socket,
      String chatId,
      String interaction,
    ) {
      final replies = <Object?>[];
      socket.debugHandleChatEvent(<String, dynamic>{
        'chat_id': chatId,
        'message_id': 'answer-$chatId',
        'data': <String, dynamic>{
          'type': 'request:elicitation',
          'data': _form(interaction),
        },
      }, replies.add);
      return replies;
    }

    test('a form sent again for a chat while another chat\'s prompt is '
        'live waits behind it, unanswered and marked, and is offered once '
        'that prompt ends, the nearest deadline first', () {
      fakeAsync((time) {
        final soon = DateTime.fromMillisecondsSinceEpoch(
          clock.now().add(const Duration(seconds: 80)).millisecondsSinceEpoch,
        );
        final later = soon.add(const Duration(seconds: 30));
        prefs.setString(
          PreferenceKeys.openWebUiWaitingForms,
          jsonEncode({
            'chat-a': later.millisecondsSinceEpoch,
            'chat-c': soon.millisecondsSinceEpoch,
          }),
        );
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        c.read(openWebUiWaitingFormsProvider);
        // Both chats joined, and Open WebUI takes them.
        socket.answerLast(true);
        socket.answerLast(true);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        final overB = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'confirmation',
          data: const {'title': 'Empty the bin?'},
          acknowledge: overB.add,
          socket: socket.service,
        );

        final overA = resend(socket.service, 'chat-a', 'i-a');
        final overC = resend(socket.service, 'chat-c', 'i-c');
        time.elapse(const Duration(seconds: 10));
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');
        check(overB).isEmpty();
        check(overA).isEmpty();
        check(overC).isEmpty();
        check(c.read(awaitingApprovalChatIdsProvider))
          ..contains('chat-a')
          ..contains('chat-c');

        notifier.decide(
          c.read(openWebUiLivePromptProvider)!.prompt.identity,
          true,
        );
        time.flushMicrotasks();
        check(overB).deepEquals([true]);
        final first = c.read(openWebUiLivePromptProvider)!;
        check(first.conversationId).equals('chat-c');
        check(first.expiresAt).equals(soon);

        notifier.respondElicitation(first.prompt.identity, const {
          'action': 'decline',
        });
        time.flushMicrotasks();
        check(overC).deepEquals([
          {'action': 'decline'},
        ]);
        final second = c.read(openWebUiLivePromptProvider)!;
        check(second.conversationId).equals('chat-a');
        check(second.expiresAt).equals(later);
        check(overA).isEmpty();
      });
    });

    test('a prompt for another chat while a kept form is live takes the '
        'slot without cancelling the form, which comes back once it ends; '
        'a form the server ends meanwhile is let go unanswered', () {
      fakeAsync((time) {
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        void Function() promptIn(String chatId, List<Object?> answers) {
          notifier.handleSocketRequest(
            conversationId: chatId,
            type: 'confirmation',
            data: const {'title': 'Empty the bin?'},
            acknowledge: answers.add,
            socket: socket.service,
          );
          return () => notifier.decide(
            c.read(openWebUiLivePromptProvider)!.prompt.identity,
            true,
          );
        }

        final overA = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: overA.add,
          socket: socket.service,
        );
        socket.answerLast(true);
        final arrived = c.read(openWebUiLivePromptProvider)!;

        final overB = <Object?>[];
        final answerB = promptIn('chat-b', overB);
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');
        check(overA).isEmpty();
        check(c.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-a']);

        answerB();
        time.flushMicrotasks();
        final back = c.read(openWebUiLivePromptProvider)!;
        check(back.conversationId).equals('chat-a');
        check(back.expiresAt).equals(arrived.expiresAt);
        notifier.respondElicitation(back.prompt.identity, const {
          'action': 'cancel',
        });
        check(overA).deepEquals([
          {'action': 'cancel'},
        ]);

        // Again, and this time Open WebUI stops waiting while it waits.
        final overA2 = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a2'),
          acknowledge: overA2.add,
          socket: socket.service,
        );
        final answerB2 = promptIn('chat-b', <Object?>[]);
        socket.service.debugHandleChatEvent(<String, dynamic>{
          'chat_id': 'chat-a',
          'message_id': 'answer-a',
          'data': <String, dynamic>{
            'type': 'request:interaction:done',
            'data': <String, dynamic>{'interaction_id': 'i-a2'},
          },
        });
        time.flushMicrotasks();
        check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
        answerB2();
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)).isNull();
        check(overA2).isEmpty();
      });
    });

    test('a form waiting without an id of Open WebUI\'s ends with its '
        'connection, as a held one does, and is never offered after it', () {
      fakeAsync((time) {
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        final overA = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('unused')..remove('interaction_id'),
          acknowledge: overA.add,
          socket: socket.service,
        );
        socket.answerLast(true);
        // Another chat's prompt takes the live place: A waits behind it.
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'confirmation',
          data: const {'title': 'Empty the bin?'},
          acknowledge: (_) {},
          socket: socket.service,
        );
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');

        // The connection goes, and B's prompt with it.
        socket.service.dispose();
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)).isNull();
        check(overA).isEmpty();
        // Still kept: Open WebUI may send it again over the next one.
        check(c.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-a']);
      });
    });

    test('a kept form sent again through its own chat\'s answer, while '
        'another chat\'s prompt is live, waits behind it as one sent any '
        'other way does; a form no chat keeps is cancelled as before', () {
      fakeAsync((time) {
        final first = signedIn(time);
        final second = signedIn(time);
        final c = container(socket: first.service);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        notifier.handleSocketRequest(
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: (_) {},
          socket: first.service,
        );
        first.answerLast(true);
        final deadline = c.read(openWebUiLivePromptProvider)!.expiresAt;
        // A's connection goes: A waits to be sent again.
        first.service.dispose();
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)?.reconnecting).equals(true);
        final overB = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'confirmation',
          data: const {'title': 'Empty the bin?'},
          acknowledge: overB.add,
          socket: second.service,
        );

        // Open WebUI sends A again through A's own answer, which is not the
        // chat open.
        final overA = <Object?>[];
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.gone,
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: overA.add,
          socket: second.service,
        );
        final overC = <Object?>[];
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.gone,
          conversationId: 'chat-c',
          type: 'request:elicitation',
          data: _form('i-c'),
          acknowledge: overC.add,
          socket: second.service,
        );
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');
        check(overB).isEmpty();
        check(overA).isEmpty();
        check(overC).deepEquals([
          {'action': 'cancel'},
        ]);

        notifier.decide(
          c.read(openWebUiLivePromptProvider)!.prompt.identity,
          true,
        );
        time.flushMicrotasks();
        final back = c.read(openWebUiLivePromptProvider)!;
        check(back.conversationId).equals('chat-a');
        check(back.reconnecting).isFalse();
        check(back.expiresAt).equals(deadline);
        notifier.respondElicitation(back.prompt.identity, const {
          'action': 'decline',
        });
        check(overA).deepEquals([
          {'action': 'decline'},
        ]);
      });
    });

    test('a form whose deadline passed while it waited is answered as an '
        'expired one is and forgotten when the place frees, and the next '
        'is offered', () {
      fakeAsync((time) {
        final soon = DateTime.fromMillisecondsSinceEpoch(
          clock.now().add(const Duration(seconds: 20)).millisecondsSinceEpoch,
        );
        final later = soon.add(const Duration(seconds: 80));
        prefs.setString(
          PreferenceKeys.openWebUiWaitingForms,
          jsonEncode({
            'chat-a': later.millisecondsSinceEpoch,
            'chat-c': soon.millisecondsSinceEpoch,
          }),
        );
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        c.read(openWebUiWaitingFormsProvider);
        socket.answerLast(true);
        socket.answerLast(true);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'confirmation',
          data: const {'title': 'Empty the bin?'},
          acknowledge: (_) {},
          socket: socket.service,
        );
        final overA = resend(socket.service, 'chat-a', 'i-a');
        final overC = resend(socket.service, 'chat-c', 'i-c');

        // The clock passes C's deadline before any timer runs (timers
        // dispatched late), and B is answered.
        time.elapseBlocking(const Duration(seconds: 25));
        notifier.decide(
          c.read(openWebUiLivePromptProvider)!.prompt.identity,
          true,
        );
        time.flushMicrotasks();
        check(overC).deepEquals([
          {'action': 'cancel'},
        ]);
        check(c.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-a']);
        final offered = c.read(openWebUiLivePromptProvider)!;
        check(offered.conversationId).equals('chat-a');
        check(offered.expiresAt).equals(later);
        check(overA).isEmpty();
      });
    });

    test('a kept chat\'s form sent again through the open chat\'s own '
        'answer takes the live place, and another chat\'s kept form waits '
        'behind it', () {
      fakeAsync((time) {
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        // A form waited in A when the person left it; B's form is live.
        final overA1 = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: overA1.add,
          socket: socket.service,
        );
        socket.answerLast(true);
        final overB = <Object?>[];
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'request:elicitation',
          data: _form('i-b'),
          acknowledge: overB.add,
          socket: socket.service,
        );
        socket.answerLast(true);
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');

        // The person opens A, and its answer brings A's form again.
        final overA = <Object?>[];
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.open,
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: overA.add,
          socket: socket.service,
        );
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-a');
        check(overB).isEmpty();

        notifier.respondElicitation(
          c.read(openWebUiLivePromptProvider)!.prompt.identity,
          const {'action': 'decline'},
        );
        time.flushMicrotasks();
        check(overA).deepEquals([
          {'action': 'decline'},
        ]);
        check(c.read(openWebUiLivePromptProvider)?.conversationId)
            .equals('chat-b');
        check(overB).isEmpty();
      });
    });

    test('a form waiting behind another chat\'s prompt that came with no '
        'socket of its own ends with the app\'s, and is never offered after '
        'it', () {
      fakeAsync((time) {
        prefs.setString(
          PreferenceKeys.openWebUiWaitingForms,
          jsonEncode({
            'chat-a': clock
                .now()
                .add(const Duration(seconds: 90))
                .millisecondsSinceEpoch,
          }),
        );
        final socket = signedIn(time);
        final c = container(socket: socket.service);
        c.read(openWebUiWaitingFormsProvider);
        socket.answerLast(true);
        final notifier = c.read(openWebUiLivePromptProvider.notifier);
        notifier.handleSocketRequest(
          conversationId: 'chat-b',
          type: 'confirmation',
          data: const {'title': 'Empty the bin?'},
          acknowledge: (_) {},
          socket: socket.service,
        );
        final overA = <Object?>[];
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.gone,
          conversationId: 'chat-a',
          type: 'request:elicitation',
          data: _form('i-a'),
          acknowledge: overA.add,
        );

        // The app's connection goes, and B's prompt with it.
        socket.service.dispose();
        time.flushMicrotasks();
        check(c.read(openWebUiLivePromptProvider)).isNull();
        check(overA).isEmpty();
        check(c.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-a']);
      });
    });

    test('a waiting form is let go at its deadline even when the device '
        'clock moved back before its timer ran', () {
      fakeAsync((time) {
        final fake = clock;
        var back = Duration.zero;
        withClock(Clock(() => fake.now().subtract(back)), () {
          final deadline = DateTime.fromMillisecondsSinceEpoch(
            clock.now().add(const Duration(seconds: 30)).millisecondsSinceEpoch,
          );
          prefs.setString(
            PreferenceKeys.openWebUiWaitingForms,
            jsonEncode({'chat-a': deadline.millisecondsSinceEpoch}),
          );
          final socket = signedIn(time);
          final c = container(socket: socket.service);
          c.read(openWebUiWaitingFormsProvider);
          socket.answerLast(true);
          c
              .read(openWebUiLivePromptProvider.notifier)
              .handleSocketRequest(
                conversationId: 'chat-b',
                type: 'confirmation',
                data: const {'title': 'Empty the bin?'},
                acknowledge: (_) {},
                socket: socket.service,
              );
          final overA = resend(socket.service, 'chat-a', 'i-a');

          time.elapse(const Duration(seconds: 25));
          // The device clock is set back 20 s: the record's timer fires at
          // its time, when the clock still reads 10 s before the deadline.
          back = const Duration(seconds: 20);
          time.elapse(const Duration(seconds: 6));
          check(c.read(openWebUiWaitingFormsProvider).keys)
              .deepEquals(['chat-a']);
          time.elapse(const Duration(seconds: 20));
          check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
          check(c.read(awaitingApprovalChatIdsProvider))
              .not((it) => it.contains('chat-a'));
          check(overA).deepEquals([
            {'action': 'cancel'},
          ]);
        });
      });
    });
  });

  test('a kept form sent again after its deadline, before its record is '
      'let go, is answered as expired and never given a new deadline', () {
    fakeAsync((time) {
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        clock.now().add(const Duration(seconds: 30)).millisecondsSinceEpoch,
      );
      prefs.setString(
        PreferenceKeys.openWebUiWaitingForms,
        jsonEncode({'chat-a': deadline.millisecondsSinceEpoch}),
      );
      final c = container();
      c.read(openWebUiWaitingFormsProvider);
      // One tick past the deadline, the record's own timer not run yet.
      time.elapseBlocking(const Duration(seconds: 30, milliseconds: 1));

      final overA = <Object?>[];
      c
          .read(openWebUiLivePromptProvider.notifier)
          .takeFromStream(
            chat: OpenWebUiStreamChat.open,
            conversationId: 'chat-a',
            type: 'request:elicitation',
            data: _form('i-a'),
            acknowledge: overA.add,
          );
      check(overA).deepEquals([
        {'action': 'cancel'},
      ]);
      check(c.read(openWebUiLivePromptProvider)).isNull();
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(prefs.getString(PreferenceKeys.openWebUiWaitingForms)).isNull();
    });
  });

  test('a paused form sent again with its own id after its deadline, before '
      'its timers run, is ended as expired, never made answerable', () {
    fakeAsync((time) {
      final first = _socketService();
      final c = container();
      final notifier = c.read(openWebUiLivePromptProvider.notifier);
      final overA = <Object?>[];
      notifier.handleSocketRequest(
        conversationId: 'chat-a',
        type: 'request:elicitation',
        data: _form('i-a'),
        acknowledge: overA.add,
        socket: first.service,
      );
      first.service.dispose();
      time.flushMicrotasks();
      check(c.read(openWebUiLivePromptProvider)?.reconnecting).equals(true);

      // One tick past its deadline, no timer run yet.
      time.elapseBlocking(const Duration(minutes: 2, milliseconds: 1));
      final overResent = <Object?>[];
      notifier.takeFromStream(
        chat: OpenWebUiStreamChat.open,
        conversationId: 'chat-a',
        type: 'request:elicitation',
        data: _form('i-a'),
        acknowledge: overResent.add,
      );
      check(overResent).deepEquals([
        {'action': 'cancel'},
      ]);
      check(c.read(openWebUiLivePromptProvider)).isNull();
      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(overA).isEmpty();
    });
  });

  for (final (change, after) in [
    ('another account signs in', 'user-ben'),
    ('the account signs out', null),
  ]) {
    for (final otherwiseDue in [false, true]) {
      test('$change${otherwiseDue ? ', the socket due anyway' : ''}: a form '
          'behind another is cancelled while its connection is there', () async {
        final person = NotifierProvider<_Person, String?>(_Person.new);
        final transport = NotifierProvider<_Servers, int>(_Servers.new);
        final sockets = <_Socket>[];
        final c = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWith(
              (ref) => ref.watch(person) != null,
            ),
            authTokenProvider3.overrideWith(
              (ref) => switch (ref.watch(person)) {
                final id? => 'token-$id',
                null => null,
              },
            ),
            currentUserProvider2.overrideWith(
              (ref) => switch (ref.watch(person)) {
                final id? => User(
                  id: id,
                  username: id,
                  email: '$id@example.test',
                  role: 'user',
                ),
                null => null,
              },
            ),
            activeServerProvider.overrideWith((ref) async => _Socket.server),
            appSettingsProvider.overrideWithValue(const AppSettings()),
            socketTransportOptionsProvider.overrideWith((ref) {
              ref.watch(transport);
              return const SocketTransportAvailability(
                allowPolling: true,
                allowWebsocketOnly: true,
              );
            }),
            connectivityStatusProvider.overrideWithValue(
              ConnectivityStatus.online,
            ),
            socketServiceFactoryProvider.overrideWithValue(({
              required serverConfig,
              required authToken,
              required websocketOnly,
              required allowWebsocketUpgrade,
              required allowPolling,
            }) {
              sockets.add(_Socket(authToken));
              return sockets.last;
            }),
          ],
        );
        addTearDown(c.dispose);
        // As the app holds them.
        c
          ..listen(socketServiceProvider, (_, _) {})
          ..listen(openWebUiWaitingFormsProvider, (_, _) {});
        await pumpEventQueue();
        final socket = sockets.single;
        final heard = <String>[];
        // The later one takes the screen, and the first waits behind it.
        for (final chat in ['behind', 'shown']) {
          c
              .read(openWebUiLivePromptProvider.notifier)
              .handleSocketRequest(
                conversationId: chat,
                type: 'request:elicitation',
                data: _form('i-$chat'),
                acknowledge: (answer) => heard.add(
                  '$chat ${(answer as Map)['action']}'
                  '${socket.closed ? ', too late' : ''}',
                ),
                socket: socket,
              );
        }
        check(c.read(openWebUiWaitingFormsProvider)).length.equals(2);

        if (otherwiseDue) c.read(transport.notifier).readAgain();
        c.read(person.notifier).become(after);
        await pumpEventQueue();

        check(socket.closed).isTrue();
        // The one on screen goes with its connection.
        check(heard).deepEquals(['behind cancel']);
        check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
        check(c.read(openWebUiLivePromptProvider)).isNull();
      });
    }
  }

  test('another account lets every waiting form go', () {
    fakeAsync((time) {
      final c = container();
      c
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'chat-1',
            type: 'request:elicitation',
            data: _form('i-1'),
            acknowledge: (_) {},
          );
      check(c.read(openWebUiWaitingFormsProvider)).isNotEmpty();

      c.read(_accountProvider.notifier).signInAs(null);
      time.flushMicrotasks();

      check(c.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(c.read(openWebUiLivePromptProvider)).isNull();
    });
  });
}

final class _Dialogs extends NullUiRequestPort {
  final asked = <String>[];

  @override
  Future<String?> promptForText({
    required String title,
    String message = '',
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const [],
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
    Future<void>? until,
  }) async {
    asked.add('$title $chatId');
    return 'North';
  }
}
