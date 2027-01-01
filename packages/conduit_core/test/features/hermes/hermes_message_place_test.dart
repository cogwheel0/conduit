import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_message_place.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

/// A chat by its messages' names: `q1` asks and `a2` answers, in rows 1 and 2; `q` and
/// `a` know no row.
List<ChatMessage> _chat(String names) => [
  for (final (at, name) in names.split(' ').indexed)
    ChatMessage(
      id: '$names/$at',
      role: name.startsWith('q') ? 'user' : 'assistant',
      content: name,
      timestamp: DateTime.utc(2026),
      metadata: {kHermesRowIdMeta: ?int.tryParse(name.substring(1))},
    ),
];

void main() {
  for (final (what, left, at, read, found) in [
    ('by its row', 'q1 a2 q3 a4', 1, 'q1 a2 q3 a4 q5', 'a2'),
    ('by its row where earlier ones are not read', 'q1 a2 q3 a4', 3, 'a4 q5', 'a4'),
    ('by its question where it has no row yet', 'q1 a q3 a', 1, 'q1 a2 q3 a4', 'a2'),
    ('in all steps of an answer that was one here', 'q1 a', 1, 'q1 a2 a3 q4', 'a2 a3'),
    ('nowhere without the answer', 'q1 a', 1, 'q1 q3 a4', null),
    ('nowhere without its row', 'q1 a2', 1, 'q1 a3', null),
    ('nowhere for a question that has no row yet', 'q1 a2 q', 2, 'q1 a2 q3', null),
    ('nowhere outside of Hermes', 'q a', 1, 'q a', null),
  ]) {
    test('a message is found again $what', () {
      final place = hermesMessagePlace(_chat(left), at);
      final messages = place == null
          ? const <ChatMessage>[]
          : hermesMessagesAt(_chat(read), place);
      check(messages.map((it) => it.content).join(' ')).equals(found ?? '');
    });
  }
}
