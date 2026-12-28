import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_core/models/chat_message.dart';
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

void main() {
  test("only Hermes's answers read otherwise, their versions too", () {
    for (final (chat, model, hermes) in [
      ('local:hermes_s1', 'demo-large', true),
      ('chat-1', 'hermes:agent:default', true),
      ('chat-1', 'demo-large', false),
      (null, null, false),
    ]) {
      final message = _answer(model: model);
      final shown = withShownText(message, chat);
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
      final (:content, :thoughts) = joinHermesSteps(steps);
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
      final shown = withShownText(message, chat);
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
      String shown(String text) => shownAnswerText(
        text,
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

    test('of another backend is not looked for', () {
      check(withShownText(joined(), 'chat-1').content)
          .equals('I look it up.\n\nThey leave at 18:10.');
    });
  });

  test('a question stays as it was typed', () {
    final question = _answer(role: 'user');
    check(withShownText(question, 'local:hermes_s1')).identicalTo(question);
  });
}
