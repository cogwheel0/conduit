import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [_said('q', 'user'), _said('a', 'assistant')];
}

ChatMessage _said(String id, String role, {bool running = false}) =>
    ChatMessage(
      id: id,
      role: role,
      content: 'At six.',
      timestamp: DateTime.utc(2026, 12, 31),
      isStreaming: running,
    );

void main() {
  late ChatMessagesNotifier chat;
  setUp(() {
    final container = ProviderContainer(
      overrides: [chatMessagesProvider.overrideWith(_Messages.new)],
    );
    addTearDown(container.dispose);
    chat = container.read(chatMessagesProvider.notifier);
  });

  test('an answer begun here is known as such, also once the server has given it '
      'its id', () {
    chat.addMessages([
      _said('q2', 'user'),
      _said('b', 'assistant', running: true),
    ]);
    check(chat.wasAskedHere('b')).isTrue();
    chat.renameMessage('b', 'server-b');
    check(chat.wasAskedHere('server-b')).isTrue();
    check(chat.wasAskedHere('a')).isFalse();
  });

  test('so is one that is written on here', () {
    chat.updateMessageById('a', (answer) => answer.copyWith(content: 'Six.'));
    check(chat.wasAskedHere('a')).isFalse();
    chat.updateMessageById('a', (answer) => answer.copyWith(isStreaming: true));
    check(chat.wasAskedHere('a')).isTrue();
  });

  test('one that a copy shows running, or a followed turn, is not', () {
    chat
      ..setMessages([_said('q', 'user'), _said('c', 'assistant', running: true)])
      ..updateMessageById('c', (answer) => answer.copyWith(content: 'At'));
    check(chat.wasAskedHere('c')).isFalse();
    chat
      ..answersAskedHere.follow('d')
      ..answersAskedHere.follow('a2')
      ..addMessages([_said('a2', 'assistant')])
      ..updateMessageById('a2', (answer) => answer.copyWith(isStreaming: true))
      ..addMessages([_said('d', 'assistant', running: true)]);
    check(chat.wasAskedHere('a2')).isFalse();
    check(chat.wasAskedHere('d')).isFalse();
  });
}
