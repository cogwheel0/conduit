import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show uiRequestPortProvider;
import 'package:conduit_core/services/socket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A host whose text question stands until it is taken away, or is [skipped].
final class _Dialogs extends NullUiRequestPort {
  bool skipped = false;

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
    if (!skipped) await until;
    return null;
  }
}

const _questions = <String, Map<String, dynamic>>{
  'confirmation': {'title': 'Close the lock?'},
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
  'input': {'title': 'Which berth?'},
};

void main() {
  late ProviderContainer container;
  late SocketService socket;
  late _Dialogs dialogs;
  late List<Object?> answers;

  OpenWebUiLivePromptNotifier notifier() =>
      container.read(openWebUiLivePromptProvider.notifier);

  void opens(String chatId) {
    notifier().leftConversation(container.read(activeConversationProvider)?.id);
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

  /// Asked through the answer that runs in the open chat.
  void asksHere(String type) => notifier().takeFromStream(
    chat: OpenWebUiStreamChat.open,
    conversationId: 'chat-1',
    answerId: 'answer-1',
    type: type,
    data: {..._questions[type]!, 'interaction_id': 'i-1'},
    acknowledge: answers.add,
    socket: socket,
  );

  void event(String type, Map<String, dynamic> data) =>
      socket.debugHandleChatEvent({
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': {
          'type': type,
          'data': {...data, 'interaction_id': 'i-1'},
        },
      }, ([Object? answer]) => answers.add(answer));

  /// Asked over the socket alone, in a chat the person has left.
  void asksLeft(String type) => event(type, _questions[type]!);
  void serverEnds() => event('request:interaction:done', const {});

  Set<String> ranOut() => container.read(openWebUiRanOutQuestionsProvider);
  const here = {'answer-1'};

  void run(void Function(FakeAsync time) body) => fakeAsync((time) {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    dialogs = _Dialogs();
    answers = [];
    socket = SocketService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Harbour',
        url: 'https://owui.example',
      ),
      authToken: 'invented-token',
      allowWebsocketUpgrade: false,
    );
    container = ProviderContainer(
      overrides: [
        socketServiceProvider.overrideWithValue(socket),
        uiRequestPortProvider.overrideWithValue(dialogs),
      ],
    )..listen(openWebUiWaitingFormsProvider, (_, _) {});
    opens('chat-1');
    time.flushMicrotasks();
    try {
      body(time);
    } finally {
      container.dispose();
      socket.dispose();
      time.flushMicrotasks();
      PreferencesStore.debugReset();
    }
  });

  for (final type in _questions.keys) {
    for (final left in [false, true]) {
      final where = left ? 'left in another chat' : 'shown';
      void asks(FakeAsync time) {
        if (left) opens('chat-2');
        time.flushMicrotasks();
        (left ? asksLeft : asksHere)(type);
        time.flushMicrotasks();
      }

      test(
        'a $type $where runs out as its time is up, and is told of the '
        'answer that asked',
        () => run((time) {
          asks(time);
          time.elapse(const Duration(seconds: 119));
          check(ranOut()).isEmpty();
          time.elapse(const Duration(seconds: 1));
          // A dialog in the open chat stands until the server ends it.
          final open = type == 'input' && !left;
          if (open) serverEnds();
          time.flushMicrotasks();
          check(ranOut()).deepEquals(here);
          check(answers).length.equals(open ? 0 : 1);
        }),
      );

      // Its timer starts before ours, and it names no reason.
      for (final (seconds, late) in [(114, false), (115, true)]) {
        test(
          'a $type $where that the server ends after $seconds s '
          '${late ? 'ran out' : 'was answered elsewhere'}',
          () => run((time) {
            asks(time);
            time.elapse(Duration(seconds: seconds));
            serverEnds();
            time.flushMicrotasks();
            check(ranOut()).deepEquals(late ? here : const <String>{});
            check(answers).isEmpty();
            time.elapse(const Duration(minutes: 3));
            check(ranOut()).deepEquals(late ? here : const <String>{});
          }),
        );
      }

      test(
        'a $type $where whose connection goes has not run out',
        () => run((time) {
          asks(time);
          time.elapse(const Duration(seconds: 118));
          socket.dispose();
          time.elapse(const Duration(minutes: 3));
          check(ranOut()).isEmpty();
        }),
      );
    }
  }

  test(
    'one the person answered, refused or skipped has not run out, however '
    'late',
    () => run((time) {
      for (final settle in <void Function()>[
        () {
          asksHere('confirmation');
          time.elapse(const Duration(seconds: 118));
          notifier().decide(
            container.read(openWebUiLivePromptProvider)!.prompt.identity,
            false,
          );
        },
        () {
          asksHere('request:user_input');
          time.elapse(const Duration(seconds: 118));
          notifier().answer(
            container.read(openWebUiLivePromptProvider)!.prompt.identity,
            const {'berth': 'North'},
          );
        },
        () {
          asksHere('request:user_input');
          time.elapse(const Duration(seconds: 118));
          notifier().cancel();
        },
        () {
          dialogs.skipped = true;
          asksHere('input');
        },
      ]) {
        settle();
        time.flushMicrotasks();
        // The server says that it is done with it.
        serverEnds();
        time.elapse(const Duration(minutes: 3));
        check(ranOut()).isEmpty();
      }
      check(answers).length.equals(4);
    }),
  );

  test(
    'one another question took the place of has not run out',
    () => run((time) {
      asksHere('confirmation');
      time.elapse(const Duration(seconds: 118));
      asksHere('request:user_input');
      time.flushMicrotasks();
      check(answers).deepEquals([false]);
      check(ranOut()).isEmpty();
    }),
  );

  test(
    'a server\'s form is told of by nothing here',
    () => run((time) {
      notifier().takeFromStream(
        chat: OpenWebUiStreamChat.open,
        conversationId: 'chat-1',
        answerId: 'answer-1',
        type: 'request:elicitation',
        data: const {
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
        acknowledge: answers.add,
        socket: socket,
      );
      time.elapse(const Duration(minutes: 3));
      check(answers).length.equals(1);
      check(ranOut()).isEmpty();
    }),
  );
}
