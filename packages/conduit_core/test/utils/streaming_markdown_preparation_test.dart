import 'package:conduit_core/utils/streaming_markdown_preparation.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

MarkdownPreparationRequest _request({
  required String sessionId,
  required int revision,
  required int baseRevision,
  required String content,
  bool streaming = true,
  bool collectMetrics = true,
  bool verifyParity = true,
}) {
  return MarkdownPreparationRequest(
    sessionId: sessionId,
    revision: revision,
    expectedBaseRevision: baseRevision,
    content: content,
    streaming: streaming,
    collectMetrics: collectMetrics,
    verifyParity: verifyParity,
  );
}

void main() {
  test('first request returns a full patch and establishes a session', () {
    final engine = StreamingMarkdownPreparationEngine();

    final patch = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'First paragraph.\n\nSecond',
      ),
    );

    expect(patch.mode, MarkdownPreparationMode.full);
    expect(patch.preparedRetainLength, 0);
    expect(
      patch.replacementTail,
      prepareMarkdownContentCanonical(
        'First paragraph.\n\nSecond',
        streaming: true,
      ),
    );
    expect(engine.sessionCount, 1);
  });

  test('append after a completed block processes only the mutable tail', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();

    final first = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'First paragraph.\n\nSecond',
      ),
    );
    prepared = prepared.applyPatch(first);

    final secondContent = 'First paragraph.\n\nSecond grows';
    final second = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: secondContent,
      ),
    );
    prepared = prepared.applyPatch(second);

    expect(second.mode, MarkdownPreparationMode.incremental);
    expect(second.rawRetainLength, 'First paragraph.\n\n'.length);
    expect(second.metrics.processedCharacters, 'Second grows'.length);
    expect(
      prepared.materialize(),
      prepareMarkdownContentCanonical(secondContent, streaming: true),
    );
  });

  test('replacement inside the mutable tail preserves the prepared prefix', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();

    final first = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'Stable paragraph.\n\nDraft ending',
      ),
    );
    prepared = prepared.applyPatch(first);

    const replacement = 'Stable paragraph.\n\nDifferent ending';
    final second = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: replacement,
      ),
    );
    prepared = prepared.applyPatch(second);

    expect(second.mode, MarkdownPreparationMode.incremental);
    expect(second.preparedRetainLength, 'Stable paragraph.\n\n'.length);
    expect(
      prepared.materialize(),
      prepareMarkdownContentCanonical(replacement, streaming: true),
    );
  });

  test('hidden incomplete tool call trims retained whitespace without parity checks', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();

    final first = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'Visible\n\nDraft',
        verifyParity: false,
      ),
    );
    prepared = prepared.applyPatch(first);

    const content = 'Visible\n\n<details type="tool_calls" name="search">';
    final second = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: content,
        verifyParity: false,
      ),
    );
    prepared = prepared.applyPatch(second);

    expect(second.mode, MarkdownPreparationMode.incremental);
    expect(prepared.materialize(), 'Visible');
    expect(
      prepared.materialize(),
      prepareMarkdownContentCanonical(content, streaming: true),
    );
  });

  test('completed tool call restores its separator without parity checks', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();

    final first = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'Visible\n\nDraft',
        verifyParity: false,
      ),
    );
    prepared = prepared.applyPatch(first);

    const incomplete = 'Visible\n\n<details type="tool_calls" name="search">';
    final second = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: incomplete,
        verifyParity: false,
      ),
    );
    prepared = prepared.applyPatch(second);
    expect(prepared.materialize(), 'Visible');

    const completed = '''Visible

<details type="tool_calls" name="search">
<summary>Search</summary>
result
</details>''';
    final third = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 3,
        baseRevision: 2,
        content: completed,
        verifyParity: false,
      ),
    );
    prepared = prepared.applyPatch(third);

    expect(third.mode, MarkdownPreparationMode.incremental);
    expect(
      prepared.materialize(),
      prepareMarkdownContentCanonical(completed, streaming: true),
    );
  });

  test('mixed-case incomplete tool call details stay hidden', () {
    const content = 'Visible\n\n<DETAILS TYPE="tool_calls" name="search">';

    expect(
      prepareMarkdownContentCanonical(content, streaming: true),
      'Visible',
    );
  });

  test('base revision mismatch returns a full reset patch', () {
    final engine = StreamingMarkdownPreparationEngine();
    engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'First paragraph.\n\nTail',
      ),
    );

    final patch = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 0,
        content: 'First paragraph.\n\nNew tail',
      ),
    );

    expect(patch.mode, MarkdownPreparationMode.resetFull);
    expect(patch.fallbackReason, 'baseRevisionMismatch');
    expect(patch.preparedRetainLength, 0);
  });

  test('duplicate or decreasing revisions are reported as stale', () {
    final engine = StreamingMarkdownPreparationEngine();
    engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 0,
        content: 'Current',
      ),
    );

    final stale = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'Old',
      ),
    );

    expect(stale.mode, MarkdownPreparationMode.stale);
    expect(stale.fallbackReason, 'staleRevision');
  });

  test('release removes session state', () {
    final engine = StreamingMarkdownPreparationEngine();
    engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 1,
        baseRevision: 0,
        content: 'Current',
      ),
    );

    expect(engine.release('message-1'), isTrue);
    expect(engine.sessionCount, 0);

    final reset = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: 'Current grows',
      ),
    );
    expect(reset.mode, MarkdownPreparationMode.resetFull);
    expect(reset.fallbackReason, 'missingSession');
  });

  test('session map is bounded by least-recently-used eviction', () {
    final engine = StreamingMarkdownPreparationEngine(maxSessions: 2);
    for (var index = 0; index < 3; index += 1) {
      engine.prepare(
        _request(
          sessionId: 'message-$index',
          revision: 1,
          baseRevision: 0,
          content: 'Message $index',
        ),
      );
    }

    expect(engine.sessionCount, 2);
    final reset = engine.prepare(
      _request(
        sessionId: 'message-0',
        revision: 2,
        baseRevision: 1,
        content: 'Message 0 grows',
      ),
    );
    expect(reset.mode, MarkdownPreparationMode.resetFull);
    expect(reset.fallbackReason, 'missingSession');
  });

  test('patch application rejects a UTF-16 surrogate split', () {
    final prepared = PreparedMarkdownText.fromString('A😀B');
    final patch = MarkdownPreparationPatch(
      sessionId: 'message-1',
      revision: 2,
      baseRevision: 1,
      rawRetainLength: 2,
      preparedRetainLength: 2,
      replacementTail: 'tail',
      logicalPreparedLength: 6,
      mode: MarkdownPreparationMode.incremental,
      metrics: const MarkdownPreparationMetrics.empty(),
    );

    expect(() => prepared.applyPatch(patch), throwsArgumentError);
  });

  test('a stray backtick in a closed tilde fence does not hold later text', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();
    const head = '~~~\na ` b\n~~~\n\nFirst paragraph.\n\n';

    prepared = prepared.applyPatch(
      engine.prepare(
        _request(
          sessionId: 'message-1',
          revision: 1,
          baseRevision: 0,
          content: '${head}Second',
        ),
      ),
    );
    final content = '${head}Second grows';
    final second = engine.prepare(
      _request(
        sessionId: 'message-1',
        revision: 2,
        baseRevision: 1,
        content: content,
      ),
    );
    prepared = prepared.applyPatch(second);

    expect(second.rawRetainLength, head.length);
    expect(
      prepared.materialize(),
      prepareMarkdownContentCanonical(content, streaming: true),
    );
  });

  test('incremental preparation matches canonical output across fixtures', () {
    final fixtures = <String>[
      '~~~\na ` b\n~~~\n\nAfter the fence **bold** text.\n\nMore `code` here.',
      'First paragraph.\n\nSecond paragraph grows over time.',
      'Title\n---\n\nBody text.',
      '```dart\nprint("hello");\n```\n\nAfter code.',
      '<details type="tool_calls" name="search">\n'
          '<summary>Tool</summary>\nbody\n</details>\n\nVisible.',
      'Emoji 😀 and CJK 物語.\n\nCombining é text.',
      'A [link](https://example.com)  \n\nNext paragraph.',
      'Stable.\n\n[label]: https://example.com (a title\n\ncontinued)\n\nEnd.',
      'Stable.\n\n[label]: https://example.com "a title"\n\nEnd.',
      'See [the table][t].\n\nMore on [t] here.\n\n'
          '[t]: https://example.com/table\n\nEnd.',
      'Log:\n[10:30]: started\n[10:31]: failed\n\nEnd **here**.',
      'Stable.\r\n\r\n[label]: <https://example.com>\r\n\r\nEnd.',
      'Stable.\n\n```text\n[label]: https://example.com\n```\n\nEnd.',
      'Intro.\n\n~~~dart\nfinal a = 1;\n\nfinal b = a ** c;\n~~~\n\nAfter **bold** text.',
      'Intro.\n\n<!--\n\n**comment**\n-->\n\nSee [docs](https://example.com/path) and `code`.',
      '\$\$\na * b\n\nc ** de\n\$\$\n\nAfter.',
      '\$\$\na\n\nx*y\n\$\$',
      '\\[\na * b\n\nc ** d\n\\]\n\nAfter *it*.',
      '<div>\n**literal\n</div>\n\nAfter **bold** text.',
      '<?php\n\n**x\n?>\n\nAfter **bold**.',
      'Intro.\n\n~~~text\n<details type="tool_calls">\n~~~\n\nTail grows',
      'Intro.\n\nUse ` here.\n~~~\nx ` y\n\n**code grows',
      '\\[\n\n**c',
      '${'Long words. ' * 70}\n\n\$\$\n\n**cd\n\$\$\n\nAfter **bold**.',
      '**previous\n***\nplain text.',
      '~~~\nx\n~~~\nAfter **bold** text.',
      '> ~~~\n> **literal\n> ~~~\n\nAfter.',
      '\$\$\n~~~\n\$\$\n\nAfter **bold**.',
      'Prices \$5/kg for **apples** and 10\$/kg.',
      '- a\n\n    Note **b** here.',
      '# Title\n<span>\n**x** y',
      'Run `2*3` and [docs](https://example.com/a*b) for x**2 + y**2.',
      '- ~~~\n\n  **literal\n  ~~~\n\nAfter **bold** text.',
      'Look ![**alt**](https://example.com/img) and **more**.',
      '**See [docs](<https://example.com/(>) now**',
      '- ~~~\n  code\n~~~\n\n**literal\n~~~\n\nAfter **bold**.',
      '- a\n  ```\n  x\n```\n\n**literal\n```\n\nAfter **bold**.',
      'Lead in\n    ~~~\n\nNext **b** text.',
      'Look **a ![b** c](https://example.com/i) d.',
      '1. Step one\n\n    Note: **important** here.\n\n      code **x\n\nAfter *it*.',
      '- a\n  - b\n\n      **c** d\n\n    # The *head*\n\nText\n2. a\n\n    **b',
      '- a\n\n  >     **literal\n\n  After **b** and\n    ~~~\n    code\n  ~~~\n\n  Then *c*.',
      '-```\n    ```\n\n10 **a** b',
      '    ```\n>\n\n```` x **a**',
      '    ``` ```\n\n *a* b',
      '- ```\n  x\n  ```\n\nfoo **a**',
      '*\n\n```',
      '**a**\n\n---',
      '#\n\n1.x',
      '# 1.\n\n  1. word',
      'x```\n\n```y',
      't```\n1. y```\n    ~~~\n\n `y',
      'Run the tests with ```npm test```\n\n'
          'Then read the output.\n\nIt lists **failures** first.\n\n'
          '```sh\nnpm test\n```\n\nDone.',
      '- Run ```npm test```\n\n  Then read it.\n\n```sh\nnpm test\n```\n\nDone.',
      '1. Fill it:\n    - Run this:\n\n      ```sh\n      make tide\n\n      ls **a\n'
          '      ```\n\n    - Draw it:\n\n      ```mermaid\n      A --> B\n      ```\n\n'
          '> Quoted:\n>\n> ```sh\n> cat a\n>\n> ls\n> ```\n\nAfter **bold** text.',
      '- One\n  ```sh\ncode\n\nmore\n  ```\n\nAfter **bold** text.\n\nEnd.',
      '1. ```js\n   a\n```\n2. Two\n\nAfter **bold** text.\n\n```js\nb\n```\n\nEnd.',
      '> ```\n> open\n\nAfter **bold** text.\n\n```sh\nx\n```\n\nEnd.',
      '- a\n  ```\n  open\n\nAfter **bold** text.\n\n```\nx\n```\n\nEnd.',
      'So:\n        ```sh\n        a\n        ```\n\nAfter **bold** text.\n\nEnd.',
    ];

    for (
      var fixtureIndex = 0;
      fixtureIndex < fixtures.length;
      fixtureIndex += 1
    ) {
      final fixture = fixtures[fixtureIndex];
      final finished = prepareMarkdownContentCanonical(
        fixture,
        streaming: false,
      );
      expect(
        completeStreamingMarkdown(finished),
        finished,
        reason: 'fixture=$fixtureIndex adds to finished text',
      );
      final engine = StreamingMarkdownPreparationEngine();
      var prepared = const PreparedMarkdownText.empty();
      var revision = 0;
      for (var end = 1; end <= fixture.length; end += 1) {
        if (end < fixture.length &&
            fixture.codeUnitAt(end - 1) >= 0xD800 &&
            fixture.codeUnitAt(end - 1) <= 0xDBFF) {
          continue;
        }
        revision += 1;
        final patch = engine.prepare(
          _request(
            sessionId: 'fixture-$fixtureIndex',
            revision: revision,
            baseRevision: revision - 1,
            content: fixture.substring(0, end),
            verifyParity: false,
          ),
        );
        prepared = prepared.applyPatch(patch);
        expect(
          prepared.materialize(),
          prepareMarkdownContentCanonical(
            fixture.substring(0, end),
            streaming: true,
          ),
          reason: 'fixture=$fixtureIndex end=$end mode=${patch.mode}',
        );
      }
    }
  });

  test('detects a definition completed across a trimmed checkpoint', () {
    final engine = StreamingMarkdownPreparationEngine();
    var prepared = const PreparedMarkdownText.empty();
    const snapshots = [
      '[label\n\nDraft',
      '[label\n\n<details type="tool_calls" name="search">',
      '[label]: https://example.com\n\nEnd.',
    ];
    for (var i = 0; i < snapshots.length; i++) {
      final content = snapshots[i];
      prepared = prepared.applyPatch(
        engine.prepare(
          _request(
            sessionId: 'trimmed-reference',
            revision: i + 1,
            baseRevision: i,
            content: content,
            verifyParity: false,
          ),
        ),
      );
      expect(
        prepared.materialize(),
        prepareMarkdownContentCanonical(content, streaming: true),
      );
    }
  });
}
