import 'dart:convert';
import 'dart:math' show Random;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show fencedCodeBlocks, fencedCodeLines;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _line = '::confirm{title="Go now?"}';
const _read = '**Go now?**';

ChatMessage _answer({String role = 'assistant', String? model}) => ChatMessage(
  id: 'a',
  role: role,
  content: _line,
  timestamp: DateTime.utc(2026),
  model: model,
  versions: [
    ChatMessageVersion(
      id: 'v',
      content: 'Before: $_line',
      timestamp: DateTime.utc(2025),
    ),
  ],
);

/// A run whose events end before it does, and that is then done.
final class _CutRun extends HermesApiService {
  _CutRun(this.events, this.output)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
        dio: Dio(),
      );

  final List<HermesRunEvent> events;
  final String output;

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async => 'run-1';

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => Stream.fromIterable(events);

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async => {'status': 'completed', 'output': output};
}

void main() {
  test("only Hermes's answers read otherwise, their versions too", () {
    for (final (chat, model, hermes) in [
      ('local:hermes_s1', 'demo-large', true),
      ('chat-1', 'hermes:agent:default', true),
      ('chat-1', 'demo-large', false),
      (null, null, false),
    ]) {
      final message = _answer(model: model);
      final shown = withThoughts(message, chat, shown: true);
      check(
        because: '$chat $model',
        shown.content,
      ).equals(hermes ? _read : _line);
      check(shown.versions.single.content)
          .equals(hermes ? 'Before:\n\n$_read' : 'Before: $_line');
      // What nothing is changed in is the message itself.
      check(identical(shown, message)).equals(!hermes);
    }
  });

  test("in a room only a bot's messages and scheduled ones read otherwise", () {
    for (final (kind, actor, read) in [
      ('message.member', 'fern', true),
      ('message.user', 'cron:digest', true),
      ('message.user', kHermesRoomUserActorId, false),
      ('message.user', 'riley', false),
    ]) {
      final item = HermesRoomMessageItem(
        event: HermesRoomEvent.fromJson({
          'seq': 1,
          'kind': kind,
          'actor': {'kind': 'user', 'id': actor},
          'payload': {'text': 'Now: $_line'},
        })!,
        author: '',
      );
      check(
        because: actor,
        item.text,
      ).equals(read ? 'Now:\n\n$_read' : 'Now: $_line');
      check(item.event.text).equals('Now: $_line');
    }
  });

  group('what Hermes thought', () {
    const chat = 'local:hermes_s1';
    // As Hermes stores one answer with a tool in it.
    final rows = <Map<String, dynamic>>[
      {'id': 1, 'role': 'user', 'content': 'When do the boats leave?'},
      {
        'id': 2,
        'role': 'assistant',
        'content': 'I look it up.',
        'reasoning': 'The tide decides. Ask with key-heron-9.',
      },
      {
        'id': 3,
        'role': 'assistant',
        'content': 'They leave at 18:10.',
        'reasoning_content': 'It is after </details> dusk.',
      },
    ];
    final steps = hermesMessagesToChatMessages(
      rows,
      sensitiveValues: const ['key-heron-9'],
    ).skip(1).toList();
    ChatMessage joined() {
      final (:content, :thoughts, ends: _) = joinHermesSteps(steps);
      return _answer().copyWith(
        content: content,
        versions: const [],
        metadata: withHermesThoughts(const {'transport': 'x'}, thoughts),
      );
    }

    test('is read with each stored step, without a secret', () {
      check([for (final step in steps) step.content])
          .deepEquals(['I look it up.', 'They leave at 18:10.']);
      final thoughts = hermesThoughtsOf(steps.first.metadata);
      check(thoughts.single.text).startsWith('The tide decides.');
      check(thoughts.single.text).not((it) => it.contains('heron'));
    });

    test('stands before the words it led to, and no words change', () {
      final message = joined();
      final shown = withThoughts(message, chat, shown: true);
      final parts = [
        'The tide decides.',
        'I look it up.',
        'It is after',
        'They leave at 18:10.',
      ];
      check([for (final part in parts) shown.content.indexOf(part)])
          .which((it) => it.not((it) => it.contains(-1)));
      check([for (final part in parts) shown.content.indexOf(part)])
          .deepEquals(
            [for (final part in parts) shown.content.indexOf(part)]..sort(),
          );
      const words = 'I look it up.\n\nThey leave at 18:10.';
      check(message.content).equals(words);
      check(messageCopyText([shown.content])).equals(words);
      check(notificationPreviewText(shown.content))
          .equals('I look it up. They leave at 18:10.');
      check(messageCopyTextWithThinking([shown.content]))
          .contains('The tide decides.');
      check(assistantMessageBlocks(shown).whereType<AssistantMarkdownBlock>())
          .isNotEmpty();
    });

    test('stays in its place while the answer grows, and past its end', () {
      final message = joined();
      String shown(String text) => answerWithThoughts(
        text,
        shown: true,
        chatId: chat,
        model: null,
        metadata: message.metadata,
        streaming: true,
      );
      final whole = shown(message.content);
      for (var end = 13; end < message.content.length; end++) {
        check(whole).startsWith(shown(message.content.substring(0, end)));
      }
      // A failure can leave less than there was.
      check(shown('')).contains('It is after');
    });

    test('stays before its words when the end corrects the text', () {
      for (final (name, before, after, shown) in [
        ('a longer start', 'Low.|They leave at 18:10.',
            'Low at six.\n\nThey leave at 18:10.',
            'Low at six.\n\n|They leave at 18:10.'),
        ('a longer end', 'I look.\n\n|They leave at six.',
            'I look.\n\nThey leave at 18:10 today.',
            'I look.\n\n|They leave at 18:10 today.'),
        ('the words around it', 'I look it up.\n\n|They leave at the dock now.',
            'Looked up.\n\nThey leave at the dock today.',
            'Looked up.\n\n|They leave at the dock today.'),
        ('a word that grew', 'It is low|. More.', 'It is lower. More.',
            'It is lower|. More.'),
        ('a word in place of its own', 'First.\n\nIt is low| now.',
            'First.\n\nIt is lowering tide.',
            'First.\n\n|It is lowering tide.'),
        ('no word left', 'One.\n\nTwo |three.', 'Uno.\n\nDos tres cuatro!',
            'Uno.\n\n|Dos tres cuatro!'),
        ('fewer paragraphs', 'One.\n\nTwo.\n\nThree| here', 'Uno!', '|Uno!'),
        ('a code block', 'One.\n\nTwo |three.', '```\na\n\nb\n```\n\nDos!',
            '```\na\n\nb\n```\n\n|Dos!'),
        ('a tilde code block', 'One.\n\nTwo |three.',
            '~~~\na\n\nb\n~~~\n\nDos!', '~~~\na\n\nb\n~~~\n\n|Dos!'),
        ('several, in their order', '|One.\n\n|Two.\n\n|Three.',
            'Two.\n\nThree.', '||Two.\n\n|Three.'),
        ('words that came only with the end', 'I look.|',
            'I looked.\n\nLow at six.', 'I looked.\n\n|Low at six.'),
        ('one after the last word', 'One.|', 'One and two.', '|One and two.'),
        ('a paragraph taken out before it', 'One.\n\nTwo.\n\nThree| here.\n\nFour.',
            'Uno.\n\nTres!\n\nFour.', 'Uno.\n\n|Tres!\n\nFour.'),
        ('half an emoji', 'Low 🌊| six', 'Low 🌋 seven', '|Low 🌋 seven'),
        ('nothing left', 'One. |Two.', '', '|'),
      ]) {
        final places = <int>[];
        for (final part in before.split('|')) {
          places.add((places.lastOrNull ?? 0) + part.length);
        }
        final corrected = withCorrectedText(
          _answer().copyWith(
            content: before.replaceAll('|', ''),
            metadata: withHermesThoughts(null, [
              for (final at in places.take(places.length - 1))
                (at: at, text: 'Weigh.'),
            ]),
          ),
          after,
        );
        check(because: name, corrected.content).equals(after);
        final marked = StringBuffer();
        var from = 0;
        for (final thought in hermesThoughtsOf(corrected.metadata)) {
          marked
            ..write(after.substring(from, thought.at))
            ..write('|');
          from = thought.at;
        }
        marked.write(after.substring(from));
        check(because: name, marked.toString()).equals(shown);
      }
    });

    test('stands where a paragraph begins, and outside code', () {
      const code = '```python\nx = 1\n\ny = 2\n```';
      for (final (name, text, settled, streamed) in [
        ('at a paragraph', 'So.^\n\nLow at six.', 'So.\n\n|Low at six.', true),
        ('in a paragraph', 'So. ^It is.\n\nLow.', 'So. It is.\n\n|Low.', true),
        ('in the last', 'So. ^It is.', 'So. It is.|', false),
        ('before code', 'So:^\n\n$code', 'So:\n\n|$code', true),
        ('in code', 'So:\n\n${code.replaceFirst('\ny', '^\ny')}\n\nLow.',
            'So:\n\n$code\n\n|Low.', true),
        ('in code that never ends', 'So.\n\n```\nx = ^1', 'So.\n\n|```\nx = 1', false),
        ('in code by indentation', 'So:\n\n    x = 1^\n\n    y = 2\n\nLow.',
            'So:\n\n    x = 1\n\n    y = 2\n\n|Low.', true),
        ('in a list with code', '- So:\n\n  ```\n  x^\n  ```\n\nLow.',
            '- So:\n\n  ```\n  x\n  ```\n\n|Low.', true),
      ]) {
        final written = text.replaceFirst('^', '');
        final metadata = withHermesThoughts(null, [
          (at: text.indexOf('^'), text: 'Weigh it.'),
        ]);
        String shown({required bool streaming}) => answerWithThoughts(
          written,
          shown: true,
          chatId: chat,
          model: null,
          metadata: metadata,
          streaming: streaming,
        ).replaceAll(RegExp(r'\n*<details.*?</details>\n*', dotAll: true), '|');
        String joined(String text) => text.replaceAll(RegExp(r'\n*\|\n*'), '|');
        check(because: name, shown(streaming: false)).equals(joined(settled));
        check(because: name, shown(streaming: true))
            .equals(streamed ? joined(settled) : written);
      }
    });

    test('is not in the words alone, which are as Hermes wrote them', () {
      const written = 'I look it up.They leave at six.\n```dart\nmain();\n```';
      final message = _answer().copyWith(
        content: written,
        versions: const [],
        metadata: withHermesThoughts(null, [
          (at: 0, text: 'Tides. ' * 1000),
          (at: 13, text: 'It is after five.'),
          (at: 34, text: 'In the fence.'),
        ]),
      );
      final words = withWordsAlone(message, chat).content;
      check(words).equals(written);
      check(messageCopyText([words])).contains('```dart\nmain();\n```');
      check(notificationPreviewText(words))
          .equals('I look it up.They leave at six.');
    });

    // Odd texts, the same ones each time.
    test('stands in no code block and changes no word, wherever it came', () {
      final random = Random(3110);
      const pieces = [
        '```', '```dart', '````', '~~~', '~~~~ x', '``', '`', ' ```', '    ```',
        'x ```', '```a`b', '- ```', '\n', '\n', '\n', '\n\n', ' ', 'Low', 'tide',
        'at six.', '🌊', 'don’t', 'x = 1',
      ];
      String odd() => [
        for (var i = random.nextInt(14); i >= 0; i--)
          pieces[random.nextInt(pieces.length)],
      ].join();
      String bare(String text) => text.replaceAll(RegExp(r'\s'), '');
      List<String> code(String text) {
        final lines = text.split('\n');
        return [
          for (final it in fencedCodeBlocks(lines))
            lines.sublist(it.first, it.last + 1).join('\n').trimRight(),
        ];
      }

      for (var round = 0; round < 6000; round++) {
        final text = odd();
        final places = [
          for (var i = random.nextInt(3); i >= 0; i--)
            random.nextInt(text.length + 1),
        ]..sort();
        var message = _answer().copyWith(
          content: text,
          versions: const [],
          metadata: withHermesThoughts(null, [
            for (final at in places) (at: at, text: 'Weigh it.'),
          ]),
        );
        if (round.isOdd) message = withCorrectedText(message, odd());
        final written = message.content;
        final because = '$round ${jsonEncode(written)} '
            '${hermesThoughtsOf(message.metadata).map((it) => it.at)}';
        check(because: because, withWordsAlone(message, chat).content)
            .equals(written);
        for (final streaming in [false, true]) {
          final shown = answerWithThoughts(
            written,
            shown: true,
            chatId: chat,
            model: null,
            metadata: message.metadata,
            streaming: streaming,
          );
          final lines = shown.split('\n');
          final fenced = fencedCodeLines(lines);
          final thoughts = [
            for (final (index, line) in lines.indexed)
              if (line.contains('<details')) index,
          ];
          if (!streaming) {
            check(because: because, thoughts).length.equals(places.length);
          }
          // Before each: nothing, or an empty line. After it as well.
          check(because: because, [
            for (final index in thoughts)
              if (fenced[index] ||
                  !lines[index].startsWith('<details') ||
                  index > 0 && lines[index - 1].isNotEmpty)
                index,
          ]).isEmpty();
          final without = shown.replaceAll(
            RegExp(r'<details.*?</details>', dotAll: true),
            '',
          );
          check(because: because, bare(without)).equals(bare(written));
          check(because: because, code(without)).deepEquals(code(written));
        }
      }
    });

    test('cut short with the stream, moves with the text the run ended '
        'with', () async {
      var message = _answer().copyWith(content: '');
      await dispatchHermesRun(
        service: _CutRun(const [
          HermesTokenDelta('Low at fiv'),
          HermesReasoningDelta('Read it again.'),
        ], 'Low at six.'),
        registry: HermesRunRegistry(),
        assistantMessageId: 'a',
        input: 'When is low tide?',
        recoveryPollInterval: Duration.zero,
        streamResumeDelay: Duration.zero,
        appendContent: (text) =>
            message = message.copyWith(content: '${message.content}$text'),
        replaceContent: (text) => message = withCorrectedText(message, text),
        appendStatus: (_) {},
        updateMessage: (update) => message = update(message),
        // Who waits for that can be gone: the run goes on.
        onTurnAccepted: () => throw StateError('gone'),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(message.content).equals('Low at six.');
      check(hermesThoughtsOf(message.metadata))
          .deepEquals([(at: 0, text: 'Read it again.')]);
    });

    test('is cut between characters, and never through a secret', () {
      const limit = kMaxHermesThoughtCharacters;
      const secret = 'key-heron-9';
      for (final (name, text, end) in [
        ('an emoji at the limit', '${'a' * (limit - 1)}🌊 more', 'a'),
        ('an emoji before it', '${'a' * (limit - 2)}🌊 more', '🌊'),
        for (var before = 1; before < secret.length; before++)
          (
            'a secret with $before before it',
            '${'a' * (limit - before)}$secret more',
            null,
          ),
      ]) {
        var message = _answer();
        final recorder = HermesThoughtRecorder(
          sensitiveValues: const [secret],
          updateMessage: (update) => message = update(message),
        );
        // In pieces, as it streams, and one more once it is full.
        final near = limit - 20;
        recorder.think(text.substring(0, near));
        for (final rune in text.substring(near).runes) {
          recorder.think(String.fromCharCode(rune));
        }
        recorder
          ..think('!')
          ..settle();
        for (final safe in [
          safeHermesThought(text, const [secret])!,
          hermesThoughtsOf(message.metadata).single.text,
        ]) {
          check(because: name, safe.length).isLessOrEqual(limit);
          check(because: name, safe.length).isGreaterThan(limit - 40);
          // Half a character does not survive this.
          check(because: name, utf8.decode(utf8.encode(safe)) == safe).isTrue();
          check(because: name, safe.contains('key-')).isFalse();
          check(because: name, safe.contains('ke')).isFalse();
          if (end != null) check(because: name, safe.endsWith(end)).isTrue();
        }
        // The answer has all the thinking it keeps.
        recorder
          ..wrote('Low at six.')
          ..think('more')
          ..settle();
        check(
          because: name,
          hermesThoughtsOf(message.metadata)
              .fold(0, (sum, thought) => sum + thought.text.length),
        ).isLessOrEqual(limit);
      }
    });

    test('that Hermes hides stays in the message, but not in its words', () {
      final message = joined();
      final shown = withThoughts(message, 'local:hermes_s1', shown: false);
      check(shown.content).equals('I look it up.\n\nThey leave at 18:10.');
      check(hermesThoughtsOf(shown.metadata)).isNotEmpty();
    });

    test('of another backend is not looked for', () {
      check(withThoughts(joined(), 'chat-1', shown: true).content)
          .equals('I look it up.\n\nThey leave at 18:10.');
    });
  });

  test('a question stays as it was typed', () {
    final question = _answer(role: 'user');
    check(withThoughts(question, 'local:hermes_s1', shown: true)).identicalTo(question);
  });
}
