import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/attach_owner.dart';
import 'package:test/test.dart';

void main() {
  pickerOwnersTests();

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

void pickerOwnersTests() {
  test('a pick still loading keeps its owner when another picker opens, '
      'until its own result arrives', () {
    final owners = PickerOwners<String>();
    final photos = owners.open('chat-a/photos');
    final files = owners.open('chat-a/files');

    check(owners.owner(photos)).equals('chat-a/photos');
    check(owners.owner(files)).equals('chat-a/files');

    owners.settle(photos);
    check(owners.owner(photos)).isNull();
    check(owners.owner(files)).equals('chat-a/files');
  });

  test('pickers closed without a result are forgotten past the last few', () {
    final owners = PickerOwners<int>();
    final first = owners.open(0);
    for (var i = 1; i <= PickerOwners.kept; i++) {
      owners.open(i);
    }
    check(owners.owner(first)).isNull();
    check(owners.owner(first + PickerOwners.kept)).equals(PickerOwners.kept);
  });
}
