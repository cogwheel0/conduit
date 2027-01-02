import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
import 'package:conduit_core/features/chat/services/chat_title_generation.dart';
import 'package:conduit_core/features/chat/services/chat_transcript_file.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _source = '@@@VIZ-START\n<style>p { color: red }</style>\n'
    '<svg></svg>\n\n<script>go();</script>\n@@@VIZ-END';
const _answer = 'Before.\n\n$_source\n\nAfter.';
const _example = 'Write:\n\n```\n$_source\n```\n\nDone.';

ChatMessage _message(String content) => ChatMessage(
  id: 'a1',
  role: 'assistant',
  content: content,
  timestamp: DateTime.utc(2026, 12, 5),
  versions: [
    ChatMessageVersion(
      id: 'v1',
      content: content,
      timestamp: DateTime.utc(2026, 12, 5),
    ),
  ],
);

Map<String, dynamic> _chat(String content) => {
  'id': 'c1',
  'chat': {
    'models': ['wren'],
    'history': {
      'currentId': 'a1',
      'messages': {
        'a1': {
          'id': 'a1',
          'role': 'assistant',
          'content': content,
          'parentId': null,
          'childrenIds': <String>[],
        },
        'a2': {
          'id': 'a2',
          'role': 'assistant',
          'content': 'Other.',
          'parentId': null,
          'childrenIds': <String>[],
        },
      },
    },
  },
};

final _places = <String, String Function(String content)>{
  'Copy and Share': (content) => messageCopyText([content]),
  'Copy of a grouped answer': (content) => messageCopyText([content, ' ']),
  'Copy with Thinking': (content) => messageCopyTextWithThinking([content]),
  'Read Aloud': readAloudTextOf,
  'a call': (content) =>
      answerWordsToSpeak(content, chatId: 'c1', model: 'wren'),
  'an earlier version': (content) =>
      withWordsAlone(_message(content), 'c1').versions.single.content,
  'a notification': notificationPreviewText,
  'a chat saved as text': (content) => writeChatTranscript(
    title: 'Tides',
    messages: [_message(content)],
    thinking: true,
    modelName: (_, _) => null,
  ),
  'a title': (content) =>
      chatTitleRequest(_chat(content))!.messages.single['content'] as String,
  'what a realtime voice starts with': (content) =>
      ((gptLiveHistory([_message(content)]).single['content']! as List).single
              as Map)['text']
          as String,
  'what a realtime voice is told of the chat': (content) =>
      realtimeChatSnapshot([_message(content)]).single['content']!,
  'the preview of a branch': (content) =>
      ChatBranchGraph.fromEnvelope(_chat(content))
          .siblingsOf('a1')!
          .previews['a1']!,
};

