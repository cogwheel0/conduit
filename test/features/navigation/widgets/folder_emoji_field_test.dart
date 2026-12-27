import 'package:conduit/features/navigation/widgets/folder_emoji_field.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a field for one emoji swaps it, empties whole, and takes no letters', () {
    for (final (before, typed, after) in [
      ('', '🦊', '🦊'),
      ('', 'f', ''),
      ('🦊', '🦊f', '🦊'),
      ('🦊', '🦊🔥', '🔥'),
      ('🦊', '🔥🦊', '🔥'),
      ('🦊', '🇳🇴', '🇳🇴'),
      ('🦊', '', ''),
      // Backspace can take a part of an emoji.
      ('1️⃣', '1', ''),
      ('👩‍🚀', '👩', ''),
    ]) {
      final held = const OneEmojiFormatter().formatEditUpdate(
        TextEditingValue(text: before),
        TextEditingValue(text: typed),
      );
      expect(held.text, after, reason: '"$before" to "$typed"');
    }
  });

  test('an emoji typed over a selected one takes its place', () {
    for (final (before, typed, after) in [
      // A part of the one selected, too.
      ('👩‍🚀', '🚀', '🚀'),
      ('👍🏽', '👍', '👍'),
      ('👩‍🚀', '', ''),
      ('👩‍🚀', 'f', '👩‍🚀'),
      ('1️⃣', '1', '1️⃣'),
    ]) {
      final held = const OneEmojiFormatter().formatEditUpdate(
        TextEditingValue(
          text: before,
          selection: TextSelection(baseOffset: 0, extentOffset: before.length),
        ),
        TextEditingValue(text: typed),
      );
      expect(held.text, after, reason: '"$typed" over "$before"');
    }
  });

  test('on the iPhone\'s sheet an emoji typed goes before the icon picked', () {
    for (final (picked, typed, saved) in [
      ('briefcase', '🔥', 'fire'),
      ('briefcase', '👍🏽', '👍🏽'),
      ('briefcase', '', 'briefcase'),
      ('__default__', '', ''),
    ]) {
      expect(
        folderIconFromSheet({'folder-icon': picked, 'folder-emoji': typed}),
        saved,
      );
    }
  });
}
