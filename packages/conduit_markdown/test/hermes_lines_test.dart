import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

const _choice =
    '::choice{id="m" title="Which model should run it?" '
    'options="Qwen 30B|Qwen 70B|Claude=claude"}';
const _read =
    '**Which model should run it?**\n\n- Qwen 30B\n- Qwen 70B\n- Claude';

const _cases = {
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
  '::preview{file="a`b.html"}': '`` a`b.html ``',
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
  '`::confirm{title="Go?"}`': null,
  '```\n::confirm{title="Go?"}\n```': null,
  '- item\n\n      ::confirm{title="Go?"}': null,
  '<think>I could ask ::confirm{title="Go?"}</think>Done.': null,
};

void main() {
  for (final MapEntry(key: text, value: read) in _cases.entries) {
    test(read == null ? 'stays: $text' : 'reads: $text', () {
      expect(readableHermesLines(text), read ?? text);
      // With more after it, it reads the same while the answer is written.
      final more = '$text\n\nSo.';
      expect(
        readableHermesLines(more, streaming: true),
        readableHermesLines(more),
      );
    });
  }

  test('no half line shows while an answer is written, and none is lost', () {
    const text =
        'Two things: a::b first.\n\n$_choice\n\nThen `::confirm{` too.';
    var shown = '';
    for (var end = 0; end <= text.length; end++) {
      final now = readableHermesLines(text.substring(0, end), streaming: true);
      expect(now.replaceAll('`::', ''), isNot(contains(' ::')), reason: now);
      expect(now, isNot(contains('::c{')));
      expect(now, isNot(contains('options=')), reason: now);
      // What was there stays: the answer only grows, but for the space at its
      // end.
      expect(now, startsWith(shown.trimRight()), reason: now);
      shown = now;
    }
    expect(
      shown,
      'Two things: a::b first.\n\n$_read\n\nThen `::confirm{` too.',
    );
  });

  test('a line that never closes shows as written once it is too long', () {
    final text = '::choice{title="${'a ' * 1200}';
    expect(readableHermesLines(text.substring(0, 1000), streaming: true), '');
    expect(readableHermesLines(text, streaming: true), text);
    expect(
      readableHermesLines(text.substring(0, 1000)),
      text.substring(0, 1000),
    );
  });
}
