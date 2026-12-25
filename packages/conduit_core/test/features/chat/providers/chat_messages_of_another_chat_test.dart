import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What the screen has and a copy lacks is kept for the chat on screen alone:
/// a branch, or a copy of a chat, has the same message ids.
void main() {
  late ProviderContainer container;
  late ChatMessagesNotifier notifier;

  setUp(() {
    final lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: database),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        appLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(container.dispose);
    container.listen(chatMessagesProvider, (_, _) {});
    notifier = container.read(chatMessagesProvider.notifier);
  });

  final at = DateTime(2026, 12, 25);
  final question = ChatMessage(
    id: 'question',
    role: 'user',
    content: 'Which kiln is this?',
    timestamp: at,
    attachmentIds: const ['kiln-plan'],
    files: const [
      {'type': 'file', 'id': 'kiln-plan', 'name': 'Kiln plan.pdf'},
    ],
  );
  final answer = ChatMessage(
    id: 'answer',
    role: 'assistant',
    content: 'A wood kiln with two chambers.',
    timestamp: at,
    followUps: const ['How hot does it get?'],
    statusHistory: const [ChatStatusUpdate(description: 'Read the plan')],
    metadata: const {'modelName': 'Potter', 'responseDone': true},
  );

  // The same messages, as a copy that has less of them.
  final barePair = [
    question.copyWith(attachmentIds: null, files: null),
    ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: 'A wood kiln',
      timestamp: at,
    ),
  ];

  Conversation chat(String id, List<ChatMessage> messages) => Conversation(
    id: id,
    title: 'Kilns',
    createdAt: at,
    updatedAt: at,
    messages: messages,
  );
  void open(Conversation chat) =>
      container.read(activeConversationProvider.notifier).set(chat);
  List<ChatMessage> shown() => container.read(chatMessagesProvider);

  void hasAll(List<ChatMessage> messages) {
    final [asked, answered] = messages;
    check(asked.attachmentIds).isNotNull().deepEquals(['kiln-plan']);
    check(asked.files).isNotNull().length.equals(1);
    check(answered.content).equals(answer.content);
    check(answered.followUps).deepEquals(answer.followUps);
    check(answered.statusHistory).length.equals(1);
    check(answered.metadata?['modelName']).equals('Potter');
  }

  test('another chat with the same messages takes nothing from the one on '
      'screen', () {
    open(chat('chat-kiln', [question, answer]));
    hasAll(shown());

    open(chat('chat-kiln-copy', barePair));

    final [asked, answered] = shown();
    check(asked.attachmentIds).isNull();
    check(asked.files).isNull();
    check(answered.content).equals('A wood kiln');
    check(answered.followUps).isEmpty();
    check(answered.statusHistory).isEmpty();
    check(answered.metadata?['modelName']).isNull();
  });

  test('a new chat keeps what its first question and answer have as it gets '
      'its id', () {
    notifier.setMessages([question, answer]);
    open(chat('local:kiln', barePair));
    hasAll(shown());
  });

  test('a chat keeps them as it moves to its server id and is read from '
      'there', () {
    open(chat('local:kiln', [question, answer]));
    container
        .read(activeConversationProvider.notifier)
        .remapIdInPlace(fromId: 'local:kiln', toId: 'chat-kiln');
    hasAll(shown());
    open(chat('chat-kiln', barePair));
    hasAll(shown());
  });
}
