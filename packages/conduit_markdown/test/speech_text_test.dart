import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:conduit_markdown/src/spoken_definitions.dart'
    show withoutDefinitions;
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

/// Counts the places at which the parser looks for something.
final class _Places extends md.InlineSyntax {
  _Places() : super(r'(?!)');

  var tried = 0;

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    tried++;
    return false;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;
}

void main() {
  group('getMessageContentParts', () {
    test('merges short sentences the way Open WebUI does', () {
      expect(
        getMessageContentParts('Hi. There. This sentence is long enough.'),
        ['Hi. There. This sentence is long enough.'],
      );
      expect(
        getMessageContentParts(
          'Curious engineers optimize audio boundaries for smoother '
          'conversations. Another sentence follows to verify chunk merging.',
        ),
        hasLength(2),
      );
    });

    test('splits on paragraphs or not at all', () {
      expect(
        getMessageContentParts(
          'First paragraph\n\nSecond paragraph',
          splitOn: speechSplitOnParagraphs,
        ),
        ['First paragraph', 'Second paragraph'],
      );
      expect(getMessageContentParts('One.\nTwo.', splitOn: speechSplitOnNone), [
        'One.\nTwo.',
      ]);
    });

    test('never speaks a reasoning block, even an open one', () {
      expect(
        getMessageContentParts(
          'Checking. <details type="reasoning" done="false">'
          '<summary>Thinking</summary>secret plans',
        ),
        ['Checking.'],
      );
    });
  });

  group('streaming speech at tool boundaries', () {
    const tool =
        '<details type="tool_calls" done="false" '
        'name="lookup" arguments="private arguments">Tool output';
    const closedTool = '$tool</details>';

    for (final mode in [
      speechSplitOnPunctuation,
      speechSplitOnParagraphs,
      speechSplitOnNone,
    ]) {
      test('queues the preamble during a tool call in $mode mode', () {
        var count = 0;
        var spoken = '';
        List<String> feed(String text, {bool done = false}) {
          final next = advanceStreamingSpeech(
            text: text,
            splitOn: mode,
            fedChunkCount: count,
            spokenText: spoken,
            finalized: done,
          );
          count = next.fedChunkCount;
          spoken = next.spokenText;
          return next.chunks;
        }

        expect(feed('Checking.'), isEmpty);
        expect(feed('Checking.$tool'), ['Checking.']);
        expect(feed('Checking.$closedTool'), isEmpty);
        expect(feed('Checking.$closedTool The answer is'), isEmpty);
        expect(feed('Checking.$closedTool The answer is ready.', done: true), [
          'The answer is ready.',
        ]);
        expect(
          feed('Checking.$closedTool The answer is ready.', done: true),
          isEmpty,
        );
      });
    }

    test('holds unfinished text and strips nested tools and reasoning', () {
      final parts = streamingSpeechParts(
        '<details type="reasoning">$closedTool private thoughts</details>'
        'Checking. The next$closedTool result is coming',
      );
      expect(parts.chunks, ['Checking.', 'The next result is coming']);
      expect(parts.trailingComplete, isFalse);
      expect(streamingSpeechParts('I will $tool').trailingComplete, isFalse);
    });

    test('keeps link titles out of speech at a tool boundary', () {
      const link = 'Read [the guide](https://example.test "Version. two")';
      for (final (text, expected) in [
        ('$link$tool', <String>[]),
        ('$link.$tool', ['Read the guide.']),
      ]) {
        expect(
          advanceStreamingSpeech(
            text: text,
            splitOn: speechSplitOnNone,
            fedChunkCount: 0,
            spokenText: '',
            finalized: false,
          ).chunks,
          expected,
        );
      }
    });

    test('omits masked fence padding from unsplit captions', () {
      expect(
        streamingSpeechParts(
          'Before.\n```\ncode\n```\nAfter.',
          splitOn: speechSplitOnNone,
        ).chunks,
        ['Before.\nAfter.'],
      );
    });

    test('releases completed prose around formatting and code', () {
      for (final (source, expected) in [
        ('**Checking.**$tool', 'Checking.'),
        ('"Checking."$tool', '"Checking."'),
        ('Checking\n$tool', 'Checking'),
        ('Checking.\n\n```example\ninternal.\n```\n$tool', 'Checking.'),
        ('Checking.\n\n~~~example\ninternal.\n~~~\n$tool', 'Checking.'),
        ('Checking.<details type="code_interpreter">output', 'Checking.'),
      ]) {
        final next = advanceStreamingSpeech(
          text: source,
          splitOn: speechSplitOnNone,
          fedChunkCount: 0,
          spokenText: '',
          finalized: false,
        );
        expect(next.chunks, [expected], reason: source);
      }
    });

    test(
      'does not repeat a short preamble if a snapshot drops the tool tile',
      () {
        final parts = streamingSpeechParts('Checking. Waiting. It is ready.');
        final next = advanceStreamingChunks(
          chunks: parts.chunks,
          fedChunkCount: 1,
          spokenText: 'Checking.Waiting.',
          finalized: true,
        );
        expect(next.chunks, ['It is ready.']);
      },
    );

    test('consumes heard text across multiple re-merged chunks', () {
      const long =
          'This complete sentence is deliberately longer than fifty characters.';
      final next = advanceStreamingSpeech(
        text: 'Checking. $long Waiting. Ready.',
        splitOn: speechSplitOnPunctuation,
        fedChunkCount: 3,
        spokenText: 'Checking.${long}Waiting.',
        finalized: true,
      );
      expect(next.chunks, ['Ready.']);
      expect(
        advanceStreamingSpeech(
          text: 'Checking. $long Waiting. Ready.',
          splitOn: speechSplitOnPunctuation,
          fedChunkCount: next.fedChunkCount,
          spokenText: next.spokenText,
          finalized: true,
        ).chunks,
        isEmpty,
      );
    });
  });

  group('advanceStreamingChunks', () {
    test('says a link by its words, and nothing of the addresses after it, as '
        'the answer is written', () {
      const long = 'The harbour opens at six in the morning, on every day.';
      for (final (written, said) in [
        (
          '$long See [the table][t].\n\n'
              '[t]: https://a.example/t.html "When is it? A guide for all."\n',
          '$long See the table.',
        ),
        (
          '$long\n\n[a]: <https://a.example/one. two>\n'
              "  [b]: https://a.example/b 'One. Two'\n> [c]: /c (One! Two)\n\n"
              'That is all of it for today.',
          '$long That is all of it for today.',
        ),
        ('$long\n- [1]: https://a.example/1\n- [2]: /2 "A? B"', long),
        ('$long\n- [x] Done\n- [ ] Not done', '$long [x] Done [ ] Not done'),
        // Text that only looks like an address, in the middle and at the end.
        (
          '$long\n[Al]: Hello\n[10:30]: started\nThat is all of it for today.',
          '$long [Al]: Hello [10:30]: started That is all of it for today.',
        ),
        (
          '$long\n[Al]: Hello\n[10:30]: started',
          '$long [Al]: Hello [10:30]: started',
        ),
        (
          '$long\n\n[Al]: Hello to you. How are you?\n[Bo]: Quite well.',
          '$long [Al]: Hello to you. How are you? [Bo]: Quite well.',
        ),
        ('$long\n[r:1]: #\nThat is all of it.', '$long That is all of it.'),
        ('$long[^1]\n\n[^1]: Except on Sunday.', '$long Except on Sunday.'),
        ('$long\n\n[t]:\n  https://a.example/t\n\nBye now.', '$long Bye now.'),
        ('$long\n[Al]:\nHello\n[Bo]:\nHi.', '$long [Al]: Hello [Bo]: Hi.'),
        // An address with its title over two lines.
        (
          '$long\n\n[t]: /t (When is it?\nA guide)\n\nBye now.',
          '$long Bye now.',
        ),
        (
          '$long\n\n[t]: /t "When is it?\nA guide. For all"\n\nBye now.',
          '$long Bye now.',
        ),
        (
          '$long\n\n[t]:\n  /t\n  "When is it? A guide"\n\nBye now.',
          '$long Bye now.',
        ),
        // What looks like one in code is code.
        (
          '$long `a\n[t]: /t\nb` is all.\n\nBye now.',
          '$long `a [t]: /t b` is all. Bye now.',
        ),
        // Text of the paragraph above, by the parser's rules, and none.
        (
          '$long\n2) [10:30]: started\n\nBye now.',
          '$long 2) [10:30]: started Bye now.',
        ),
        (
          '> $long\nSo it is.\n> [t]: /t\n\nBye now.',
          '$long So it is. [t]: /t Bye now.',
        ),
        ('> $long\n> > [t]: /t\n\nBye now.', '$long Bye now.'),
        ('> [t]: /t\n> "When is it? A guide"\n\n$long', long),
        (
          '$long It is in [1].\n\n[1]: https://a.example/1',
          '$long It is in [1].',
        ),
        ('$long It is in [1].', '$long It is in [1].'),
        // An address further in, in a list, and one over several lines.
        (
          '- $long\n\n    [docs]: https://a.example "Docs? Yes"\n\nBye now.',
          '$long Bye now.',
        ),
        ('- $long\n\n  - So.\n\n    [t]: /t\n\nBye now.', '$long So. Bye now.'),
        ('$long\n\n[a\nb]: /url\n\nBye now.', '$long Bye now.'),
        ('$long\n\n[t]: /my\\ file\n\nBye now.', '$long Bye now.'),
        // A line of a list that begins with a link is none.
        (
          '- $long\n- [The list](https://a.example) of it.\n\n'
              '    [docs]: https://a.example\n\n[^1]: Except on Sunday.',
          '$long The list of it.',
        ),
        // Footnotes: only what something refers to is shown.
        ('$long\n\n[^1]: Except on Sunday.', long),
        ('$long\n\n[^1]: Except on Sunday.\n\nBye now.', '$long Bye now.'),
        (
          '$long\n\n  [^a]: Except it.\n    On Sunday. So.\n\nBye now.',
          '$long Bye now.',
        ),
        ('$long[^1]\n\n   [^1]: Except on Sunday.', '$long Except on Sunday.'),
        (
          '$long\n\n[^1]: Except on Sunday.\n\nSo it is.[^1]',
          '$long Except on Sunday. So it is.',
        ),
        (
          '$long[^1]\n\n[^1]: On Sunday.\n[^2]: Never said.',
          '$long On Sunday.',
        ),
        // One of one word, with another line.
        ('$long\n\n[^1]: Except\n    on Sunday.\n\nBye now.', '$long Bye now.'),
        (
          '$long[^1]\n\n[^1]: Except\n    on Sunday.\n\nBye now.',
          '$long Except on Sunday. Bye now.',
        ),
      ]) {
        for (final splitOn in [
          speechSplitOnPunctuation,
          speechSplitOnParagraphs,
        ]) {
          final spoken = <String>[];
          var fed = 0;
          var heard = '';
          for (var end = 1; end <= written.length + 1; end++) {
            final whole = end > written.length;
            final advance = advanceStreamingChunks(
              chunks: getMessageContentParts(
                ConduitMarkdownPreprocessor.replyToSpeak(
                  whole ? written : written.substring(0, end),
                  growing: !whole,
                ),
                splitOn: splitOn,
              ),
              fedChunkCount: fed,
              spokenText: heard,
              finalized: whole,
            );
            fed = advance.fedChunkCount;
            heard = advance.spokenText;
            spoken.addAll(advance.chunks);
          }
          expect(spoken.join(' '), said, reason: '$splitOn: $written');
        }
      }
    });

    test('what looks like an address in a block of code ends with it', () {
      const written =
          'So:\n\n```\n[t]: /t (a\n```\nIt is open. Come in (or not).';
      expect(
        ConduitMarkdownPreprocessor.replyToSpeak(written, growing: false),
        written,
      );
    });

    test('a long run of letters with a footnote after it is read at once', () {
      final written = 'Hi.\n\n${'a1' * 500}\n\n[^n]: Extra note text.';
      final places = _Places();
      expect(
        withoutDefinitions(
          written,
          atMargin: RegExp('(?!)'),
          growing: false,
          also: [places],
        ),
        startsWith('Hi.\n\na1a1'),
      );
      // Every place the parser tries: none is within the run.
      expect(places.tried, inInclusiveRange(1, 30));
    });

    test('holds the growing chunk back until the answer is done', () {
      final first = advanceStreamingChunks(
        chunks: const ['One sentence here.', 'Two is still'],
        fedChunkCount: 0,
        spokenText: '',
        finalized: false,
      );
      expect(first.chunks, ['One sentence here.']);
      final last = advanceStreamingChunks(
        chunks: const ['One sentence here.', 'Two is still going.'],
        fedChunkCount: first.fedChunkCount,
        spokenText: first.spokenText,
        finalized: true,
      );
      expect(last.chunks, ['Two is still going.']);
    });

    test('does not repeat what was heard when a block disappears', () {
      final heard = advanceStreamingChunks(
        chunks: const ['Tool output.', 'The answer.', 'More'],
        fedChunkCount: 0,
        spokenText: '',
        finalized: false,
      );
      final next = advanceStreamingChunks(
        chunks: const ['The answer.', 'More text.'],
        fedChunkCount: heard.fedChunkCount,
        spokenText: heard.spokenText,
        finalized: true,
      );
      expect(next.chunks, ['More text.']);
    });
  });
}
