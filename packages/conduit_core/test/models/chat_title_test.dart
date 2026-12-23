import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:test/test.dart';

void main() {
  test('a chat has no name while its title is empty or the stored '
      'placeholder', () {
    for (final title in ['', '  ', kNewChatTitle, ' new chat ']) {
      expect(chatNameOf(title), '', reason: '"$title"');
    }
    for (final title in ['New chat recipes', 'Neuer Chat', ' Tides ']) {
      expect(chatNameOf(title), title);
    }
  });

  test('a chat read without a title gets no word in its place', () {
    for (final titled in [
      <String, dynamic>{},
      {'title': null},
      {'title': ''},
    ]) {
      final chat = {'id': 'x', ...titled};
      expect(parseConversationSummary(chat)['title'], '', reason: '$titled');
      expect(parseFullConversation(chat)['title'], '', reason: '$titled');
    }
  });
}