void main() {
  for (final MapEntry(key: place, value: words) in _places.entries) {
    test('$place has the words around a drawing, without its source', () {
      check(words(_answer)).contains('Before.');
      check(words(_answer)).contains('After.');
      for (final part in ['VIZ', 'color', 'svg', 'go()']) {
        check(words(_answer)).not((it) => it.contains(part));
      }
    });
  }

  test('an answer behind a marker in thinking is said and shown', () {
    const thought =
        '<think>\n@@@VIZ-START\n<svg>\n</think>\nThe answer is 42.';
    for (final place in ['Read Aloud', 'a notification']) {
      check(because: place, _places[place]!(thought))
          .equals('The answer is 42.');
    }
    check(
      answerWordsToSpeak(thought, chatId: 'c1', model: 'wren'),
    ).endsWith('The answer is 42.');
    for (final streaming in [true, false]) {
      final blocks = assistantMessageBlocks(
        _message(thought),
        streaming: streaming,
      );
      check(blocks.whereType<AssistantPluginDrawingBlock>()).isEmpty();
      check(
        AnswerCompactions().piecesOf(thought, null, streaming: streaming),
      ).deepEquals([(text: thought, compaction: null)]);
    }
  });

  test("a section's tags in a drawing's script are none", () {
    final answer = _answer.replaceFirst(
      'go();',
      'go("<think>Plan</think>", "<details>");',
    );
    for (final MapEntry(key: place, value: words) in _places.entries) {
      check(because: place, words(answer)).contains('After.');
      for (final part in ['VIZ', 'Plan', 'svg']) {
        check(because: place, words(answer)).not((it) => it.contains(part));
      }
    }
  });

  test('a finished answer keeps an @ on its last line', () {
    for (final place in ['a notification', 'a title', 'a call']) {
      check(because: place, _places[place]!('Contact:\n@')).endsWith('@');
    }
  });

  test('an example in code stays in the words', () {
    for (final place in ['Copy and Share', 'a call', 'a title']) {
      check(because: place, _places[place]!(_example)).contains('@@@VIZ-START');
    }
  });

  test('a call hears nothing of a drawing that is being written', () {
    for (var end = 0; end <= _answer.length; end++) {
      check(
        answerWordsToSpeak(
          _answer.substring(0, end),
          chatId: 'c1',
          model: 'wren',
          streaming: true,
        ),
      )
        ..not((it) => it.contains('@'))
        ..not((it) => it.contains('<'));
    }
  });

  test('an answer cut off within a drawing has its source where nothing may be '
      'lost, and nowhere else', () {
    final cutOff = _answer.substring(0, _answer.indexOf('<svg>'));
    for (final place in [
      'Read Aloud',
      'a notification',
      'a title',
      'the preview of a branch',
      'what a realtime voice starts with',
    ]) {
      check(because: place, _places[place]!(cutOff)).equals('Before.');
    }
    check(
      answerWordsToSpeak(cutOff, chatId: 'c1', model: 'wren'),
    ).equals('Before.');
    for (final place in ['Copy and Share', 'a chat saved as text']) {
      check(because: place, _places[place]!(cutOff)).contains('color');
    }
  });

  test('the page shows an answer with the place of its drawing', () {
    final message = _message(_answer);
    check(withThoughts(message, 'c1', shown: false)).identicalTo(message);
  });

  test('only a chat its server holds has an address there', () async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 's1',
            name: 'Glaze',
            url: 'https://glaze.example.org/webui/',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(activeServerProvider, (_, _) {});
    Conversation chat(String id) => Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026, 12, 5),
      updatedAt: DateTime.utc(2026, 12, 5),
    );
    await container.read(activeServerProvider.future);
    check(chatPageAddress(container, chat('chat-9')))
        .equals('https://glaze.example.org/webui/c/chat-9');
    check(chatPageAddress(container, chat('local:chat-9'))).isNull();
    check(chatPageAddress(container, null)).isNull();
  });

  group("a plugin's drawing", () {
    const drawing = '@@@VIZ-START\n<style>p { color: red }</style>\n\n'
        '<p>&amp; more</p>\n@@@VIZ-END';
    const page = '<html data-iv-build="2.2.6"><script>"@@@VIZ-START"</script>';
    List<AssistantBlock> blocks(
      String content, {
      bool streaming = false,
      StreamingContentBlocks? live,
      List<Map<String, dynamic>>? output,
    }) => assistantMessageBlocks(
      ChatMessage(
        id: 'msg-d1',
        role: 'assistant',
        content: content,
        timestamp: DateTime.utc(2026, 12, 5),
        isStreaming: streaming,
        output: output,
        embeds: const [
          {'src': page},
        ],
      ),
      streaming: streaming,
      live: live,
    );
    List<String> shown(List<AssistantBlock> blocks) => [
      for (final block in blocks)
        switch (block) {
          AssistantMarkdownBlock(block: TextMessageBlock(:final markdown)) =>
            markdown,
          AssistantPluginDrawingBlock() => 'drawing',
          _ => '${block.runtimeType}',
        },
    ];

    test('has a block of its own, and its empty page none', () {
      expect(shown(blocks('Before.\n\n$drawing\n\nAfter.')), [
        'Before.',
        'drawing',
        'After.',
      ]);
    });

    test('has it in what an Open WebUI server recorded', () {
      final output = <Map<String, dynamic>>[
        {
          'type': 'message',
          'id': 'm1',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'Before.\n\n$drawing\n\nAfter.'},
          ],
        },
      ];
      final content = renderStructuredOutputBlocks(
        parseOpenWebUIStructuredOutput(output),
      );
      expect(shown(blocks(content, output: output)), [
        'Before.',
        'drawing',
        'After.',
      ]);
    });

    test('keeps what stands before the last one, frame after frame', () {
      const answer = 'Before.\n\n$drawing\n\nBetween.\n\n$drawing\n\nAfter';
      final live = StreamingContentBlocks();
      final first = blocks(answer, streaming: true, live: live);
      final next = blocks('$answer all.', streaming: true, live: live);
      expect(shown(next), ['Before.', 'drawing', 'Between.', 'drawing', 'After all.']);
      expect(identical(first[2], next[2]), isTrue);
    });

    test('has the links of the whole answer', () {
      const answer = 'See [tide][t].\n\n$drawing\n\nAfter.\n\n'
          '[t]: https://example.org';
      const all = ['See [tide](https://example.org).', 'drawing', 'After.'];
      expect(shown(blocks(answer)), all);
      expect([
        for (final piece
            in AnswerCompactions().piecesOf(answer, null, streaming: false))
          piece.text?.trim() ?? 'drawing',
      ], all);
    });

    test('never shows its source while the answer is written', () {
      const answer = 'Before.\n\n$drawing\n\nAfter.\n\nThe end.';
      final live = StreamingContentBlocks();
      final compactions = AnswerCompactions();
      for (var end = 1; end <= answer.length; end++) {
        final text = answer.substring(0, end);
        final drawn = shown(blocks(text, streaming: true, live: live));
        expect(drawn, shown(blocks(text, streaming: true)), reason: '$end');
        final pieces = [
          for (final piece in compactions.piecesOf(text, null, streaming: true))
            piece.text ?? 'drawing',
        ];
        for (final words in [drawn.join(), pieces.join()]) {
          expect(words, isNot(contains('@')), reason: '$end');
          expect(words, isNot(contains('<')), reason: '$end');
          expect(words, isNot(contains('color')), reason: '$end');
        }
      }
      expect(
        [
          for (final piece
              in compactions.piecesOf(answer, null, streaming: false))
            piece.text?.trim() ?? 'drawing',
        ],
        ['Before.', 'drawing', 'After.\n\nThe end.'],
      );
    });
  });
}
