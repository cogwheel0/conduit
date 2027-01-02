import 'package:checks/checks.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

const _choice =
    '::choice{id="m" title="Which model should run it?" '
    'options="Qwen 30B|Qwen 70B|Claude=claude"}';
const _read =
    '**Which model should run it?**\n\n- Qwen 30B\n- Qwen 70B\n- Claude';

final _cases = {
  // What reads otherwise.
  _choice: _read,
  "::multiselect{title='Restart?' description='Pick any.' options='api|db'}":
      '**Restart?**\n\nPick any.\n\n- api\n- db',
  '::confirm{id="gw" title="Restart it?" description="For 5 s." danger="true"}':
      '**Restart it?**\n\nFor 5 s.',
  '::preview{file="/work/tide chart.html" height="480"}': '`tide chart.html`',
  'Before.\n$_choice\nAfter.': 'Before.\n\n$_read\n\nAfter.',
  'Before.\n\n$_choice\n\n\nAfter.': 'Before.\n\n$_read\n\n\nAfter.',
  'Tell me: $_choice then we go on.': 'Tell me:\n\n$_read\n\nthen we go on.',
  '$_choice\n$_choice': '$_read\n\n$_read',
  '$_choice$_choice': '$_read\n\n$_read',
  '> Asked:\n> ::choice{title="Go?" options="Yes|No"}\n> Now.':
      '> Asked:\n>\n> **Go?**\n>\n> - Yes\n> - No\n>\n> Now.',
  '1. ::choice{title="Go?" options="Yes|No"}\n2. Next':
      '1. **Go?**\n\n   - Yes\n   - No\n\n2. Next',
  '> ::confirm{title="Go?"}\n> ::choice{title="When?" options="Now|Later"}':
      '> **Go?**\n>\n> **When?**\n>\n> - Now\n> - Later',
  '> ::confirm{title="Go?"} ::choice{title="When?" options="Now|Later"}':
      '> **Go?**\n>\n> **When?**\n>\n> - Now\n> - Later',
  '1. ::confirm{title="Go?"} ::choice{title="When?" options="Now|Later"}':
      '1. **Go?**\n\n   **When?**\n\n   - Now\n   - Later',
  '::form{title="a { b"}\n::confirm{title="Go?"}':
      '::form{title="a { b"}\n\n**Go?**',
  'Write `a ::form{` first.\n$_choice': 'Write `a ::form{` first.\n\n$_read',
  // What went on in its line begins no block.
  for (final words in [
    '~~~ and more',
    '~~~a~~',
    '``` and more',
    '```a``b',
    '- and more',
    '# and more',
    '> and more',
    '2. and more',
    '---',
    '***',
    '_ _ _',
    '<div>and</div> more',
    '[more]: https://tides.example',
  ])
    '::confirm{title="Go?"} $words': '**Go?**\n\n\u200B$words',
  // Nor does this, as it is.
  for (final words in ['-5 degrees', '*and* more', '_and_ more', '***and***'])
    '::confirm{title="Go?"} $words': '**Go?**\n\n$words',
  // Its words are words, and no markup of their own.
  '::choice{title="Use a_b, *or* _c_?" options="# one|2. two|`x`|a = b=v"}':
      r'**Use a_b, \*or\* \_c\_?**'
      '\n\n'
      r'- \# one'
      '\n'
      r'- 2\. two'
      '\n'
      r'- \`x\`'
      '\n- a = b',
  '::preview{file="a``b.html"}': r'a\`\`b.html',
  // What stays as it was written.
  '::choice{options="Yes|No"}': null,
  '::choice{title="Go?" options="Yes|No" min="2"}': null,
  '::choice{title=Go options="Yes|No"}': null,
  '::choice{title="Go?" options="Yes|No"': null,
  '::choice{title="Go {now}?" options="Yes|No"}': null,
  '::choice': null,
  '::form{title="Deploy" q1="Where?"}': null,
  '::status{title="Deploying"}': null,
  '::richui{id="card-7"}': null,
  '::preview{url="https://example.com"}': null,
  'std::choice{title="Go?"} and a::b': null,
  '| a | ::choice{title="Go?"} |\n|---|---|': null,
  '::confirm{title="Go?"} | yes\n---|---': null,
  '''::form{description="Read ::confirm{title='Go?'}"}''': null,
  '''::form{description="Read ::confirm{title='Go?'}''': null,
  '''::choice{title="Say ::confirm{title='Go?'}" options="Yes|No"}''': null,
  '`::confirm{title="Go?"}`': null,
  '```\n::confirm{title="Go?"}\n```': null,
  '- item\n\n      ::confirm{title="Go?"}': null,
  '<think>I could ask ::confirm{title="Go?"}</think>Done.': null,
};

