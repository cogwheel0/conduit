import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/chat_export_file_name.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/services/chat_search.dart';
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
      check(because: '"$title"', shownChatNameOf(title)).equals(name);
      check(because: '"$title"', awaitsGeneratedTitle(title)).equals(awaits);
    }
  });

  test('a title that is a message with a picked model shows its name, and is '
      'renamed as it is stored', () {
    const stored = '<@M:tide_bell.tide-bell|Tide bell> Tide reader when?';
    check(shownChatNameOf(stored)).equals('@Tide bell Tide reader when?');
    check(chatNameOf(stored)).equals(stored);
    check(chatExportFileName(stored, DateTime.utc(2026), 'md'))
        .startsWith('@Tide bell');
  });

  test('a line a search found shows the name of a picked model', () {
    // The match stands in the words, in the name or in the id.
    for (final (snippet, shown) in [
      (
        '<@M:tide|Tide bell> \u2068when\u2069?',
        '@Tide bell \u2068when\u2069?',
      ),
      (
        '<@M:tide|Tide \u2068bell\u2069> when?',
        '@Tide \u2068bell\u2069 when?',
      ),
      ('<@M:\u2068tide\u2069|Tide bell> when?', '@Tide bell when?'),
    ]) {
      final found = FoundChat(
        conversation: Conversation(
          id: 'c1',
          title: 'Tides',
          createdAt: DateTime.utc(2026, 11),
          updatedAt: DateTime.utc(2026, 11),
        ),
        snippet: snippet,
      );
      check(because: snippet, found.snippetToShow).equals(shown);
    }
  });
}
