import 'package:checks/checks.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:test/test.dart';

void main() {
  test('a chat shows no name while its title is empty or the stored '
      'placeholder, and gets a generated one only for exactly these', () {
    for (final (title, name, awaits) in [
      ('', '', true),
      (kNewChatTitle, '', true),
      ('  ', '', false),
      ('new chat', '', false),
      (' New Chat ', '', false),
      ('New chat recipes', 'New chat recipes', false),
      ('Neuer Chat', 'Neuer Chat', false),
      (' Tides ', ' Tides ', false),
    ]) {
      check(because: '"$title"', chatNameOf(title)).equals(name);
      check(because: '"$title"', awaitsGeneratedTitle(title)).equals(awaits);
    }
  });
}
