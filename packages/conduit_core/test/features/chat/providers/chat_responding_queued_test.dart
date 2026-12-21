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

QueuedCompletionInfo _queued(String id, {Set<String> answers = const {}}) =>
    QueuedCompletionInfo(
      databaseOwner: Object(),
      seq: 1,
      chatId: 'c1',
      scopedChatId: 'openwebui:c1',
      assistantMessageId: id,
      phase: QueuedCompletionPhase.pending,
      isOffline: true,
      answerIds: answers,
    );

void main() {
  late StreamController<Map<String, QueuedCompletionInfo>> queue;
  late ProviderContainer container;
  late int queueReads;

  setUp(() {
    queue = StreamController<Map<String, QueuedCompletionInfo>>();
    queueReads = 0;
    container = ProviderContainer(
      overrides: [
        chatMessagesProvider.overrideWith(_Seeded.new),
        queuedCompletionInfoByMessageProvider.overrideWith((ref) {
          queueReads += 1;
          return queue.stream;
        }),
      ],
    );
    final responding = container.listen(isChatRespondingProvider, (_, _) {});
    addTearDown(() {
      responding.close();
      container.dispose();
      unawaited(queue.close());
    });
  });

  void show(List<ChatMessage> messages) =>
      container.read(chatMessagesProvider.notifier).setMessages(messages);

  bool streaming() => container.read(isChatStreamingProvider);
  bool responding() => container.read(isChatRespondingProvider);

  Future<void> queued(Map<String, QueuedCompletionInfo> infos) async {
    queue.add(infos);
    await pumpEventQueue();
  }

  // The placeholder of an answer waiting in the queue keeps `isStreaming`
  // until it is sent, and the chat counts as streaming for Stop and the
  // message queue, as before. Only the "Responding" label leaves it out:
  // nothing is being written.
  test('an answer waiting in the queue is not responding, though the chat '
      'streams; one running is, and so is one beside a queued one', () async {
    show([
      ChatMessage(
        id: 'u1',
        role: 'user',
        content: 'Which seeds go in first?',
        timestamp: DateTime(2026),
      ),
      _answer('a1'),
    ]);
    await queued({'a1': _queued('a1')});
    check(streaming()).isTrue();
    check(responding()).isFalse();

    show([_answer('a1'), _answer('a2')]);
    check(responding()).isTrue();

    // The drain sends it: no longer queued, it is written.
    show([_answer('a1')]);
    check(responding()).isFalse();
    await queued(const {});
    check(responding()).isTrue();
  });

  test('a queued comparison is not responding in any column', () async {
    show([_answer('a1'), _answer('a2')]);
    await queued({
      'a1': _queued('a1', answers: {'a1', 'a2'}),
    });
    check(streaming()).isTrue();
    check(responding()).isFalse();
  });

  // The label is read where the streaming rule is (the account-change guard
  // among them): with nothing streaming it reads nothing of the outbox, and
  // so starts nothing it watches, such as the connectivity check.
  test('with nothing streaming, the label reads nothing of the queue', () {
    show([
      ChatMessage(
        id: 'a0',
        role: 'assistant',
        content: 'Sow them in spring.',
        timestamp: DateTime(2026),
      ),
    ]);
    check(responding()).isFalse();
    check(queueReads).equals(0);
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
