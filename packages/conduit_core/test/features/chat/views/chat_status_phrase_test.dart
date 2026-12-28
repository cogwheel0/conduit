import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/chat_status_display.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

void main() {
  test('core names the lines it words itself, and their English is kept', () {
    const cases = <(ChatStatusUpdate, ChatStatusPhrase?, String)>[
      (
        ChatStatusUpdate(action: 'knowledge_search', query: 'seed trays'),
        ChatStatusPhrase.knowledgeSearch,
        'Searching Knowledge for "seed trays"',
      ),
      (
        ChatStatusUpdate(
          action: 'web_search_queries_generated',
          queries: <String>['frost dates'],
          description: 'Generating queries',
        ),
        ChatStatusPhrase.searching,
        'Searching',
      ),
      (
        ChatStatusUpdate(
          action: 'queries_generated',
          queries: <String>['compost'],
        ),
        ChatStatusPhrase.querying,
        'Querying',
      ),
      (
        ChatStatusUpdate(action: 'sources_retrieved', count: 0),
        ChatStatusPhrase.sourcesRetrieved,
        'No sources found',
      ),
      (
        ChatStatusUpdate(action: 'sources_retrieved', count: 1),
        ChatStatusPhrase.sourcesRetrieved,
        'Retrieved 1 source',
      ),
      (
        ChatStatusUpdate(action: 'sources_retrieved', count: 4),
        ChatStatusPhrase.sourcesRetrieved,
        'Retrieved 4 sources',
      ),
      (ChatStatusUpdate(), ChatStatusPhrase.processing, 'Processing'),
      // Open WebUI's own words, and an action's name: not core's.
      (
        ChatStatusUpdate(
          action: 'web_search',
          description: 'Searched {{count}} sites',
          urls: <String>['https://a.example', 'https://b.example'],
        ),
        null,
        'Searched 2 sites',
      ),
      (ChatStatusUpdate(action: 'web_search'), null, 'Web search'),
      (ChatStatusUpdate(action: 'knowledge_search'), null, 'Knowledge search'),
    ];
    for (final (update, phrase, english) in cases) {
      check(because: '$update', resolveStatusPhrase(update)).equals(phrase);
      check(
        because: '$update',
        resolveStatusDescription(update),
      ).equals(english);
    }
  });

  group('a Hermes tool that failed', () {
    ChatStatusItem item(String title, String snippet) => ChatStatusItem(
      title: title,
      snippet: snippet,
      presentation: ChatStatusItemPresentation.detail,
    );
    final arguments = item('Arguments', '{"path":"tides.md"}');
    ChatStatusUpdate tool(
      String description, {
      String action = 'hermes_tool_write_file',
      List<ChatStatusItem> items = const [],
    }) => ChatStatusUpdate(
      action: action,
      description: description,
      items: items,
    );

    test('is named by its line or its error, and no other is', () {
      final error = item('Error', 'No room');
      for (final (update, name, reason) in [
        (tool('write_file failed: No room'), 'write_file', ': No room'),
        (tool('write_file failed'), 'write_file', ''),
        (
          tool('write_file failed: one\ntwo failed: three'),
          'write_file',
          ': one two failed: three',
        ),
        (
          tool('Tide lookup failed: x', action: 'hermes_tool_opaque_1'),
          'Tide lookup',
          ': x',
        ),
        (
          tool('write_file', items: [arguments, error]),
          'write_file',
          ': No room',
        ),
        (
          tool('write_file', items: [item('Error', '{"error": "No\\nroom"}')]),
          'write_file',
          ': No room',
        ),
        (
          tool('write_file · 2 files', items: [error]),
          'write_file',
          ': No room',
        ),
        (tool('write_file', items: [arguments]), null, ''),
        (tool('terminal · make failed: 2'), null, ''),
        (tool('write_file failed: No room', action: 'web_search'), null, ''),
      ]) {
        check(because: '$update', failedHermesTool(update)).equals(name);
        if (name == null) continue;
        check(
          because: '$update',
          resolveStatusPhrase(update),
        ).equals(ChatStatusPhrase.hermesToolFailed);
        check(
          because: '$update',
          resolveStatusDescription(update),
        ).equals('Failed $name$reason');
      }
    });

    test('has its error once among the details', () {
      final told = item(
        'Error',
        r'{"error": "Refusing \u2014 \"tides.md\"\nexists.", "path": "tides.md"}',
      );
      for (final (line, items, details) in [
        // Told by its details already, escaped, and whole where the line is cut.
        ('Refusing — "tides.md" exists.', [arguments, told], [arguments, told]),
        ('Refusing — "tides.md" ex…', [arguments, told], [arguments, told]),
        // Told by its line alone.
        ('No room', [arguments], [arguments, item('Error', 'No room')]),
        // A backslash of its own, as it stands and escaped.
        (
          r'No room at C:\new',
          [item('Error', r'No room at C:\new')],
          [item('Error', r'No room at C:\new')],
        ),
        (
          r'No room at C:\new',
          [item('Error', r'{"error": "No room at C:\\new"}')],
          [item('Error', r'{"error": "No room at C:\\new"}')],
        ),
        // Kept as its result.
        (
          'No room',
          [arguments, item('Result', '{"error": "No room"}')],
          [arguments, item('Error', '{"error": "No room"}')],
        ),
        (
          'No room',
          [item('Result', 'No room'), item('Error', 'No room')],
          [item('Error', 'No room')],
        ),
        // What it gave says something else.
        (
          'exit 2',
          [arguments, item('Error', '{"exit_code": 2}')],
          [
            arguments,
            item('Error', 'exit 2'),
            item('Result', '{"exit_code": 2}'),
          ],
        ),
      ]) {
        check(
          because: line,
          collectStatusDetailItems(
            tool('write_file failed: $line', items: items),
          ),
        ).deepEquals(details);
      }
    });
  });
}