/// The answers a tap can give, null for a text that offers none; after a `!`,
/// where a yes does harm, and after a `+`, where it takes several.
final _asked = {
  _choice: 'Qwen 30B|Qwen 70B|Claude',
  '::confirm{id="gw" title="Restart it?" danger="true"}': '!',
  '::confirm{title="Go?" danger="false"}': '',
  '::multiselect{title="Which?" options="api|db=2"}': '+api|db',
  '::multiselect{title="Which?"}': null,
  'Before.\n\n$_choice\n\nAfter.': 'Qwen 30B|Qwen 70B|Claude',
  '$_choice\n::preview{file="tides.html"}\n::status{title="Waiting"}':
      'Qwen 30B|Qwen 70B|Claude',
  'Write `::confirm{title="Go?"}` or:\n::confirm{title="Now?"}': '',
  '<think>::confirm{title="Go?"}</think>\n::confirm{title="Now?"}': '',
  'No question.': null,
  // Two questions, or one only a widget can ask.
  '$_choice\n$_choice': null,
  '$_choice\n::form{title="Deploy" q1="Where?"}': null,
  '::multiselect{title="Which?" options="api|db"}\n::confirm{title="Go?"}':
      null,
  // It doesn't read as a question.
  '::choice{title="Which?"}': null,
  '::choice{title="Go?" options="Yes|No" min="2"}': null,
  '`::confirm{title="Go?"}`': null,
  '| a | ::confirm{title="Go?"} |\n|---|---|': null,
  '''::note{text="Read ::confirm{title='Go?'}"}''': null,
  '::confirm{title="Go': null,
};

void main() {
  for (final MapEntry(key: text, value: answers) in _asked.entries) {
    test('${answers == null ? 'offers nothing' : 'can be answered'}: $text', () {
      final question = hermesLineQuestion(text);
      check(
        question == null
            ? null
            : '${question.danger ? '!' : ''}${question.several ? '+' : ''}'
                  '${question.options.join('|')}',
      ).equals(answers);
    });
  }

  test('an answer that ends with such a line asks, whatever it offers', () {
    for (final (text, asks) in [
      ('At six.\n\n::confirm{title="Go out then"}\n', true),
      (_choice, true),
      ('::multiselect{title="Which piers" options="North|South"}', true),
      ('::form{title="Trip" q1="Which pier"}', true),
      ('$_choice\n\nSay so if you need more.', false),
      ('::preview{file="tides.html"}', false),
      ('Write `::confirm{title="Go?"}`', false),
      ('```\n::confirm{title="Go?"}\n```', false),
      ('<think>::confirm{title="Go?"}</think>', false),
      ('| Pier | Ask |\n|---|---|\n| North | ::confirm{title="Go?"}', false),
      ('''::note{text="Read ::confirm{title='Go?'}''', false),
      ('''Read "::note{a}" first.\n::confirm{title="Go?"}''', true),
      ('At six.', false),
    ]) {
      check(because: text, endsWithHermesQuestion(text)).equals(asks);
    }
  });

  for (final MapEntry(key: text, value: read) in _cases.entries) {
    test(read == null ? 'stays: $text' : 'reads: $text', () {
      check(readableHermesLines(text)).equals(read ?? text);
      // With more after it, it reads the same while the answer is written.
      final more = '$text\n\nSo.';
      check(readableHermesLines(more, streaming: true))
          .equals(readableHermesLines(more));
    });
  }

  test('what went on in its line reads as in the middle of a sentence', () {
    String drawn(String text) => md
        .renderToHtml(
          md.Document(
            extensionSet: conduitGitHubWebExtensionSet,
            encodeHtml: false,
          ).parse(text),
        )
        .replaceAll('\u200B', '');
    for (final words in [
      '~~~ and more',
      '~~~a~~',
      '``` and more',
      '```a``b',
      '- and more',
      '# and more',
      '> and more',
      '2. and more',
      '---',
      '* * *',
      '___',
      '<div>and</div> more',
      '[more]: https://tides.example',
      '_and_ **more**',
    ]) {
      check(
        because: words,
        drawn(readableHermesLines('::confirm{title="Go?"} $words')),
      ).equals(drawn('**Go?**\n\nSo $words').replaceFirst('<p>So ', '<p>'));
    }
  });

  test('no half line shows while an answer is written, and none is lost', () {
    const text =
        'Two things: a::b first.\n\n$_choice\n\nThen `::confirm{` too.';
    var shown = '';
    for (var end = 0; end <= text.length; end++) {
      final now = readableHermesLines(text.substring(0, end), streaming: true);
      check(now.replaceAll('`::', '').contains(' ::'), because: now).isFalse();
      check(now.contains('::c{')).isFalse();
      check(now.contains('options='), because: now).isFalse();
      // What was there stays: the answer only grows, but for the space at its
      // end.
      check(now).startsWith(shown.trimRight());
      shown = now;
    }
    check(shown)
        .equals('Two things: a::b first.\n\n$_read\n\nThen `::confirm{` too.');

    // One that begins inside another line is a part of that line's words.
    const form = '''So:\n\n::form{description="Read ::confirm{title='Go?'}"}''';
    for (var end = form.indexOf('{'); end <= form.length; end++) {
      final half = form.substring(0, end);
      check(readableHermesLines(half, streaming: true)).equals(half);
    }
  });

  test('a line that never closes shows as written once it is too long', () {
    final text = '::choice{title="${'a ' * 1200}';
    final half = text.substring(0, 1000);
    check(readableHermesLines(half, streaming: true)).isEmpty();
    check(readableHermesLines(text, streaming: true)).equals(text);
    check(readableHermesLines(half)).equals(half);
  });
}
