import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

ChatMessage _message(String id, String content, {String role = 'user'}) =>
    ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime.utc(2026, 12, 30),
    );

void main() {
  test('a message named anew twice goes by its first and its last id', () {
    final ids = ShownMessageIds()
      ..renamed('a', 'b')
      ..renamed('b', 'c');
    check(ids.first('c')).equals('a');
    check(ids.current('a')).equals('c');

    ids.renamed('c', 'b');
    check(ids.current('a')).equals('b');
    check(ids.first('b')).equals('a');
  });

  test('a copy read again is matched by place, role and words', () {
    final shown = [
      _message('q', 'When is low tide?'),
      _message('a', 'At six', role: 'assistant'),
      _message('q2', 'And tomorrow?'),
    ];
    final ids = ShownMessageIds()
      ..reread(shown, [
        _message('s1', 'When is low tide? '),
        _message('s2', 'At six o\'clock.', role: 'assistant'),
        _message('s3', 'Another question'),
      ]);
    check(ids.current('q')).equals('s1');
    check(ids.current('a')).equals('s2');
    check(ids.current('q2')).equals('q2');

    // Both names are on screen: two messages, not one named anew.
    final twice = ShownMessageIds()
      ..reread(
        [_message('x', 'Hi'), _message('y', 'Hi')],
        [_message('y', 'Hi'), _message('z', 'Hi')],
      );
    check(twice.first('y')).equals('y');
    check(twice.first('z')).equals('z');
  });
}
