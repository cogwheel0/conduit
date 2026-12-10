import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/attach_owner.dart';
import 'package:test/test.dart';

void main() {
  test('a pick asked for in one chat is stale once another chat has shown, '
      'even after the first comes back', () {
    final owners = AttachGenerations()..observe(chat: 'chat-a', model: 'm1');
    final asked = owners.current;

    owners.observe(chat: 'chat-b', model: 'm1');
    owners.observe(chat: 'chat-a', model: 'm1');
    check(owners.holds(asked)).isFalse();
  });

  test('a change of model or New Chat makes a pick stale; the same chat and '
      'model seen again do not', () {
    final owners = AttachGenerations()..observe(chat: 'chat-a', model: 'm1');
    final asked = owners.current;
    owners.observe(chat: 'chat-a', model: 'm1');
    check(owners.holds(asked)).isTrue();

    owners.observe(chat: 'chat-a', model: 'm2');
    check(owners.holds(asked)).isFalse();

    final again = owners.current;
    owners.newChat();
    check(owners.holds(again)).isFalse();
  });
}
