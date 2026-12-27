import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show uiRequestPortProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A host whose text question is answered at once, or [stays].
final class _Dialogs extends NullUiRequestPort {
  final asked = <String?>[];
  bool stays = false;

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
    asked.add(chatId);
    if (stays) await until;
    return 'North';
  }
}

SocketService _connect(String token) => SocketService(
  serverConfig: const ServerConfig(
    id: 'server-1',
    name: 'Harbour',
    url: 'https://owui.example',
  ),
  authToken: token,
  allowWebsocketUpgrade: false,
);

class _Connection extends Notifier<SocketService> {
  @override
  SocketService build() => _connect('token-ada');

  void change() {
    state.dispose();
    state = _connect('token-ben');
  }
}

final _connection = NotifierProvider<_Connection, SocketService>(
  _Connection.new,
);

/// What Open WebUI asks in a chat the person left before it asked: sent, left,
/// asked, opened, answered.
void main() {
  late AppDatabase database;
  late ApiService api;
  setUpAll(() {
    database = AppDatabase(NativeDatabase.memory());
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'https://owui.example',
      ),
      workerManager: WorkerManager(),
    );
  });
  tearDownAll(() async {
    api.dispose();
    await database.close();
  });

  late ProviderContainer container;
  late _Dialogs dialogs;
  late List<Object?> answers;

  const questions = <String, Map<String, dynamic>>{
    'confirmation': {'title': 'Close the lock?', 'message': 'Now'},
    'request:user_input': {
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
    'request:elicitation': {
      'mode': 'form',
      'message': 'Which berth?',
      'server_name': 'harbour',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'berth': {'type': 'string'},
        },
      },
    },
    'input': {'title': 'Which berth?'},
  };

  void opens(String chatId) {
    final left = container.read(activeConversationProvider)?.id;
    container.read(openWebUiLivePromptProvider.notifier).leftConversation(left);
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: chatId,
            title: chatId,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
  }

  /// Over the socket, with no answer's stream to take it.
  void asks(String type, {String chatId = 'chat-1'}) =>
      container.read(_connection).debugHandleChatEvent({
        'chat_id': chatId,
        'message_id': 'answer-1',
        'data': {
          'type': type,
          'data': {...questions[type]!, 'interaction_id': 'i-1'},
        },
      }, ([Object? answer]) => answers.add(answer));

  Set<String> marked() => container.read(awaitingApprovalChatIdsProvider);
  OpenWebUiLivePromptState? card() =>
      container.read(openWebUiLivePromptProvider);

  void run(void Function(FakeAsync time) body) => fakeAsync((time) {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    dialogs = _Dialogs();
    answers = [];
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWith((ref) => ref.watch(_connection)),
        uiRequestPortProvider.overrideWithValue(dialogs),
        // Whose a move of the open chat's id is.
        appDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(api),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      ],
    );
    container
      ..listen(openWebUiWaitingFormsProvider, (_, _) {})
      ..listen(awaitingApprovalChatIdsProvider, (_, _) {});
    opens('chat-1');
    opens('chat-2');
    time.flushMicrotasks();
    try {
      body(time);
    } finally {
      final socket = container.read(_connection);
      container.dispose();
      socket.dispose();
      // The database lets go of what followed it in a timer, and waits for
      // that as it closes.
      time.elapse(Duration.zero);
      PreferencesStore.debugReset();
    }
  });

  for (final type in questions.keys) {
    final text = type == 'input';
    test(
      'a $type waits, marked, and is answered once the chat is '
      'opened',
      () => run((time) {
        asks(type);
        time.elapse(const Duration(seconds: 40));
        check(answers).isEmpty();
        check(dialogs.asked).isEmpty();
        check(marked()).deepEquals({'chat-1'});

        opens('chat-1');
        time.flushMicrotasks();
        if (text) {
          check(dialogs.asked).deepEquals(['chat-1']);
          check(answers).deepEquals(['North']);
        } else {
          final held = card()!;
          check(held.conversationId).equals('chat-1');
          final notifier = container.read(openWebUiLivePromptProvider.notifier);
          final id = held.prompt.identity;
          switch (type) {
            case 'confirmation':
              notifier.decide(id, true);
            case 'request:user_input':
              notifier.answer(id, const {'berth': 'North'});
            default:
              notifier.respondElicitation(id, const {'action': 'decline'});
          }
          check(answers).length.equals(1);
          check(answers.single).not((it) => it.equals(false));
        }
        time.flushMicrotasks();
        check(marked()).isEmpty();
      }),
    );

    test(
      'a $type counts its time from when it was asked',
      () => run((time) {
        asks(type);
        time.elapse(const Duration(seconds: 119));
        check(answers).isEmpty();
        time.elapse(const Duration(seconds: 1));
        // As Open WebUI's own page answers what is cancelled there.
        check(answers).deepEquals([
          switch (type) {
            'request:user_input' => {'status': 'cancelled', 'answers': {}},
            'request:elicitation' => {'action': 'cancel'},
            _ => false,
          },
        ]);
        time.flushMicrotasks();
        check(marked()).isEmpty();
        opens('chat-1');
        time.flushMicrotasks();
        check(card()).isNull();
        check(dialogs.asked).isEmpty();
      }),
    );

    // Another account's forms: openwebui_waiting_forms_test.dart.
    if (type == 'request:elicitation') continue;
    test(
      'a $type goes with its account, and none of it is answered or shown '
      'for the new one',
      () => run((time) {
        asks(type);
        time.flushMicrotasks();
        container.read(_connection.notifier).change();
        time.elapse(const Duration(milliseconds: 1));
        check(marked()).isEmpty();
        opens('chat-1');
        time.flushMicrotasks();
        check(card()).isNull();
        check(dialogs.asked).isEmpty();
        check(answers).isEmpty();
      }),
    );
  }

  test(
    'one a stream took is told apart by what became of its chat',
    () => run((time) {
      void takes(OpenWebUiStreamChat chat) => container
          .read(openWebUiLivePromptProvider.notifier)
          .takeFromStream(
            chat: chat,
            conversationId: 'chat-1',
            type: 'confirmation',
            data: questions['confirmation']!,
            acknowledge: answers.add,
            socket: container.read(_connection),
          );
      takes(OpenWebUiStreamChat.gone);
      time.flushMicrotasks();
      check(answers).deepEquals([false]);
      check(marked()).isEmpty();
      takes(OpenWebUiStreamChat.left);
      time.flushMicrotasks();
      check(answers).deepEquals([false]);
      check(marked()).deepEquals({'chat-1'});
      // The chat that is open keeps its place.
      check(card()).isNull();
    }),
  );

  test(
    'a text question waits though its chat holds the one place, and both are '
    'there once it is opened',
    () => run((time) {
      opens('chat-1');
      time.flushMicrotasks();
      container
          .read(openWebUiLivePromptProvider.notifier)
          .takeFromStream(
            chat: OpenWebUiStreamChat.open,
            conversationId: 'chat-1',
            type: 'confirmation',
            data: {...questions['confirmation']!, 'interaction_id': 'i-0'},
            acknowledge: answers.add,
            socket: container.read(_connection),
          );
      opens('chat-2');
      time.flushMicrotasks();
      asks('input');
      time.flushMicrotasks();
      check(dialogs.asked).isEmpty();
      check(answers).isEmpty();
      check(marked()).deepEquals({'chat-1'});

      opens('chat-1');
      time.flushMicrotasks();
      check(dialogs.asked).deepEquals(['chat-1']);
      check(answers).deepEquals(['North']);
      check(card()?.conversationId).equals('chat-1');
    }),
  );

  test(
    'a text question asked late has only the rest of its time',
    () => run((time) {
      dialogs.stays = true;
      asks('input');
      time.elapse(const Duration(seconds: 119));
      opens('chat-1');
      time.flushMicrotasks();
      check(dialogs.asked).deepEquals(['chat-1']);
      check(answers).isEmpty();
      time.elapse(const Duration(seconds: 1));
      check(answers).deepEquals([false]);
    }),
  );

  test(
    'a form kept past its time, its record not let go yet, gets no new time '
    'when it is sent again',
    () => run((time) {
      final forms = container.read(openWebUiWaitingFormsProvider.notifier)
        ..remember('chat-1', clock.now().add(const Duration(minutes: 1)));
      time.elapseBlocking(const Duration(minutes: 1, milliseconds: 1));
      check(forms.expired('chat-1')).isTrue();
      asks('request:elicitation');
      check(answers).deepEquals([
        {'action': 'cancel'},
      ]);
      time.flushMicrotasks();
      check(container.read(openWebUiWaitingFormsProvider)).isEmpty();
      check(card()).isNull();
    }),
  );

  group('the chat that is open has the one place', () {
    /// Asked in the chat that is open, by its answer's stream.
    void asksHere(String chatId, String type) => container
        .read(openWebUiLivePromptProvider.notifier)
        .takeFromStream(
          chat: OpenWebUiStreamChat.open,
          conversationId: chatId,
          type: type,
          data: {...questions[type]!, 'interaction_id': 'i-$chatId'},
          acknowledge: answers.add,
          socket: container.read(_connection),
        );

    test(
      'for a form kept there that Open WebUI sends again after another chat '
      'asked',
      () => run((time) {
        container
            .read(openWebUiWaitingFormsProvider.notifier)
            .remember('chat-1', clock.now().add(const Duration(minutes: 1)));
        asksHere('chat-2', 'confirmation');
        opens('chat-1');
        time.flushMicrotasks();
        asks('request:elicitation');
        time.flushMicrotasks();
        check(card()?.conversationId).equals('chat-1');
        check(answers).isEmpty();
        check(marked()).deepEquals({'chat-1', 'chat-2'});
        opens('chat-2');
        time.flushMicrotasks();
        check(card()?.conversationId).equals('chat-2');
      }),
    );

    test(
      'over a form of a temporary chat, which ends as that is left',
      () => run((time) {
        asks('confirmation');
        opens('local:1');
        asksHere('local:1', 'request:elicitation');
        time.flushMicrotasks();
        check(card()?.conversationId).equals('local:1');
        opens('chat-1');
        time.flushMicrotasks();
        check(card()?.conversationId).equals('chat-1');
        check(answers).deepEquals([
          {'action': 'cancel'},
        ]);
      }),
    );

    test(
      'also for its text question, once it has another id, which goes as the '
      'chat is left',
      () => run((time) {
        dialogs.stays = true;
        opens('local:5');
        time.flushMicrotasks();
        asksHere('local:5', 'input');
        time.flushMicrotasks();
        container
            .read(activeConversationInPlaceRemapProvider.notifier)
            .mark(fromId: 'local:5', toId: 'c42');
        container
            .read(activeConversationProvider.notifier)
            .set(
              container.read(activeConversationProvider)!.copyWith(id: 'c42'),
            );
        time.flushMicrotasks();
        check(answers).isEmpty();
        opens('chat-2');
        time.flushMicrotasks();
        check(answers).deepEquals([false]);
      }),
    );

    for (final atOnce in [false, true]) {
      test(
        'also once it has another id${atOnce ? ', at once' : ''}',
        () => run((time) {
          opens('local:5');
          if (!atOnce) time.flushMicrotasks();
          asksHere('local:5', 'confirmation');
          container
              .read(activeConversationInPlaceRemapProvider.notifier)
              .mark(fromId: 'local:5', toId: 'c42');
          opens('c42');
          time.flushMicrotasks();
          check(card()?.conversationId).equals('c42');
          check(answers).isEmpty();
        }),
      );
    }
  });

  test(
    'a temporary chat, once left, keeps nothing',
    () => run((time) {
      asks('confirmation', chatId: 'local:1');
      time.flushMicrotasks();
      check(marked()).isEmpty();
    }),
  );
}
