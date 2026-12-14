import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/attach_owner.dart';
import 'package:test/test.dart';

void main() {
  pickerOwnersTests();
  pasteOwnersTests();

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

void pasteOwnersTests() {
  // The account and its session, as a send owner names them.
  var account = 'paper/session-1';
  final generations = AttachGenerations()..observe(chat: null, model: 'm1');
  late PasteOwners<String> pastes;
  int issue() => pastes.issue(
    generations,
    capture: () => account,
    holds: (owner) => owner == account,
  );

  setUp(() {
    account = 'paper/session-1';
    pastes = PasteOwners<String>();
  });

  test('a paste is taken for the owner its generation was issued with, '
      'however often the page draws meanwhile', () {
    final pasted = issue();
    check(issue()).equals(pasted);
    check(pastes.owner(pasted)).equals('paper/session-1');
  });

  test(
    'another account or session, with the same new chat and model, moves '
    'the generation on at the next draw: a paste from before has no owner',
    () {
      final pasted = issue();
      account = 'ink/session-1';
      check(issue()).not((it) => it.equals(pasted));
      check(pastes.owner(pasted)).isNull();
      check(generations.holds(pasted)).isFalse();
    },
  );

  test('before the next draw the paste keeps the owner it was issued with, '
      'which no longer holds', () {
    final pasted = issue();
    account = 'paper/session-2';
    check(pastes.owner(pasted)).equals('paper/session-1');
  });

  test('a chat, model or New Chat since the paste leaves it no owner', () {
    final pasted = issue();
    generations.newChat();
    issue();
    check(pastes.owner(pasted)).isNull();
  });
}
