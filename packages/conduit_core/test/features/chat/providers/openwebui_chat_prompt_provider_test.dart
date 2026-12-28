import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSessionScope;
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A host whose text question stands until it is answered or taken away.
final class _Host extends NullUiRequestPort {
  String? chat;
  bool shows = false;
  final answered = Completer<String?>();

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
    chat = chatId;
    shows = true;
    // What was typed as it went comes back all the same.
    final answer = await Future.any([
      until!.then((_) => 'North'),
      answered.future,
    ]);
    shows = false;
    return answer;
  }
}

void main() {
  tearDown(() => debugOpenWebUiPromptTimeoutOverride = null);

  for (final (name, end, replies) in [
    ('the server stops waiting', 'server', <Object?>[]),
    ('its connection goes', 'connection', <Object?>[]),
    // Cancelled as Open WebUI's own page cancels it.
    ('the person leaves its chat', 'chat-1', <Object?>[false]),
    ('the page closes', 'page', <Object?>[false]),
    ('its chat is let go', 'container', <Object?>[false]),
    ('it is skipped, or its time is up', 'skip', <Object?>[false]),
    ('it is answered', 'send', <Object?>['South']),
    ('it is answered with nothing', 'empty', <Object?>['']),
    ('another chat is left, not', 'chat-2', null),
  ]) {
    for (final window in [false, true]) {
      test('a text question names its chat and goes when $name '
          '(in a window: $window)', () async {
        final socket = SocketService(
          serverConfig: const ServerConfig(
            id: 'server-1',
            name: 'Harbour',
            url: 'https://owui.example',
          ),
          authToken: 'token-1',
          allowWebsocketUpgrade: false,
        );
        addTearDown(socket.dispose);
        final host = _Host();
        final app = ProviderContainer(
          overrides: [uiRequestPortProvider.overrideWithValue(host)],
        );
        addTearDown(app.dispose);
        final scope = window
            ? ChatSessionScope.open(app, isShown: () => true)
            : null;
        final container = scope?.container ?? app;
        final responses = <Object?>[];
        final notifier = container.read(openWebUiLivePromptProvider.notifier)
          ..takeFromStream(
            chat: OpenWebUiStreamChat.open,
            conversationId: 'chat-1',
            type: 'input',
            data: {'title': 'Which berth?', 'interaction_id': 'i-1'},
            acknowledge: responses.add,
            socket: socket,
          );
        check(host.chat).equals('chat-1');
        check(host.shows).isTrue();

        switch (end) {
          case 'server':
            socket.debugHandleChatEvent({
              'chat_id': 'chat-1',
              'message_id': 'answer-1',
              'data': {
                'type': 'request:interaction:done',
                'data': {'interaction_id': 'i-1'},
              },
            });
          case 'connection':
            socket.dispose();
          case 'page':
            notifier.pageClosed();
          case 'container':
            scope == null ? app.dispose() : scope.dispose();
          case 'skip':
            host.answered.complete(null);
          case 'send':
            host.answered.complete('South');
          case 'empty':
            host.answered.complete('');
          default:
            notifier.leftConversation(end);
        }
        await pumpEventQueue();

        check(host.shows).equals(replies == null);
        check(responses).deepEquals(replies ?? []);
        if (end != 'container') scope?.dispose();
      });
    }
  }

  test('live ask-user acknowledges one exact answer', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final responses = <dynamic>[];
    final notifier = container.read(openWebUiLivePromptProvider.notifier);
    notifier.handleSocketRequest(
      conversationId: 'chat-1',
      type: 'request:user_input',
      data: _questionData(),
      acknowledge: responses.add,
    );
    final prompt = container.read(openWebUiLivePromptProvider)!.prompt;

    notifier.answer(prompt.identity, const {
      'scope': {
        'type': 'option',
        'option_index': 0,
        'label': 'This chat',
        'description': 'Use this chat only',
      },
    });
    notifier.answer(prompt.identity, const {});

    check(responses).deepEquals([
      {
        'status': 'answered',
        'answers': {
          'scope': {
            'type': 'option',
            'option_index': 0,
            'label': 'This chat',
            'description': 'Use this chat only',
          },
        },
      },
    ]);
  });

  group('an MCP server\'s request for input', () {
    Map<String, dynamic> request(String interaction) => <String, dynamic>{
      'mode': 'form',
      'message': 'Which berth?',
      'server_name': 'Harbour Desk',
      'interaction_id': interaction,
      'requestedSchema': <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'berth': <String, dynamic>{
            'type': 'string',
            'enum': <String>['north', 'south'],
          },
        },
      },
    };

    test('is answered once, in the shape the server reads', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final responses = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-1'),
        acknowledge: responses.add,
      );
      final prompt = container.read(openWebUiLivePromptProvider)!.prompt;
      check(prompt.kind).equals(OpenWebUiComposerPromptKind.elicitation);
      check(prompt.elicitation!.fields.single.name).equals('berth');

      notifier.respondElicitation(prompt.identity, const {
        'action': 'accept',
        'content': {'berth': 'south'},
      });
      notifier.respondElicitation(prompt.identity, const {'action': 'decline'});
      notifier.cancel();

      check(responses).deepEquals([
        {
          'action': 'accept',
          'content': {'berth': 'south'},
        },
      ]);
      check(container.read(openWebUiLivePromptProvider)).isNull();
    });

    test('withdrawn by the server, it goes without an answer', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final responses = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-1'),
        acknowledge: responses.add,
      );
      final identity = container
          .read(openWebUiLivePromptProvider)!
          .prompt
          .identity;
      // Another request's end leaves this one.
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:interaction:done',
        data: const {'interaction_id': 'i-2'},
        acknowledge: responses.add,
      );
      check(container.read(openWebUiLivePromptProvider)).isNotNull();
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:interaction:done',
        data: const {'interaction_id': 'i-1'},
        acknowledge: responses.add,
      );
      notifier.respondElicitation(identity, const {'action': 'decline'});

      check(container.read(openWebUiLivePromptProvider)).isNull();
      check(responses).isEmpty();
    });

    test('waits when the person leaves its chat, until it is answered', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final responses = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-1'),
        acknowledge: responses.add,
      );
      final identity = container
          .read(openWebUiLivePromptProvider)!
          .prompt
          .identity;

      notifier.leftConversation('chat-1');

      check(responses).isEmpty();
      check(
        container.read(openWebUiLivePromptProvider)?.conversationId,
      ).equals('chat-1');
      notifier.respondElicitation(identity, const {'action': 'decline'});
      check(responses).deepEquals([
        {'action': 'decline'},
      ]);
    });

    test('a stream hands it over only while its chat is open, and the '
        'server\'s end of it whichever chat is open', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final refused = <dynamic>[];
      final responses = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.takeFromStream(
        chat: OpenWebUiStreamChat.gone,
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-1'),
        acknowledge: refused.add,
      );
      check(refused).deepEquals([
        {'action': 'cancel'},
      ]);
      check(container.read(openWebUiLivePromptProvider)).isNull();

      notifier.takeFromStream(
        chat: OpenWebUiStreamChat.open,
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-2'),
        acknowledge: responses.add,
      );
      notifier.leftConversation('chat-1');
      // The person is in another chat now: the stream no longer owns its
      // chat, and the server stops waiting.
      notifier.takeFromStream(
        chat: OpenWebUiStreamChat.gone,
        conversationId: 'chat-1',
        type: 'request:interaction:done',
        data: const {'interaction_id': 'i-2'},
        acknowledge: responses.add,
      );

      check(container.read(openWebUiLivePromptProvider)).isNull();
      check(responses).isEmpty();
    });

    for (final otherChatStreaming in [false, true]) {
      test('kept after its chat is left, it ends when the socket says the '
          'server stopped waiting, with no stream following that chat '
          '(${otherChatStreaming ? 'another chat streaming' : 'an idle chat open'})',
          () async {
        final socket = SocketService(
          serverConfig: const ServerConfig(
            id: 'server-1',
            name: 'Harbour',
            url: 'https://owui.example',
          ),
          authToken: 'token-1',
          allowWebsocketUpgrade: false,
        );
        addTearDown(socket.dispose);
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final responses = <dynamic>[];
        final notifier = container.read(openWebUiLivePromptProvider.notifier);
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.open,
          conversationId: 'chat-1',
          type: 'request:elicitation',
          data: request('i-1'),
          acknowledge: responses.add,
          socket: socket,
        );
        // The person opens another chat: the stream that brought the form
        // stops following chat-1. One following chat-2 drops what names
        // chat-1, as an answer's stream does.
        notifier.leftConversation('chat-1');
        final otherChat = <String?>[];
        if (otherChatStreaming) {
          socket.addChatEventHandler(
            conversationId: 'chat-2',
            requireFocus: false,
            handler: (event, _) => otherChat.add(event['chat_id'] as String?),
          );
        }
        void ended(String interaction) => socket.debugHandleChatEvent({
          'chat_id': 'chat-1',
          'message_id': 'answer-1',
          'data': {
            'type': 'request:interaction:done',
            'data': {'interaction_id': interaction},
          },
        });
        ended('i-2');
        await Future<void>.value();
        check(container.read(openWebUiLivePromptProvider)).isNotNull();

        ended('i-1');
        await Future<void>.value();

        check(container.read(openWebUiLivePromptProvider)).isNull();
        check(responses).isEmpty();
        check(otherChat).isEmpty();
      });
    }

    // A sign-out, another account, a renewed token or another route to the
    // server replaces the socket: whatever waits on it ends, unless it is a
    // form that joins its chat (a saved chat of the app's own), which waits
    // for Open WebUI to send it again over the next connection.
    for (final (label, type, chat, data, leaves, rejoins, waits)
        in <(String, String, String, Map<String, dynamic>, bool, bool, bool)>[
          (
            'a form kept after its saved chat is left waits to be sent again',
            'request:elicitation',
            'chat-1',
            request('i-1'),
            true,
            true,
            true,
          ),
          (
            'a form in a temporary chat ends',
            'request:elicitation',
            'local:chat-1',
            request('i-1'),
            false,
            true,
            false,
          ),
          (
            // A chat scope (a window's chat on the Mac).
            'a form in a window\'s chat waits too',
            'request:elicitation',
            'chat-1',
            request('i-1'),
            false,
            false,
            true,
          ),
          (
            'a question in the chat still open ends',
            'request:user_input',
            'chat-1',
            {..._questionData(), 'interaction_id': 'i-1'},
            false,
            true,
            false,
          ),
          (
            // As an Open WebUI older than its interaction ids sends it.
            'a legacy confirmation with no id ends',
            'confirmation',
            'chat-1',
            {'title': 'Continue?', 'message': 'Run the tool?'},
            false,
            true,
            false,
          ),
        ]) {
      test('when its socket is replaced, $label, with no answer sent over the '
          'old one', () async {
        final socket = SocketService(
          serverConfig: const ServerConfig(
            id: 'server-1',
            name: 'Harbour',
            url: 'https://owui.example',
          ),
          authToken: 'token-1',
          allowWebsocketUpgrade: false,
        );
        // As `SocketServiceManager.build` replaces it: inside a provider's
        // build.
        final replacing = Provider<int>((ref) {
          socket.dispose();
          return 0;
        });
        final container = ProviderContainer(
          overrides: [
            if (!rejoins) openWebUiFormsRejoinProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        final responses = <dynamic>[];
        final notifier = container.read(openWebUiLivePromptProvider.notifier);
        notifier.takeFromStream(
          chat: OpenWebUiStreamChat.open,
          conversationId: chat,
          type: type,
          data: data,
          acknowledge: responses.add,
          socket: socket,
        );
        if (leaves) notifier.leftConversation(chat);

        container.read(replacing);
        await Future<void>.value();

        final held = container.read(openWebUiLivePromptProvider);
        if (waits) {
          check(held)
              .isNotNull()
              .has((s) => s.reconnecting, 'reconnecting')
              .isTrue();
        } else {
          check(held).isNull();
        }
        check(responses).isEmpty();
      });
    }

    test('kept after its chat is left, it ends at the server\'s deadline, '
        'fixed when it arrived, though nothing says so', () {
      fakeAsync((time) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final responses = <dynamic>[];
        final notifier = container.read(openWebUiLivePromptProvider.notifier);
        final arrived = clock.now();
        notifier.handleSocketRequest(
          conversationId: 'chat-1',
          type: 'request:elicitation',
          data: request('i-1'),
          acknowledge: responses.add,
        );
        check(
          container.read(openWebUiLivePromptProvider)!.expiresAt,
        ).equals(arrived.add(const Duration(seconds: 120)));
        notifier.leftConversation('chat-1');

        time.elapse(const Duration(seconds: 119));
        check(container.read(openWebUiLivePromptProvider)).isNotNull();
        time.elapse(const Duration(seconds: 1));

        check(container.read(openWebUiLivePromptProvider)).isNull();
        check(responses).deepEquals([
          {'action': 'cancel'},
        ]);
      });
    });

    test('the chat page closing leaves a question and a form waiting', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final responses = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:elicitation',
        data: request('i-1'),
        acknowledge: responses.add,
      );
      notifier.pageClosed();
      check(responses).isEmpty();
      check(container.read(openWebUiLivePromptProvider)).isNotNull();

      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:user_input',
        data: _questionData(),
        acknowledge: responses.add,
      );
      responses.clear();
      notifier.pageClosed();
      check(responses).isEmpty();
      check(container.read(openWebUiLivePromptProvider)).isNotNull();
    });

    test('the app closing cancels one in a temporary chat, and leaves one that '
        'can be sent again', () async {
      for (final (chat, answers) in [
        ('local:chat-1', [
          {'action': 'cancel'},
        ]),
        ('chat-1', <Object?>[]),
      ]) {
        final container = ProviderContainer();
        final responses = <dynamic>[];
        container
            .read(openWebUiLivePromptProvider.notifier)
            .handleSocketRequest(
              conversationId: chat,
              type: 'request:elicitation',
              data: request('i-1'),
              acknowledge: responses.add,
            );
        container.dispose();
        await pumpEventQueue();
        check(because: chat, responses).deepEquals(answers);
      }
    });
  });

  test('a second question of the same chat takes the place of the first, which '
      'is cancelled', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final first = <dynamic>[];
    final second = <dynamic>[];
    final notifier = container.read(openWebUiLivePromptProvider.notifier);
    for (final responses in [first, second]) {
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:user_input',
        data: _questionData(),
        acknowledge: responses.add,
      );
    }
    check(first).deepEquals([
      {'status': 'cancelled', 'answers': {}},
    ]);
    check(second).isEmpty();
  });

  group('a question in a chat the person left', () {
    late ProviderContainer container;
    late OpenWebUiLivePromptNotifier notifier;
    late SocketService socket;
    late Map<String, List<Object?>> answers;

    void opens(String chatId) {
      notifier.leftConversation(container.read(activeConversationProvider)?.id);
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

    void asks(String chatId) => notifier.takeFromStream(
      chat: OpenWebUiStreamChat.open,
      conversationId: chatId,
      type: 'confirmation',
      data: {'title': 'Ask $chatId?', 'interaction_id': 'i-$chatId'},
      acknowledge: (answers[chatId] = []).add,
      socket: socket,
    );

    String? shown() => container.read(openWebUiLivePromptProvider)?.prompt.title;
    Set<String> marked() => container.read(awaitingApprovalChatIdsProvider);

    /// One question left in chat-1, another asked in chat-2 since.
    void both() {
      opens('chat-1');
      asks('chat-1');
      opens('chat-2');
      asks('chat-2');
    }

    void run(void Function(FakeAsync async) body) => fakeAsync((async) {
      socket = SocketService(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Harbour',
          url: 'https://owui.example',
        ),
        authToken: 'token-1',
        allowWebsocketUpgrade: false,
      );
      container = ProviderContainer();
      notifier = container.read(openWebUiLivePromptProvider.notifier);
      answers = {};
      body(async);
      container.dispose();
      socket.dispose();
      async.flushMicrotasks();
    });

    test('waits, marked, and is answered when they come back', () => run((async) {
      opens('chat-1');
      asks('chat-1');
      opens('chat-2');
      async.elapse(const Duration(seconds: 30));
      check(answers['chat-1']!).isEmpty();
      check(marked()).deepEquals({'chat-1'});
      opens('chat-1');
      async.flushMicrotasks();
      final held = container.read(openWebUiLivePromptProvider)!;
      check(held.conversationId).equals('chat-1');
      notifier.decide(held.prompt.identity, true);
      async.flushMicrotasks();
      check(answers['chat-1']!).deepEquals([true]);
      check(marked()).isEmpty();
    }));

    test('stands aside for the next chat\'s, and each is shown in its own '
        'chat', () => run((async) {
      both();
      async.flushMicrotasks();
      check(shown()).equals('Ask chat-2?');
      check(marked()).deepEquals({'chat-1', 'chat-2'});
      for (final chat in ['chat-1', 'chat-2', 'chat-1']) {
        opens(chat);
        async.flushMicrotasks();
        check(shown()).equals('Ask $chat?');
      }
      check(marked()).deepEquals({'chat-1', 'chat-2'});
      check(answers.values.expand((a) => a)).isEmpty();
    }));

    test('is answered No once its own time is over', () => run((async) {
      opens('chat-1');
      asks('chat-1');
      async.elapse(const Duration(seconds: 90));
      opens('chat-2');
      asks('chat-2');
      async.elapse(const Duration(seconds: 29));
      check(answers['chat-1']!).isEmpty();
      async.elapse(const Duration(seconds: 1));
      check(answers['chat-1']!).deepEquals([false]);
      check(marked()).deepEquals({'chat-2'});
      check(answers['chat-2']!).isEmpty();
    }));

    test('goes without an answer when the server stops waiting, or the '
        'connection goes', () => run((async) {
      both();
      socket.debugHandleChatEvent({
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': {
          'type': 'request:interaction:done',
          'data': {'interaction_id': 'i-chat-1'},
        },
      });
      async.flushMicrotasks();
      check(marked()).deepEquals({'chat-2'});
      check(shown()).equals('Ask chat-2?');
      opens('chat-3');
      asks('chat-3');
      socket.dispose();
      async.flushMicrotasks();
      check(marked()).isEmpty();
      check(answers.values.expand((a) => a)).isEmpty();
    }));
  });

  test(
    'invalid requests fail immediately and timeout cancels valid input',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final invalid = <dynamic>[];
      final timedOut = <dynamic>[];
      final notifier = container.read(openWebUiLivePromptProvider.notifier);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:user_input',
        data: const {'questions': []},
        acknowledge: invalid.add,
      );
      check(invalid).deepEquals([
        {'error': 'Invalid user input request.'},
      ]);

      debugOpenWebUiPromptTimeoutOverride = const Duration(milliseconds: 5);
      notifier.handleSocketRequest(
        conversationId: 'chat-1',
        type: 'request:user_input',
        data: _questionData(),
        acknowledge: timedOut.add,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      check(timedOut).deepEquals([
        {'status': 'cancelled', 'answers': {}},
      ]);
    },
  );

  test('legacy confirmation acknowledges a boolean', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final responses = <dynamic>[];
    final notifier = container.read(openWebUiLivePromptProvider.notifier);
    notifier.handleSocketRequest(
      conversationId: 'chat-1',
      type: 'confirmation',
      data: const {'title': 'Continue?', 'message': 'Run the tool?'},
      acknowledge: responses.add,
    );
    final prompt = container.read(openWebUiLivePromptProvider)!.prompt;
    notifier.decide(prompt.identity, true);
    check(responses).deepEquals([true]);
  });

  test('a tool call awaiting approval shows the tool and its arguments', () {
    // Open WebUI 0.12 asks to approve a tool call in a chat that is not
    // saved with only the call itself, no title or message.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final responses = <dynamic>[];
    final notifier = container.read(openWebUiLivePromptProvider.notifier);
    notifier.handleSocketRequest(
      conversationId: 'local:chat-1',
      type: 'confirmation',
      data: const {
        'tool_call': {
          'id': 'call-1',
          'name': 'web_search',
          'arguments': {'query': 'weather'},
        },
        'interaction_id': 'interaction-1',
      },
      acknowledge: responses.add,
    );

    final prompt = container.read(openWebUiLivePromptProvider)!.prompt;
    check(prompt.kind).equals(OpenWebUiComposerPromptKind.confirmation);
    check(prompt.title).equals('web_search');
    check(prompt.message).equals('{\n  "query": "weather"\n}');
    notifier.decide(prompt.identity, true);
    check(responses).deepEquals([true]);
  });

  test('legacy confirmation bounds text and times out to false', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final responses = <dynamic>[];
    final notifier = container.read(openWebUiLivePromptProvider.notifier);
    debugOpenWebUiPromptTimeoutOverride = const Duration(milliseconds: 5);
    notifier.handleSocketRequest(
      conversationId: 'chat-1',
      type: 'confirmation',
      data: {
        'title': '${List.filled(119, 'T').join()}😀',
        'message': 'Run the tool?',
      },
      acknowledge: responses.add,
    );

    final prompt = container.read(openWebUiLivePromptProvider)!.prompt;
    check(prompt.title).equals(List.filled(119, 'T').join());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    check(responses).deepEquals([false]);
  });
}

Map<String, dynamic> _questionData() => {
  'questions': [
    {
      'id': 'scope',
      'header': 'Scope',
      'question': 'Which scope?',
      'options': [
        {'label': 'This chat', 'description': 'Use this chat only'},
        {'label': 'All chats', 'description': 'Use every chat'},
      ],
    },
  ],
  'timeout_ms': 60000,
};
