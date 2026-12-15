import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, socketServiceProvider;
import 'package:conduit_core/services/socket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:test/test.dart';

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
