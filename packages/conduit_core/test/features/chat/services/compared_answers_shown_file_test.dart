import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_transport_dispatch.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'http://localhost:9999',
);

/// Each answer's handler, by its message.
class _Socket extends SocketService {
  _Socket() : super(serverConfig: _server);

  final handlers = <String?, SocketChatEventHandler>{};

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => 'socket-a';

  @override
  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    handlers[messageId] = handler;
    return SocketEventSubscription(() {});
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) => SocketEventSubscription(() {});
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) => state = [...messages];
}

void main() {
  test(
    'a file one of two compared answers shows names its own model',
    () async {
      final at = DateTime.utc(2026, 12, 24);
      ChatMessage answer(String id, String model) => ChatMessage(
        id: id,
        role: 'assistant',
        content: '',
        timestamp: at,
        model: model,
        isStreaming: true,
      );
      final messages = [answer('a1', 'nova'), answer('a2', 'otter')];
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final api = ApiService(serverConfig: _server, workerManager: workers);
      addTearDown(api.dispose);
      final socket = _Socket();
      addTearDown(socket.dispose);
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          chatMessagesProvider.overrideWith(_Messages.new),
          socketServiceProvider.overrideWithValue(socket),
          terminalServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'local:kiln',
              title: 'Kiln notes',
              createdAt: at,
              updatedAt: at,
              messages: messages,
            ),
          );
      container.read(chatMessagesProvider.notifier).setMessages(messages);
      final shown = container.listen(terminalDisplayFileProvider, (_, _) {});
    var open = true;
    addTearDown(() => open = false);

      for (final (id, model) in [('a1', 'nova'), ('a2', 'otter')]) {
        await dispatchChatTransport(
          ref: container,
          session: ChatCompletionSession.taskSocket(
            messageId: id,
            sessionId: 'socket-a',
            conversationId: 'local:kiln',
            taskId: 'task-$id',
          ),
          assistantMessageId: id,
          modelId: model,
          modelItem: {'id': model},
          activeConversationId: 'local:kiln',
          api: api,
          socketService: socket,
          workerManager: workers,
          webSearchEnabled: false,
          imageGenerationEnabled: false,
          isBackgroundFlow: false,
          modelUsesReasoning: false,
          toolsEnabled: true,
          isTemporary: true,
          ownsActiveConversation: () => open,
        slotMessageId: id,
          slotSiblingIds: [id == 'a1' ? 'a2' : 'a1'],
        );
      }
      for (final (id, model) in [('a2', 'otter'), ('a1', 'nova')]) {
        socket.handlers[id]!({
          'chat_id': 'local:kiln',
          'message_id': id,
          'session_id': 'socket-a',
          'data': {
            'type': 'terminal:display_file',
            'data': {'path': '/work/$id.txt'},
          },
        }, null);
        check(shown.read()).isNotNull()
          ..has((f) => f.path, 'path').equals('/work/$id.txt')
          ..has((f) => f.modelId, 'model').equals(model);
      }
    },
  );

  test('a shown file whose answer names no model has none, not an empty name', () {
    final container = ProviderContainer(
      overrides: [terminalServiceProvider.overrideWithValue(null)],
    );
    addTearDown(container.dispose);
    for (final model in ['', ' ', null]) {
      container
          .read(terminalDisplayFileProvider.notifier)
          .handleEvent('terminal:display_file', const {
            'path': '/work/tides.txt',
          }, modelId: model);
      check(container.read(terminalDisplayFileProvider)).isNotNull()
        ..has((f) => f.path, 'path').equals('/work/tides.txt')
        ..has((f) => f.modelId, 'model').isNull();
    }
  });
}
