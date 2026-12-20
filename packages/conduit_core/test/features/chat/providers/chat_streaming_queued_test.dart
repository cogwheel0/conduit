import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

ChatMessage _answer(String id) => ChatMessage(
  id: id,
  role: 'assistant',
  content: '',
  timestamp: DateTime(2026),
  isStreaming: true,
);

QueuedCompletionInfo _queued(String id) => QueuedCompletionInfo(
  databaseOwner: Object(),
  seq: 1,
  chatId: 'c1',
  scopedChatId: 'openwebui:c1',
  assistantMessageId: id,
  phase: QueuedCompletionPhase.pending,
  isOffline: true,
);

void main() {
  // The placeholder of an answer waiting in the queue keeps `isStreaming`
  // until it is sent: it shows as queued, with Retry and Cancel, and nothing
  // is answering. It stays protected from a refresh from the server, as it
  // is only local, and streams again once the drain sends it.
  test('an answer waiting in the queue is not streaming until it is sent; '
      'one beside it that runs is', () async {
    final queue = StreamController<Map<String, QueuedCompletionInfo>>();
    addTearDown(queue.close);
    final container = ProviderContainer(
      overrides: [
        chatMessagesProvider.overrideWith(_Seeded.new),
        queuedCompletionInfoByMessageProvider.overrideWith(
          (ref) => queue.stream,
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(isChatStreamingProvider, (_, _) {});
    addTearDown(sub.close);
    final queued = container.listen(
      queuedCompletionInfoByMessageProvider,
      (_, _) {},
    );
    addTearDown(queued.close);
    container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'u1',
        role: 'user',
        content: 'Which seeds go in first?',
        timestamp: DateTime(2026),
      ),
      _answer('a1'),
    ]);
    queue.add({'a1': _queued('a1')});
    await container.read(queuedCompletionInfoByMessageProvider.future);
    check(container.read(isChatStreamingProvider)).isFalse();
    check(container.read(shouldProtectLocalStreamingStateProvider)).isTrue();

    // A comparison answer beside it that runs.
    container.read(chatMessagesProvider.notifier).setMessages([
      _answer('a1'),
      _answer('a2'),
    ]);
    check(container.read(isChatStreamingProvider)).isTrue();

    // The drain sends it: no longer queued, it streams.
    container.read(chatMessagesProvider.notifier).setMessages([_answer('a1')]);
    check(container.read(isChatStreamingProvider)).isFalse();
    queue.add(const {});
    await pumpEventQueue();
    check(container.read(isChatStreamingProvider)).isTrue();
  });
}

class _Seeded extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }
}
