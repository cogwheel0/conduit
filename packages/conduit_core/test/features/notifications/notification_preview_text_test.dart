import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show readableHermesLines;
import 'package:test/test.dart';

/// The shared preview-cleaning vectors, found from the repo root or this
/// package.
List<Map<String, dynamic>> _previewCases() {
  var directory = Directory.current;
  while (true) {
    final file = File(
      '${directory.path}/push/test-vectors/preview_cases.json',
    );
    if (file.existsSync()) {
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return (json['cases'] as List).cast<Map<String, dynamic>>();
    }
    final parent = directory.parent;
    if (parent.path == directory.path) {
      throw StateError('push/test-vectors/preview_cases.json not found');
    }
    directory = parent;
  }
}

void main() {
  test('what goes on after a question of Hermes\'s is previewed as it was '
      'written', () {
    for (final words in ['- and more', '2. and more', '# and more']) {
      check(
        notificationPreviewText(
          readableHermesLines('::confirm{title="Go?"} $words'),
        ).replaceAll('\u200B', ''),
      ).equals('Go? $words');
    }
  });

  group('notificationPreviewText matches the server senders', () {
    for (final vector in _previewCases()) {
      test(vector['name'] as String, () {
        check(
          notificationPreviewText(vector['input'] as String),
        ).equals(vector['expected'] as String);
        check(
          pushedChannelPreview(vector['input'] as String),
        ).equals(vector['expected'] as String);
      });
    }
  });

  group('what is drawn otherwise in a chat reads as words:', () {
    for (final (name, text, expected) in [
      (
        'a table',
        'A relaxed plan:\n\n| Day | Morning |\n| :--- | :---: |\n'
            '| Mon | **Market** |\n| Tue | [Museum](https://x.y/a) |\n\nEnjoy!',
        'A relaxed plan: Day, Morning; Mon, Market; Tue, Museum Enjoy!',
      ),
      (
        'a table without outer pipes, right after words',
        'Tides\nHigh | Low\n--- | ---\n9:10 | 15:20\r\nThat is all',
        'Tides High, Low; 9:10, 15:20 That is all',
      ),
      (
        'a table in a quote, with an empty cell, a pipe and a line break in it',
        '> | A | B |\n> |---|---|\n> | | x \\| y |\n> | one<br>two | |',
        'A, B; x | y; one two',
      ),
      (
        'a rule in a quote, and a heading\'s line there',
        '> Tides\n> ===\n> High at nine\n>\n> ---\n> > Low at three\n> > ***',
        'Tides High at nine Low at three',
      ),
      (
        'a heading with a short line under it',
        'Tides\n==\nHigh at nine\n\nWinds\n--\nCalm\n-\nSo far',
        'Tides High at nine Winds Calm So far',
      ),
      (
        'marks that are no line under a heading',
        'Tides are\n\n==\nx == y\n-- so far',
        'Tides are == x == y -- so far',
      ),
      (
        'marks in a quote below a line that is not in it, and the other way',
        'Tides\n> ==\n\n> Winds\n--',
        'Tides == Winds --',
      ),
      (
        'a heading that ends as a quote begins, and one in a quote',
        'High >\n==\nat nine\n\n> Low >\n>--\n> at three',
        'High > at nine Low > at three',
      ),
      (
        'a table that is not finished',
        '| Day | Morning |\n| --- | --- |',
        'Day, Morning',
      ),
      (
        'a table that a heading, a list or a quote ends',
        '| A | B |\n|---|---|\n# Run a | b\n\n| C | D |\n|---|---|\n'
            '- one | two\n\n| E | F |\n|---|---|\n> said | so',
        'A, B Run a | b C, D one | two E, F said | so',
      ),
      (
        'pipes that are no table',
        'Run a | b\nor c | d\nor e || f',
        'Run a | b or c | d or e || f',
      ),
      (
        'a rule and an underlined heading',
        'Plan\n====\n\nOne\n\n---\n\nTwo\n* * *\nThree - four',
        'Plan One Two Three - four',
      ),
      (
        'quotes, headings and boxes in one another',
        '> > Quoted\n> - item\n- [x] done\n1. [ ] open\n### Next',
        'Quoted item done open Next',
      ),
      ('a line break', 'One<br>two<BR />three', 'One two three'),
      (
        'a formula stays',
        r'So $|x| < 1$ and $$a_{1} - b$$ hold',
        r'So $|x| < 1$ and $$a_{1} - b$$ hold',
      ),
    ]) {
      test(name, () => check(notificationPreviewText(text)).equals(expected));
    }
  });

  group('a huge input', () {
    const megabyte = 1000000;
    final pathological = {
      'brackets': '[' * megabyte,
      'images': '![' * (megabyte ~/ 2),
      'link targets': '[a](' * (megabyte ~/ 4),
      'nested targets': '[a](x(' * (megabyte ~/ 6),
      'details': '<details>' * (megabyte ~/ 9),
      'details never closed': '<details ' * (megabyte ~/ 9),
      'sections': '<details>a</details>' * (megabyte ~/ 20),
      'thinking in details': '<details>${'<think>' * (megabyte ~/ 7)}</details>',
      'almost closed': '<think>${'</think ' * (megabyte ~/ 8)}',
      'tags': '<a ' * (megabyte ~/ 3),
      'fences': '\n```' * (megabyte ~/ 4),
      'whitespace': ' ' * megabyte,
      'cells': '|' * megabyte,
      'rows': '|a|\n|-|\n' * (megabyte ~/ 8),
      'quotes': '> ' * (megabyte ~/ 2),
      'rules': '- ' * (megabyte ~/ 2) + 'x',
    };
    for (final MapEntry(key: name, value: text) in pathological.entries) {
      test('of $name is read only at its start', () {
        final cleaned = cleanNotificationText(text);
        check(cleaned).equals(
          cleanNotificationText(
            text.substring(0, 2 * notificationCleanInputLimit),
          ),
        );
        // And the ellipsis: no pattern had more than that to look at.
        check(cleaned.runes.length)
            .isLessOrEqual(notificationCleanInputLimit + 1);
        // Nor does what stands right after come through, where the rest is
        // cleaned to nothing.
        const past = notificationCleanInputLimit + 9;
        final at = text.contains('<') ? text.indexOf('<', past) : past;
        check(cleanNotificationText(text.replaceRange(at, at, ' heron ')))
            .equals(cleaned);
      });
    }

    // Without the cut before them. Where each attempt could run on to the end,
    // this would take hours, not fail.
    test('of unclosed links stays as it is', () {
      for (final pattern in [
        notificationImagePattern,
        notificationLinkPattern,
      ]) {
        for (final name in [
          'brackets',
          'images',
          'link targets',
          'nested targets',
        ]) {
          final text = pathological[name]!;
          check(
            because: '${pattern.pattern} $name',
            text.replaceAll(pattern, '') == text,
          ).isTrue();
        }
      }
    });
  });

  test('only the start of a long text is read', () {
    check(cleanNotificationText('word ' * 2000))
        .equals('${('word ' * 800).trim()}…');
    check(cleanNotificationText('x' * notificationCleanInputLimit))
        .equals('x' * notificationCleanInputLimit);
    // Counted in code points, as the server counts.
    check(cleanNotificationText('🦊' * (notificationCleanInputLimit + 1)))
        .equals('${'🦊' * notificationCleanInputLimit}…');
    // A section is no part of what counts, also one with a `>` in it.
    for (final tag in ['details', 'think', 'THINKING']) {
      final section = '<$tag>${'secret reasoning > ' * 400}</$tag >';
      check(because: tag, cleanNotificationText('First. $section More.'))
          .equals('First. More.');
      check(because: tag, cleanNotificationText('$section$section' * 3))
          .equals('');
      check(
        because: tag,
        cleanNotificationText('$section${'word ' * 2000}$section'),
      ).equals('${('word ' * 800).trim()}…');
      // One that never ends is dropped, never shown.
      check(
        because: tag,
        cleanNotificationText('First. <$tag>${'secret ' * 1000}'),
      ).equals('First.…');
    }
    check(cleanNotificationText('<think>${'secret ' * 1000}')).equals('');
    check(cleanNotificationText('${'word ' * 799}<details${' a' * 1000}'))
        .equals('${('word ' * 799).trim()}…');
    // Below the limit an unclosed tag is just markup, as before.
    check(cleanNotificationText('Use the <details> element.'))
        .equals('Use the element.');
  });

  test('a link target may hold one pair of parentheses', () {
    check(
      cleanNotificationText(
        'See [Bracket](https://en.wikipedia.org/wiki/Bracket_(disambiguation))'
        ' now',
      ),
    ).equals('See Bracket now');
    check(
      cleanNotificationText(
        'A [titled](https://x.y "Title") link and ![](https://x.y/p.png)',
      ),
    ).equals('A titled link and');
  });

  test('a cut never splits a surrogate pair', () {
    final clipped = clipNotificationText('🦊' * 10, 5);
    check(clipped).equals('🦊🦊🦊🦊…');
  });

  test('null and empty text preview as empty', () {
    check(notificationPreviewText(null)).equals('');
    check(notificationPreviewText('   ')).equals('');
  });

  group('NotificationScope', () {
    test('parses and prints every kind', () {
      for (final scope in const <NotificationScope>[
        NotificationScope.openWebUi('acct:1'),
        NotificationScope.hermes('5d3e8c1a'),
        NotificationScope.direct(),
      ]) {
        check(NotificationScope.tryParse(scope.value)).equals(scope);
      }
      check(
        NotificationScope.tryParse('owui:acct:1'),
      ).isA<OpenWebUiNotificationScope>().has(
        (s) => s.accountId,
        'accountId',
      ).equals('acct:1');
    });

    test('rejects anything else', () {
      for (final value in const ['', 'owui:', 'hermes:', 'directly', 'x:1']) {
        check(because: value, NotificationScope.tryParse(value)).isNull();
      }
      check(NotificationScope.tryParse(null)).isNull();
    });

    test('prefixes protocol dedup keys', () {
      check(
        const NotificationScope.openWebUi('a').dedupKey('chat:c:m'),
      ).equals('owui:a|chat:c:m');
      check(
        const NotificationScope.direct().dedupKey('direct:c:m'),
      ).equals('direct|direct:c:m');
    });
  });
}
