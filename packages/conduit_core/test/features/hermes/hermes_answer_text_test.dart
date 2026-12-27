import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

const _line = '::confirm{title="Go now?"}';
const _read = '**Go now?**';

ChatMessage _answer({String role = 'assistant', String? model}) => ChatMessage(
  id: 'a',
  role: role,
  content: _line,
  timestamp: DateTime.utc(2026),
  model: model,
  versions: [
    ChatMessageVersion(
      id: 'v',
      content: 'Before: $_line',
      timestamp: DateTime.utc(2025),
    ),
  ],
);

void main() {
  test("only Hermes's answers read otherwise, their versions too", () {
    for (final (chat, model, hermes) in [
      ('local:hermes_s1', 'demo-large', true),
      ('chat-1', 'hermes:agent:default', true),
      ('chat-1', 'demo-large', false),
      (null, null, false),
    ]) {
      final message = _answer(model: model);
      final shown = withShownText(message, chat);
      check(
        because: '$chat $model',
        shown.content,
      ).equals(hermes ? _read : _line);
      check(shown.versions.single.content)
          .equals(hermes ? 'Before:\n\n$_read' : 'Before: $_line');
      // What nothing is changed in is the message itself.
      check(identical(shown, message)).equals(!hermes);
    }
  });

  test('a question stays as it was typed', () {
    final question = _answer(role: 'user');
    check(withShownText(question, 'local:hermes_s1')).identicalTo(question);
  });
}
