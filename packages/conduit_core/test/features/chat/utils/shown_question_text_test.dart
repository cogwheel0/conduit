import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_mentions.dart';
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:test/test.dart';

void main() {
  final cases = (jsonDecode(
    File('test/fixtures/question_mentions.json').readAsStringSync(),
  ) as List).cast<Map<String, dynamic>>();
  for (final c in cases) {
    test('a sent message shows ${c['name']}', () {
      // Said once in the file, as it is long.
      final times = c['times'] as int? ?? 1;
      check(shownQuestionText((c['sent'] as String) * times))
          .equals((c['shown'] as String) * times);
    });
  }

  test('an edit of the shown text keeps the names it does not touch', () {
    const sent = r'Ask <@M:tide|Tide> to <$sk1|Tidy> it';
    for (final (edited, after) in [
      (r'Ask @Tide to $Tidy it', sent),
      (
        r'Now ask @Tide to $Tidy it',
        r'Now ask <@M:tide|Tide> to <$sk1|Tidy> it',
      ),
      (r'Ask @Tide to $Tidy it, please', '$sent, please'),
      (r'Ask @Tid to $Tidy it', r'Ask @Tid to <$sk1|Tidy> it'),
      (r'Ask $Tidy it', r'Ask <$sk1|Tidy> it'),
      // Two edits with names between them.
      (
        r'Now ask @Tide to $Tidy it, please',
        r'Now ask <@M:tide|Tide> to <$sk1|Tidy> it, please',
      ),
      (r'Tell @Tide to $Tidy this', r'Tell <@M:tide|Tide> to <$sk1|Tidy> this'),
      (r'Tell @Tide to tidy this', 'Tell <@M:tide|Tide> to tidy this'),
      (r'Tell @Tides to $Tidy this', r'Tell @Tides to <$sk1|Tidy> this'),
      (r'$Tidy it, @Tide', r'<$sk1|Tidy> it, @Tide'),
      ('Ask nobody', 'Ask nobody'),
      // From a page that edits the text as it is stored.
      ('Ask <@M:tide|Tide> now', 'Ask <@M:tide|Tide> now'),
    ]) {
      check(
        because: edited,
        withEditedQuestionText(sent, edited),
      ).equals(after);
    }
    check(withEditedQuestionText('a < b', 'a < c')).equals('a < c');
    // One name within another, one typed as well as picked, one picked twice.
    final pasted = '@Tide ' * 10000;
    for (final (sent, edited, after) in [
      (
        '<@M:g|GPT> or <@M:g4|GPT-4> now',
        'So @GPT or @GPT-4 then',
        'So <@M:g|GPT> or <@M:g4|GPT-4> then',
      ),
      (
        '@Tide and <@M:tide|Tide> now',
        'So @Tide and @Tide then',
        'So @Tide and <@M:tide|Tide> then',
      ),
      (
        'Ask <@M:t|Tide> bell or <@M:tb|Tide bell> now',
        'Ask @Tide bell or @Tide bell now, please',
        'Ask <@M:t|Tide> bell or <@M:tb|Tide bell> now, please',
      ),
      (
        'Ask <@M:t|Tide> bell or <@M:tb|Tide bell> now',
        'So ask @Tide bell or @Tide bell then',
        'So ask <@M:t|Tide> bell or <@M:tb|Tide bell> then',
      ),
      (
        'a <@M:a|A @B> <@M:b|B> c',
        'x @A @B @B y',
        'x <@M:a|A @B> <@M:b|B> y',
      ),
      (
        'a <@M:tide|Tide> c',
        'x @Tides and @Tide y',
        'x @Tides and <@M:tide|Tide> y',
      ),
      // Too much to compare: taken as it is.
      ('a <@M:tide|Tide> $pasted now', 'So $pasted then', 'So $pasted then'),
      (
        'a <@M:tide|Tide> b <@M:tide|Tide> c',
        'x b @Tide y',
        'x b <@M:tide|Tide> y',
      ),
    ]) {
      check(because: edited, withEditedQuestionText(sent, edited)).equals(after);
    }
  });

  test('what the message box writes reads as it was picked', () {
    const typed = r'ask @GPT-4 and $Tidy it';
    final sent =
        (ComposerMentionTracker()
              ..add(4, 10, id: 'gpt-4', label: 'GPT-4')
              ..add(
                15,
                20,
                id: 'sk1',
                label: 'Tidy',
                kind: ComposerMentionKind.skill,
              ))
            .toWireFormat(typed);
    check(sent).not((it) => it.equals(typed));
    check(shownQuestionText(sent)).equals(typed);
  });
}
