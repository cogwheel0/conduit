import 'dart:math';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

/// Guards the extraction itself.
///
/// The parsers' detailed behaviour is covered by the Flutter app's suite,
/// which still exercises them through the renderer. What is new — and what
/// these check — is that they work standalone: no Flutter binding, no
/// `dart:io`, nothing that the desktop renderer cannot provide.
void main() {
  group('preprocessor', () {
    test('normalizes without a Flutter binding', () {
      // The point is that this runs at all under plain `dart test`. Before
      // the extraction these lived under lib/shared/widgets and could only
      // be exercised with flutter_test.
      expect(ConduitMarkdownPreprocessor.normalize(''), isEmpty);
      final normalized = ConduitMarkdownPreprocessor.normalize('**bold**');
      expect(normalized, contains('bold'));
    });

    test('strips link reference definitions', () {
      final stripped =
          ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(
            'text\n\n[ref]: https://example.com\n',
          );
      expect(stripped, isNot(contains('https://example.com')));
      expect(stripped, contains('text'));
    });

    test('a definition is hidden only where the parser reads one', () {
      for (final (definition, read) in [
        ('[m]: https://a.example/x', true),
        ('[m]: https://a.example/a(b)c (tide)', true),
        ('[m]: <https://a.example/x> "tide"', true),
        ('[m]: #', true),
        ('[m]: https://a.example/a(b', false),
        ('[m]: https://a.example/a)b', false),
        ('[m]: https://a.example/x (a (b)', false),
        ('[m]: <https://a.example/x>"tide"', false),
        ('[${'l' * 999}]: https://a.example/x', true),
        ('[${'l' * 1000}]: https://a.example/x', false),
      ]) {
        final text = 'Tide.\n\n$definition';
        final document = md.Document(extensionSet: md.ExtensionSet.gitHubWeb)
          ..parse(text);
        expect(document.linkReferences.isNotEmpty, read, reason: definition);
        for (final (name, shown) in [
          (
            'the text',
            ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(text),
          ),
          ('its pictures', picturesByName(text, hidesUnused: true).trimRight()),
        ]) {
          expect(shown, read ? 'Tide.' : text, reason: '$name, $definition');
        }
      }
      // A name with code is as long as it was written.
      final code = 'Tide.\n\n[${List.filled(60, '`x`').join(' ')}]: /x';
      expect(
        ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(code),
        'Tide.',
      );
      expect(
        ConduitMarkdownPreprocessor.replyToSpeak(code, growing: false).trim(),
        'Tide.',
      );
      // The line under it is a title or else text.
      for (final (under, left) in [
        ('"tide"', 'Tide.'),
        ('(a (b)', 'Tide.\n\n(a (b)'),
        ('"tide" b', 'Tide.\n\n"tide" b'),
      ]) {
        final text = 'Tide.\n\n[a]: /x\n$under';
        expect(
          picturesByName(text, hidesUnused: true).trimRight(),
          left,
          reason: under,
        );
      }
      // What isn't one is text, and what is right under it, too.
      const log =
          'Tide.\n\n[a]: https://a.example/a(b\n[c]: https://a.example/x';
      expect(
        ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(log),
        log,
      );
    });

    test('a definition ends where the parser stops, also in code', () {
      const written = 'See it.\n\n[a]: /x "`b\nc`"\n\n[b]: /y\n\nBye.';
      for (final (text, shown) in [
        // It reads an address and no code here: the second line is text.
        ('[a]: /x`code\nmore`', null),
        ('Hi.\n\n[a]: /x`b\nc\nd`', null),
        // A title and a name can go on, but not over an empty line.
        (written, 'See it.\n\nBye.'),
        ('See it.\n\n[a `b\nc`]: /x\n\n[b]: /y\n\nBye.', 'See it.\n\nBye.'),
        ('[a]: /x "```\n\n```"\n\n[b]: /y', '[a]: /x "```\n\n```"'),
      ]) {
        expect(
          ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(text),
          shown ?? text,
          reason: text,
        );
      }
      expect(
        ConduitMarkdownPreprocessor.replyToSpeak(
          '[a]: /x`code\nmore`',
          growing: false,
        ),
        contains('more`'),
      );
      // A pipe's marker goes, though it stands under a paragraph.
      expect(
        picturesByName(
          'Hi.\n[x:v2:reasoning:AB]: #\n\nBye.\n\n[a]: /x\n',
          hidesUnused: true,
        ).trim(),
        'Hi.\n\nBye.',
      );
      expect(
        ConduitMarkdownPreprocessor.replyToSpeak(written, growing: false),
        isNot(contains('/x')),
      );
      // Without its first line, this quote would hide its last one.
      const quoted = '> [a]: /x\n"b" c\n> [d]: /y';
      expect(picturesByName(quoted, hidesUnused: true), quoted);
    });

    test('a definition stays between blocks that would be one without it', () {
      for (final (above, below, stays) in [
        ('1. a', '3. b', true),
        ('- a', '- b', true),
        ('- a', '* b', false),
        ('- a', '  b', true),
        ('- a', '  c\n\n    [d]: /y', true),
        ('    a', '    b', true),
        ('- a', 'b', false),
        ('a', '- b', false),
        ('> a', '> b', false),
        ('> - a', '> - b', false),
        ('| a |\n|---|\n| b |', '| c |', false),
        ('<details>\nx\n</details>', '<details>\ny\n</details>', false),
      ]) {
        for (final definition in ['[m]: /m', '[m]: /m\n[n]: /n "t"']) {
          final text = '$above\n\n$definition\n\n$below';
          final named = picturesByName(
            '$text\n\nz\n\n[o]: /o',
            hidesUnused: true,
          );
          expect(
            named.contains(']: /m') || named.contains(']: /n'),
            stays,
            reason: text,
          );
          // What is around it draws the same, and another elsewhere goes.
          expect(_drawn(named), _drawn('$text\n\nz'), reason: text);
          expect(named, isNot(contains('[o]:')), reason: text);
        }
      }
      const parted = '- a\n\n> [b]: /x\n\n  c\n\n    [d]: /y';
      expect(picturesByName(parted, hidesUnused: true), parted);
    });

    test('no words of a text pass for a place it is read with', () {
      final before = placeNumbers;
      addTearDown(() => placeNumbers = before);
      for (final number in ['0', '999', '99999999999999999999']) {
        for (final (words, kept) in [
          ('[x](place-7:$number;)', null),
          ('![x](place-7:$number;)', '*x*'),
          ('place-7:$number; and place-7:$number', null),
          ('place&#45;7:$number;', null),
          ('`place-7:$number;`', null),
          ('    place-7:$number;', null),
        ]) {
          // The text has the first number that is drawn; a picture is gone then.
          final drawn = _Drawn([7, 8, 7, 8]);
          placeNumbers = drawn;
          expect(
            picturesByName(
              '$words\n\n[m]: /m\n',
              hidesUnused: true,
            ).trimRight(),
            kept ?? words,
            reason: words,
          );
          expect(drawn.left, kept == null ? 2 : 3, reason: words);
        }
      }
    });

    test('pictures by name read a text twice at most, however many definitions '
        'it has', () {
      for (final (name, written) in <(String, String Function(int))>[
        ('none used', (i) => '[n$i]: /x$i "t"\n'),
        ('between words', (i) => 'Word $i.\n\n[n$i]: /x$i\n\n'),
        ('used by a link', (i) => 'See [n$i].\n\n[n$i]: /x$i\n\n'),
        (
          'in code, and one beside it',
          (i) => '`a`\n\n    [n$i]: /x$i\n\n[m$i]: /y\n\n',
        ),
        ('in a quote', (i) => '> [n$i]: /x$i\n\n'),
      ]) {
        for (final many in [20, 400]) {
          final text = [for (var i = 0; i < many; i++) written(i)].join();
          charactersRead = 0;
          picturesByName(text, hidesUnused: true);
          // The places it is read with are a little longer than the addresses.
          expect(
            charactersRead,
            lessThan(3 * text.length),
            reason: '$name, $many',
          );
        }
      }
    });

    test('leaves a tag as it is written in code whose fence is mended', () {
      const example =
          '<details type="tool_calls" name="t" result="a>b\nc">\n'
          '<summary>x</summary>\n</details>';
      const other = '<details type="tool_calls" name="t" result="a>\n```\nb">';
      const thinking =
          '<details type="reasoning" done="true">\n<summary>T</summary>';
      for (final (written, mended) in [
        (
          'See:\n\n    ```html\n$example\n    ```\nSo.',
          'See:\n\n```html\n$example\n```\nSo.',
        ),
        (
          'See this:```\n$example\n```\nSo.',
          'See this:\n```\n$example\n```\nSo.',
        ),
        ('```\n$other\n```\n$example', '```\n$other\n```\n$example\n```'),
        // A section after one never closed isn't in it.
        (
          '$thinking\n```sh\nls\n$example\n</details>',
          '$thinking\n```sh\nls\n```\n${example.replaceFirst('>b\nc', '&gt;b&#10;c')}\n</details>',
        ),
      ]) {
        expect(
          ConduitMarkdownPreprocessor.normalize(written),
          mended,
          reason: written,
        );
      }
    });

    test('leaves a footnote where it is, also one shaped like a link reference '
        'definition', () {
      for (final (written, kept) in [
        ('Open.[^1]\n\n[^1]: Mostly', null),
        ('Open.[^1]\n\n[^1]: Except\n    on Sunday.\n\nBye.', null),
        ('Open.[^a]\n\n[^a]: https://a.example/hours', null),
        ('Open.\n\n[^1]: Except on Sunday.', null),
        // Not a footnote's name.
        (
          'See it.\n\n[^my link]: https://a.example/x\n\nBye.',
          'See it.\n\nBye.',
        ),
        ('See it.\n\n[1]: https://a.example/x\n\nBye.', 'See it.\n\nBye.'),
        // As before: under other words it is text.
        ('Then:\n[Alice]: hello\n[^1]: Bob', null),
      ]) {
        expect(
          ConduitMarkdownPreprocessor.normalize(written),
          kept ?? written,
          reason: written,
        );
      }
    });
  });

  group('citations', () {
    test('extracts source ids from bracket runs', () {
      expect(CitationParser.extractSourceIds('see [1] and [2,3]'), [1, 2, 3]);
    });

    test('returns nothing when there are no citations', () {
      expect(CitationParser.extractSourceIds('plain text'), isEmpty);
    });

    test('cites numbers outside code and link text, as Open WebUI reads '
        'them', () {
      expect(
        CitationParser.citedNumbers(
          'Tides [2, 5#p3] and `[6]` and [7](https://example.com) and\n'
          '```\nlist[8]\n```\nthe moon [4][1] and ``list[9]``.\n'
          '~~~\nlist[10]\n~~~\n'
          '````\nlist[11]\n```\nstill code while it streams [12]',
        ),
        {2, 5, 4, 1},
      );
    });
  });

  group('reasoning', () {
    test('splits a think block out of surrounding prose', () {
      final segments = ReasoningParser.segments(
        'before<think>why</think>after',
      );
      expect(segments, isNotNull);
      expect(segments!.length, greaterThan(1));
    });

    test('formats durations', () {
      expect(ReasoningParser.formatDuration(65), isNotEmpty);
    });
  });

  group('message segments', () {
    test('tags each segment kind exactly once', () {
      final text = MessageSegment.text('hello');
      expect(text.isText, isTrue);
      expect(text.isTool, isFalse);
      expect(text.isReasoning, isFalse);
    });
  });
}

/// Gives [numbers] in their order.
class _Drawn implements Random {
  _Drawn(this.numbers);

  final List<int> numbers;
  int get left => numbers.length;

  @override
  int nextInt(int max) => numbers.removeAt(0);
  @override
  bool nextBool() => throw UnimplementedError();
  @override
  double nextDouble() => throw UnimplementedError();
}

String _drawn(String text) => md.HtmlRenderer().render(
  md.Document(extensionSet: conduitGitHubWebExtensionSet).parse(text),
);
