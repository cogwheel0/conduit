import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit_core/utils/streaming_markdown_preparation.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingBatchMarkdownCompileService extends MarkdownCompileService {
  _RecordingBatchMarkdownCompileService()
    : super(workerManager: WorkerManager());

  final List<List<String>> batchCalls = <List<String>>[];
  final List<bool> synchronousBatchInputs = <bool>[];
  final List<bool> widgetTestBatchInputs = <bool>[];
  final List<String> preparedInputs = <String>[];
  final List<bool> synchronousPreparationInputs = <bool>[];
  final List<String> events = <String>[];

  @override
  Future<String> prepareContent(
    String content, {
    required bool streaming,
    bool allowSynchronous = false,
    bool widgetTest = false,
  }) async {
    preparedInputs.add(content);
    synchronousPreparationInputs.add(allowSynchronous);
    events.add('prepare:$content');
    return prepareMarkdownContent(content, streaming: streaming);
  }

  @override
  Future<List<CompiledMarkdownDocument>> compilePreparedBatch(
    Iterable<String> preparedContents, {
    bool allowSynchronous = false,
    bool widgetTest = false,
    bool cacheResults = true,
  }) async {
    final contents = preparedContents.toList(growable: false);
    batchCalls.add(contents);
    synchronousBatchInputs.add(allowSynchronous);
    widgetTestBatchInputs.add(widgetTest);
    events.add('compile:${contents.join('|')}');
    return contents.map(compilePreparedSynchronously).toList(growable: false);
  }
}

class _GatedBatchMarkdownCompileService
    extends _RecordingBatchMarkdownCompileService {
  final Completer<void> firstCompileStarted = Completer<void>();
  final Completer<void> releaseFirstCompile = Completer<void>();
  var compileCalls = 0;

  @override
  Future<List<CompiledMarkdownDocument>> compilePreparedBatch(
    Iterable<String> preparedContents, {
    bool allowSynchronous = false,
    bool widgetTest = false,
    bool cacheResults = true,
  }) async {
    compileCalls += 1;
    if (compileCalls == 1) {
      firstCompileStarted.complete();
      await releaseFirstCompile.future;
    }
    return super.compilePreparedBatch(
      preparedContents,
      allowSynchronous: allowSynchronous,
      widgetTest: widgetTest,
      cacheResults: cacheResults,
    );
  }
}

List<CompiledMarkdownLatexSegment> _collectLatexSegments(
  Iterable<CompiledMarkdownNode> nodes,
) {
  final segments = <CompiledMarkdownLatexSegment>[];
  for (final node in nodes) {
    if (node is CompiledMarkdownText) {
      segments.addAll(
        node.inlineSegments.whereType<CompiledMarkdownLatexSegment>(),
      );
      continue;
    }
    if (node is CompiledMarkdownElement) {
      segments.addAll(_collectLatexSegments(node.children));
    }
  }
  return segments;
}

void main() {
  setUp(debugResetCompiledMarkdownCache);
  tearDown(debugResetCompiledMarkdownCache);

  test('streaming revisions do not enter the settled markdown cache', () async {
    final service = MarkdownCompileService(workerManager: WorkerManager());
    addTearDown(service.dispose);
    const content = 'A transient **streaming** revision.';

    await service.compilePrepared(
      content,
      allowSynchronous: true,
      widgetTest: true,
      cacheResult: false,
    );
    expect(debugCompiledMarkdownCacheSize(), 0);

    await service.compilePrepared(
      content,
      allowSynchronous: true,
      widgetTest: true,
    );
    expect(debugCompiledMarkdownCacheSize(), 1);
  });

  testWidgets('a service disposed while its worker starts prepares nothing '
      'on the calling isolate', (tester) async {
    final paths = <MarkdownPrepareExecutionPath>[];
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      debugOnPrepareExecution: paths.add,
    );
    final content = List<String>.filled(
      200,
      'worker-backed markdown',
    ).join(' ');

    String? prepared;
    unawaited(
      service
          .prepareContent(content, streaming: false)
          .then((value) => prepared = value),
    );
    await tester.pump();
    service.dispose();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pump();

    check(prepared).equals(content);
    check(paths)
        .not((it) => it.contains(MarkdownPrepareExecutionPath.fallbackSync));
  });

  test('markdown workers retire after the configured idle period', () async {
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      workerIdleTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(service.dispose);
    final content = List<String>.filled(
      200,
      'worker-backed markdown',
    ).join(' ');

    await service.compilePrepared(content, cacheResult: false);
    expect(service.debugCompilerWorkerRunning, isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.debugCompilerWorkerRunning, isFalse);

    await service.prepareContent(content, streaming: true);
    expect(service.debugPrepareWorkerRunning, isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.debugPrepareWorkerRunning, isFalse);
  });

  // A page torn down while the prepare worker is still starting (a prewarm in
  // flight) disposes the service mid-spawn. The request must fall back at
  // once, and nothing may outlive the service: no worker, no startup timer
  // (flutter_test fails the test on a pending timer).
  testWidgets(
    'disposing while the prepare worker starts releases its request',
    (tester) async {
      final service = MarkdownCompileService(workerManager: WorkerManager());
      // Should a step fail before the dispose under test, nothing outlives
      // the test; disposing again is harmless.
      addTearDown(service.dispose);
      const content = 'A **settled** reply prepared off the UI isolate.';
      String? prepared;
      unawaited(
        service
            .prepareContent(content, streaming: false)
            .then((value) => prepared = value),
      );
      // The request reaches the worker, which is now spawning. Only a real
      // event can finish the spawn, and none runs before runAsync below.
      await tester.pump();
      expect(service.debugPrepareWorkerRunning, isTrue);

      service.dispose();

      final elapsed = Stopwatch()..start();
      while (prepared == null &&
          elapsed.elapsed < const Duration(seconds: 20)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }

      expect(prepared, prepareMarkdownContent(content, streaming: false));
      expect(service.debugPrepareWorkerRunning, isFalse);
    },
  );

  test(
    'memory pressure clears settled cache and retires idle workers',
    () async {
      final service = MarkdownCompileService(
        workerManager: WorkerManager(),
        workerIdleTimeout: const Duration(hours: 1),
      );
      addTearDown(service.dispose);
      final content = List<String>.filled(
        200,
        'memory-pressure markdown',
      ).join(' ');

      await service.compilePrepared(content);
      expect(debugCompiledMarkdownCacheSize(), 1);
      expect(service.debugCompilerWorkerRunning, isTrue);

      service.handleMemoryPressure();

      expect(debugCompiledMarkdownCacheSize(), 0);
      expect(service.debugCompilerWorkerRunning, isFalse);
    },
  );

  test(
    'memory pressure fences an in-flight single compile and its followers',
    () async {
      final compileStarted = Completer<void>();
      final releaseCompile = Completer<void>();
      final service = MarkdownCompileService(
        workerManager: WorkerManager(),
        debugCompilePreparedOverride: (preparedContent) async {
          compileStarted.complete();
          await releaseCompile.future;
          return const CompiledMarkdownDocument.empty();
        },
      );
      addTearDown(service.dispose);
      addTearDown(() {
        if (!releaseCompile.isCompleted) releaseCompile.complete();
      });
      const content = 'Delayed single compile';

      final leader = service.compilePrepared(content);
      await compileStarted.future;
      service.handleMemoryPressure();
      final follower = service.compilePrepared(content);
      releaseCompile.complete();

      await Future.wait(<Future<CompiledMarkdownDocument>>[leader, follower]);
      expect(debugCompiledMarkdownCacheSize(), 0);

      await service.compilePrepared(
        content,
        allowSynchronous: true,
        widgetTest: true,
      );
      expect(debugCompiledMarkdownCacheSize(), 1);
    },
  );

  test(
    'memory pressure fences in-flight batch writes and batch followers',
    () async {
      final compileStarted = Completer<void>();
      final releaseCompile = Completer<void>();
      final service = MarkdownCompileService(
        workerManager: WorkerManager(),
        debugCompilePreparedBatchOverride: (preparedContents) async {
          compileStarted.complete();
          await releaseCompile.future;
          return List<CompiledMarkdownDocument>.filled(
            preparedContents.length,
            const CompiledMarkdownDocument.empty(),
          );
        },
      );
      addTearDown(service.dispose);
      addTearDown(() {
        if (!releaseCompile.isCompleted) releaseCompile.complete();
      });
      const contents = <String>['Delayed batch one', 'Delayed batch two'];

      final leader = service.compilePreparedBatch(contents);
      await compileStarted.future;
      service.handleMemoryPressure();
      final followers = service.compilePreparedBatch(contents);
      releaseCompile.complete();

      await Future.wait(<Future<List<CompiledMarkdownDocument>>>[
        leader,
        followers,
      ]);
      expect(debugCompiledMarkdownCacheSize(), 0);

      await service.compilePreparedBatch(
        contents,
        allowSynchronous: true,
        widgetTest: true,
      );
      expect(debugCompiledMarkdownCacheSize(), 2);
    },
  );

  test('dispose fences an in-flight single-compile follower', () async {
    final compileStarted = Completer<void>();
    final releaseCompile = Completer<void>();
    var disposed = false;
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      debugCompilePreparedOverride: (preparedContent) async {
        compileStarted.complete();
        await releaseCompile.future;
        return const CompiledMarkdownDocument.empty();
      },
    );
    addTearDown(() {
      if (!disposed) service.dispose();
      if (!releaseCompile.isCompleted) releaseCompile.complete();
    });
    const content = 'Disposed single follower';

    final leader = service.compilePrepared(content);
    await compileStarted.future;
    final follower = service.compilePrepared(content);
    service.dispose();
    disposed = true;
    releaseCompile.complete();

    await Future.wait(<Future<CompiledMarkdownDocument>>[leader, follower]);
    expect(debugCompiledMarkdownCacheSize(), 0);
  });

  test('dispose fences in-flight batch followers', () async {
    final compileStarted = Completer<void>();
    final releaseCompile = Completer<void>();
    var disposed = false;
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      debugCompilePreparedBatchOverride: (preparedContents) async {
        compileStarted.complete();
        await releaseCompile.future;
        return List<CompiledMarkdownDocument>.filled(
          preparedContents.length,
          const CompiledMarkdownDocument.empty(),
        );
      },
    );
    addTearDown(() {
      if (!disposed) service.dispose();
      if (!releaseCompile.isCompleted) releaseCompile.complete();
    });
    const contents = <String>['Disposed batch one', 'Disposed batch two'];

    final leader = service.compilePreparedBatch(contents);
    await compileStarted.future;
    final followers = service.compilePreparedBatch(contents);
    service.dispose();
    disposed = true;
    releaseCompile.complete();

    await Future.wait(<Future<List<CompiledMarkdownDocument>>>[
      leader,
      followers,
    ]);
    expect(debugCompiledMarkdownCacheSize(), 0);
  });

  group('compilePreparedMarkdownSync', () {
    test('classifies a plain paragraph as plainText', () {
      final document = compilePreparedMarkdownSync('Plain sentence.');

      expect(document.renderTier, MarkdownRenderTier.plainText);
      expect(document.nodes, isNotEmpty);
    });

    test('classifies a single inline-formatted paragraph as richText', () {
      final document = compilePreparedMarkdownSync(
        'Plain **bold** sentence with a [link](https://example.com).',
      );

      expect(document.renderTier, MarkdownRenderTier.richText);
      expect(document.nodes, hasLength(1));
    });

    test('classifies block content as blocks', () {
      final document = compilePreparedMarkdownSync('# Heading\n\n- one\n- two');

      expect(document.renderTier, MarkdownRenderTier.blocks);
      expect(document.nodes.length, greaterThan(1));
      expect(document.blocks, isNotEmpty);
      final headingBlock = document.blocks.first as CompiledMarkdownNodeBlock;
      expect(headingBlock.kind, CompiledMarkdownNodeBlockKind.heading1);
    });

    test('captures citation and heavy block metadata', () {
      final document = compilePreparedMarkdownSync(
        [
          'See [1] for the diagram.',
          '```mermaid',
          'graph TD',
          '  A-->B',
          '```',
        ].join('\n\n'),
      );

      expect(document.containsCitations, isTrue);
      expect(document.heavyBlockCount, 1);

      final paragraph = document.nodes.first as CompiledMarkdownElement;
      final paragraphText = paragraph.children.first as CompiledMarkdownText;
      expect(paragraphText.containsCitations, isTrue);
      expect(paragraphText.hasInlineSegments, isTrue);
      expect(
        paragraphText.inlineSegments
            .whereType<CompiledMarkdownCitationSegment>(),
        hasLength(1),
      );
      expect(
        paragraphText.inlineSegments
            .whereType<CompiledMarkdownCitationSegment>()
            .single
            .sourceIds,
        <int>[1],
      );
      expect(
        paragraphText.inlineSegments
            .whereType<CompiledMarkdownCitationSegment>()
            .single
            .rawText,
        '[1]',
      );

      final codeBlock = document.nodes.last as CompiledMarkdownElement;
      expect(codeBlock.blockKind, CompiledMarkdownBlockKind.mermaid);
      expect(codeBlock.isHeavyBlock, isTrue);
      expect(codeBlock.language, 'mermaid');
    });

    test('captures inline latex segments and marks documents as latex', () {
      final document = compilePreparedMarkdownSync(
        r'The area is $r^2$ and \(x+y\).',
      );

      expect(document.hasLatex, isTrue);
      expect(
        document.inlineLatexExpressions.values,
        unorderedEquals(<String>['r^2', 'x+y']),
      );

      final latexSegments = _collectLatexSegments(document.nodes);
      expect(latexSegments, hasLength(2));
      expect(latexSegments.map((segment) => segment.tex).toList(), <String>[
        'r^2',
        'x+y',
      ]);
      expect(latexSegments.every((segment) => segment.isBlock), isFalse);
    });

    test('captures block latex expressions during compilation', () {
      final document = compilePreparedMarkdownSync(
        r'Before'
        '\n\n'
        r'$$'
        '\n'
        r'x^2 + y^2'
        '\n'
        r'$$'
        '\n\n'
        r'After',
      );

      expect(document.hasLatex, isTrue);
      expect(document.blockLatexExpressions.values, <String>['x^2 + y^2']);

      final latexSegments = _collectLatexSegments(document.nodes);
      expect(latexSegments.where((segment) => segment.isBlock), hasLength(1));
      expect(
        latexSegments.where((segment) => segment.isBlock).single.tex,
        'x^2 + y^2',
      );
    });

    test('preserves matrix separators and underbraces in block latex', () {
      const formula =
          r'\underbrace{-i\hbar c\,\boldsymbol{\alpha}\cdot\nabla\psi}_{\text{crossed out}}'
          r'\qquad\begin{pmatrix}1&0\\0&-1\end{pmatrix}';
      final document = compilePreparedMarkdownSync('\$\$$formula\$\$');

      expect(document.blockLatexExpressions.values.single, formula);
      expect(_collectLatexSegments(document.nodes).single.tex, formula);
    });

    // The answer of a model that thinks, as newer Open WebUI servers store it.
    CompiledMarkdownDocument fromOutput(String answer) {
      final chat = parseFullConversation({
        'id': 'c1',
        'chat': {
          'history': {
            'currentId': 'a1',
            'messages': {
              'a1': {
                'id': 'a1',
                'role': 'assistant',
                'content': answer,
                'done': true,
                'output': [
                  {
                    'type': 'reasoning',
                    'status': 'completed',
                    'content': [
                      {'type': 'output_text', 'text': r'Is $a<b$?'},
                    ],
                  },
                  {
                    'type': 'message',
                    'role': 'assistant',
                    'content': [
                      {'type': 'output_text', 'text': answer},
                    ],
                  },
                ],
              },
            },
          },
        },
      });
      final message = (chat['messages'] as List).single as Map;
      return compilePreparedMarkdownSync(
        prepareMarkdownContent(message['content'] as String, streaming: false),
      );
    }

    test('an answer beside a thought has its formulas as written', () {
      const formulas = [
        r'\sum_{n=0}^{\infty} ar^n=\frac{a}{1-r},\quad |r|<1',
        r'A=\begin{bmatrix}1&2\\3&4\end{bmatrix}',
        r'|x|=\begin{cases}x,&\text{if }x\ge 0\\-x,&\text{if }x<0\end{cases}',
        '\\begin{aligned}\n(a+b)^2&=(a+b)(a+b)\\\\\n&=a^2+2ab+b^2\n'
            r'\end{aligned}',
      ];
      final document = fromOutput(
        '\$|r|<1\$ and \\(x>2\\)\n\n'
        '${[for (final tex in formulas) '\$\$\n$tex\n\$\$'].join('\n\n')}',
      );
      expect(document.blockLatexExpressions.values, formulas);
      expect(
        document.inlineLatexExpressions.values,
        unorderedEquals(['a<b', '|r|<1', 'x>2']),
      );
    });

    test('no escape shows while an answer grows', () {
      const answer =
          'So \$|r|<1\$ and\n\n\$\$\n\\begin{cases}x,&x\\ge 0\\\\-x,&x<0'
          '\\end{cases}\n\$\$\n\nor \\(a<b\\) & more.';
      final escape = RegExp('&(?:amp|lt|gt);');
      for (var end = 1; end <= answer.length; end++) {
        final document = compilePreparedMarkdownSync(
          prepareMarkdownContent(
            renderSemanticMessageBlocks([
              SemanticTextBlock.openWebUI(answer.substring(0, end)),
            ]),
            streaming: true,
          ),
        );
        for (final shown in [
          ...document.nodes.map((node) => node.textContent),
          ...document.blockLatexExpressions.values,
          ...document.inlineLatexExpressions.values,
        ]) {
          expect(escape.hasMatch(shown), isFalse, reason: '$end: $shown');
        }
      }
    });

    test('a formula over two lines in a code span has a space there', () {
      final document = compilePreparedMarkdownSync(
        'Write `\\(a\nb\\)`.\n\n```\n\\(a\nb\\)\n```',
      );
      final [words, code] = document.nodes
          .map((node) => node.textContent)
          .toList();
      expect(words, r'Write \(a b\).');
      expect(code, '\\(a\nb\\)\n');
    });

    test('code and addresses beside a thought are as written', () {
      final document = fromOutput(
        '1. Run\n\n    ```sh\n    a && b > c\n    ```\n\n'
        '```latex\n\$x\$ and \\[ a & b \\]\n```\n\n'
        'See https://e.org/?a=1&b=2 or `\$x\$ &amp;`.',
      );
      List<CompiledMarkdownElement> all(String tag, [List<Object?>? nodes]) => [
        for (final node in nodes ?? document.nodes)
          if (node is CompiledMarkdownElement) ...[
            if (node.tag == tag) node,
            ...all(tag, node.children),
          ],
      ];
      expect(all('code').map((code) => code.textContent.trim()), [
        'a && b > c',
        r'$x$ and \[ a & b \]',
        r'$x$ &amp;',
      ]);
      final link = all('a').single;
      expect(link.attributes['href'], 'https://e.org/?a=1&b=2');
      expect(link.textContent, 'https://e.org/?a=1&b=2');
    });

    test('does not treat currency text as latex', () {
      final document = compilePreparedMarkdownSync(
        r'Plain currency text like $65,539 USD is about ~$42.6 million.',
      );

      expect(document.hasLatex, isFalse);
      expect(document.blockLatexExpressions, isEmpty);
      expect(document.inlineLatexExpressions, isEmpty);
      expect(_collectLatexSegments(document.nodes), isEmpty);
    });

    test('renders math against emphasis, apostrophes, hyphens, quotes and '
        'CJK', () {
      final document = compilePreparedMarkdownSync(
        "**\$E=mc^2\$** for the \$n\$-th \$x\$'s \"\$y\$\" "
        '\$a\$-\$b\$ 数学\$z\$是',
      );

      expect(_collectLatexSegments(document.nodes).map((s) => s.tex), [
        'E=mc^2',
        'n',
        'x',
        'y',
        'a',
        'b',
        'z',
      ]);
    });

    test('keeps shell parameters and prices before those characters prose', () {
      for (final text in [
        r'Use "$@" instead of "$*" to keep arguments apart.',
        r"Set IFS=$'\n' or IFS=$'\t'.",
        r'between $5-$10 each',
        r'5$和10$之间',
        r'echo $PREFIX$(date +%s)',
      ]) {
        expect(
          compilePreparedMarkdownSync(text).hasLatex,
          isFalse,
          reason: text,
        );
      }
    });

    test(
      'assigns stable node ids and precompiles grouped tool call blocks',
      () {
        final document = compilePreparedMarkdownSync(
          [
            '<details type="tool_calls" done="true" name="search">',
            '<summary>search</summary>',
            'done',
            '</details>',
            '<details type="tool_calls" done="true" name="browser">',
            '<summary>browser</summary>',
            'done',
            '</details>',
          ].join('\n'),
        );

        final firstNode = document.nodes.first as CompiledMarkdownElement;
        expect(firstNode.nodeId, isNotEmpty);
        expect(firstNode.children.first.nodeId, isNotEmpty);

        expect(document.blocks, hasLength(1));
        final group = document.blocks.first as CompiledMarkdownDetailsGroup;
        expect(group.blockId, contains('group:'));
        expect(group.items, hasLength(2));
        expect(group.items.first.blockId, firstNode.nodeId);
        expect(group.items.first.name, 'search');
        expect(group.items[1].name, 'browser');
      },
    );

    test('a visualization stands apart from the tool calls around it, '
        'which still group', () {
      String call(String name, [String toolId = '']) => [
        '<details type="tool_calls" done="true" name="$name" '
            '${toolId.isEmpty ? '' : 'tool_id="$toolId" '}'
            'arguments="{}">',
        '<summary>$name</summary>',
        '</details>',
      ].join('\n');
      final chart = call(
        'render_visualization',
        'builtin:render_visualization',
      );
      List<Object> shape(CompiledMarkdownDocument document) => [
        for (final block in document.blocks)
          switch (block) {
            CompiledMarkdownDetailsGroup(:final items) => [
              for (final item in items) item.name,
            ],
            CompiledMarkdownDetailsBlock(:final name) => name,
            _ => block.runtimeType,
          },
      ];

      final document = compilePreparedMarkdownSync(
        [
          call('search'),
          call('browser'),
          chart,
          call('fetch'),
          call('read'),
        ].join('\n'),
      );
      expect(shape(document), [
        ['search', 'browser'],
        'render_visualization',
        ['fetch', 'read'],
      ]);
      final visualization = document.blocks[1] as CompiledMarkdownDetailsBlock;
      expect(visualization.detailsData.isVisualization, isTrue);

      final frozen = compilePreparedMarkdownSync(
        [call('search'), call('browser')].join('\n'),
      );
      final composed = CompiledMarkdownDocument.compose(
        normalizedContent: '${frozen.normalizedContent}\n$chart',
        segments: [
          frozen,
          compilePreparedMarkdownSync(chart)
              .rebaseRootIds(rootNodeOffset: frozen.rootNodeCount),
        ],
      );
      expect(shape(composed), [
        ['search', 'browser'],
        'render_visualization',
      ]);
    });

    test('records whether a reasoning block carried a duration', () {
      final withDuration = compilePreparedMarkdownSync(
        '<details type="reasoning" done="true" duration="3">\n'
        '<summary>Thought for 3 seconds</summary>\n'
        '&gt; why\n</details>',
      );
      final withoutDuration = compilePreparedMarkdownSync(
        '<details type="reasoning" done="true">\n'
        '<summary>Thinking…</summary>\n'
        '&gt; why\n</details>',
      );

      final first =
          (withDuration.nodes.first as CompiledMarkdownElement).detailsData!;
      final second =
          (withoutDuration.nodes.first as CompiledMarkdownElement).detailsData!;
      expect(first.hasDuration, isTrue);
      expect(first.durationSeconds, 3);
      expect(second.hasDuration, isFalse);
      expect(second.durationSeconds, 0);
      expect(
        CompiledMarkdownDetailsData.fromMap(first.toMap()).hasDuration,
        isTrue,
      );
    });

    test('keeps an MCP App a tool call showed (Open WebUI 0.13)', () {
      const app = {
        'type': 'mcp_app',
        'server_id': 'maps',
        'tool_name': 'show_map',
        'binding': 'b',
        'arguments': {'city': 'Oslo'},
        'result': {'content': <Object>[]},
      };
      final embeds = const HtmlEscape(HtmlEscapeMode.attribute)
          .convert(jsonEncode([app]));
      final document = compilePreparedMarkdownSync(
        [
          '<details type="tool_calls" done="true" name="show_map" '
              'embeds="$embeds">',
          '</details>',
        ].join('\n'),
      );

      final toolCallData = (document.nodes.first as CompiledMarkdownElement)
          .detailsData!
          .toolCallData!;
      expect(toolCallData.embedSources, isEmpty);
      expect(toolCallData.mcpApps, [app]);
      expect(toolCallData.hasEmbeds, isTrue);
      // It survives the trip from the compile isolate.
      expect(
        CompiledMarkdownToolCallData.fromMap(toolCallData.toMap()),
        toolCallData,
      );
    });

    test('compiles semantic tool call detail payloads', () {
      final document = compilePreparedMarkdownSync(
        [
          '<details type="tool_calls" done="true" name="search" '
              'arguments="{&quot;q&quot;:&quot;cats&quot;}" '
              'result="&quot;done&quot;" '
              'embeds="[&quot;https://example.com/embed&quot;]" '
              'files="[{&quot;type&quot;:&quot;image&quot;,&quot;url&quot;:&quot;https://example.com/cat.png&quot;}]">',
          '</details>',
        ].join('\n'),
      );

      final detailsElement = document.nodes.first as CompiledMarkdownElement;
      final detailsData = detailsElement.detailsData;
      expect(detailsData, isNotNull);
      expect(detailsData!.kind, CompiledMarkdownDetailsKind.toolCall);
      expect(detailsData.name, 'search');
      expect(detailsData.bodyMarkdown, isEmpty);
      expect(detailsData.toolCallData, isNotNull);

      final toolCallData = detailsData.toolCallData!;
      expect(toolCallData.argumentEntries, hasLength(1));
      expect(toolCallData.argumentEntries.single.label, 'q');
      expect(toolCallData.argumentEntries.single.value, 'cats');
      expect(toolCallData.resultDisplayText, 'done');
      expect(toolCallData.embedSources, <String>['https://example.com/embed']);
      expect(toolCallData.imageUrls, <String>['https://example.com/cat.png']);

      final detailsBlock =
          document.blocks.first as CompiledMarkdownDetailsBlock;
      expect(detailsBlock.detailsData, detailsData);
      expect(detailsBlock.toolCallData, toolCallData);
    });

    test('names a tool call by its title as written, quotes and all', () {
      // As the core writes a sub-agent's title into the attribute.
      final document = compilePreparedMarkdownSync(
        [
          '<details type="tool_calls" done="true" '
              'name="Read &quot;the&quot; log &amp; notes" name_is_title="true" '
              'arguments="{}" result="&quot;done&quot;">',
          '</details>',
        ].join('\n'),
      );

      final details = document.nodes.first as CompiledMarkdownElement;
      expect(details.detailsData!.name, 'Read "the" log & notes');
    });

    test('keeps Open WebUI file paths among tool call images', () {
      final document = compilePreparedMarkdownSync(
        [
          '<details type="tool_calls" done="true" name="qr" '
              'arguments="{}" result="&quot;done&quot;" '
              'files="[{&quot;type&quot;:&quot;image&quot;,&quot;url&quot;:&quot;/api/v1/files/a/content&quot;},'
              '&quot;/api/v1/files/b/content&quot;,&quot;/etc/passwd&quot;]">',
          '</details>',
        ].join('\n'),
      );

      final detailsElement = document.nodes.first as CompiledMarkdownElement;
      expect(detailsElement.detailsData!.toolCallData!.imageUrls, <String>[
        '/api/v1/files/a/content',
        '/api/v1/files/b/content',
      ]);
    });

    test('tool error results survive worker serialization', () {
      for (final entry in <(Object, bool)>[
        ('Error: request failed', true),
        ('Exception: offline', true),
        ('Traceback (most recent call last)', true),
        ('HTTP error! 500', true),
        (
          {
            'error': {'message': 'offline'},
          },
          true,
        ),
        ({'status': 'failed'}, true),
        ({'ok': false, 'message': 'offline'}, true),
        (
          [
            {'type': 'text', 'text': 'Error: offline'},
          ],
          true,
        ),
        ({'error': '', 'ok': true}, false),
        ({'ok': false, 'message': ''}, false),
        ('ordinary result', false),
      ]) {
        final value = jsonEncode(entry.$1)
            .replaceAll('&', '&amp;')
            .replaceAll('"', '&quot;');
        final compiled = compilePreparedMarkdownSync(
          '<details type="tool_calls" name="fetch" status="completed" '
          'done="true" result="$value"><summary>Tool Executed</summary></details>',
        );
        final restored = CompiledMarkdownDocument.fromMap(compiled.toMap());
        final block = restored.blocks.single as CompiledMarkdownDetailsBlock;
        expect(block.toolCallData!.isError, entry.$2, reason: '${entry.$1}');
      }
    });

    // Open WebUI shows a function_call_output as the text of its parts
    // (getToolResultText), not as the JSON of the part list (issue #677).
    test('shows a text-part tool result as its joined text', () {
      String escapeAttribute(String value) => value
          .replaceAll('&', '&amp;')
          .replaceAll('"', '&quot;')
          .replaceAll('<', '&lt;')
          .replaceAll('>', '&gt;');
      CompiledMarkdownToolCallData compileResult(
        Object result, {
        bool structured = false,
      }) {
        final document = compilePreparedMarkdownSync(
          [
            '<details type="tool_calls" done="true" name="fetch" '
                '${structured ? 'status="completed" ' : ''}'
                'result="${escapeAttribute(jsonEncode(result))}">',
            '<summary>Tool Executed</summary>',
            '</details>',
          ].join('\n'),
        );
        final details = document.nodes.first as CompiledMarkdownElement;
        return details.detailsData!.toolCallData!;
      }

      final parts = compileResult([
        {'type': 'input_text', 'text': 'line one\n<b>line</b> two'},
        {'type': 'input_image', 'image_url': 'https://example.com/a.png'},
        {'text': ' and '},
        {'type': 'provider_text', 'text': 'more'},
      ]);
      expect(parts.resultCode, isEmpty);
      expect(parts.resultDisplayText, 'line one\n<b>line</b> two and more');

      final mixed = compileResult([
        {'type': 'input_text', 'text': 'a'},
        {'title': 'not a content part'},
      ]);
      expect(mixed.resultDisplayText, isEmpty);
      expect(mixed.resultCode, contains('"title": "not a content part"'));

      final imagesOnly = compileResult([
        {'type': 'input_image', 'image_url': 'https://example.com/a.png'},
      ]);
      expect(imagesOnly.resultCode, contains('input_image'));

      final structured = compileResult([
        {'type': 'input_image', 'image_url': 'https://example.com/a.png'},
        {'type': 'provider_metadata'},
        {'text': 'visible'},
      ], structured: true);
      expect(structured.resultCode, isEmpty);
      expect(structured.resultDisplayText, 'visible');

      final structuredImages = compileResult([
        {'type': 'input_image', 'image_url': 'https://example.com/a.png'},
      ], structured: true);
      expect(structuredImages.resultCode, isEmpty);
      expect(structuredImages.resultDisplayText, isEmpty);
    });

    // Issue #677: JSON-escaped tool text looks like LaTeX delimiters. Block
    // extraction inserted blank lines into the opening tag, so the whole tool
    // call rendered as a raw wall.
    test('keeps LaTeX extraction out of details attributes', () {
      const resultText = r'Solve \[x^2\] then $$y$$ and \(z\).';
      final attribute = jsonEncode(resultText)
          .replaceAll('&', '&amp;')
          .replaceAll('"', '&quot;');
      final document = compilePreparedMarkdownSync(
        [
          'Math \\[a+b\\] stays math.',
          '',
          '<details type="tool_calls" done="true" name="fetch" '
              'result="$attribute">',
          '<summary>Tool Executed</summary>',
          '</details>',
        ].join('\n'),
      );

      final details = document.nodes
          .whereType<CompiledMarkdownElement>()
          .singleWhere((node) => node.tag == 'details');
      expect(details.detailsData!.toolCallData!.resultDisplayText, resultText);
      expect(document.blockLatexExpressions.values, ['a+b']);
    });

    test('stores details bodies as lazy markdown payloads', () {
      final document = compilePreparedMarkdownSync(
        [
          '<details type="reasoning" done="false">',
          '<summary>Thinking…</summary>',
          'First step',
          'Second step',
          '</details>',
        ].join('\n'),
      );

      final detailsElement = document.nodes.first as CompiledMarkdownElement;
      final detailsData = detailsElement.detailsData;
      expect(detailsData, isNotNull);
      expect(detailsData!.summaryText, 'Thinking…');
      expect(detailsData.bodyMarkdown, 'First step\n\nSecond step');

      final detailsBlock =
          document.blocks.first as CompiledMarkdownDetailsBlock;
      expect(detailsBlock.bodyMarkdown, 'First step\n\nSecond step');
    });
  });

  test('compilePrepared uses the async compiler backend', () async {
    final service = MarkdownCompileService(workerManager: WorkerManager());
    addTearDown(service.dispose);

    final document = await service.compilePrepared(
      'Async **compile** keeps inline formatting.',
    );

    expect(document.renderTier, MarkdownRenderTier.richText);
    expect(
      document.normalizedContent,
      'Async **compile** keeps inline formatting.',
    );
    expect(document.nodes, hasLength(1));
  });

  test(
    'prepareContent uses the async prepare backend for long streaming text',
    () async {
      MarkdownPrepareExecutionPath? executionPath;
      final service = MarkdownCompileService(
        workerManager: WorkerManager(),
        debugOnPrepareExecution: (path) => executionPath = path,
      );
      addTearDown(service.dispose);

      final longPrefix = List<String>.filled(220, 'stream chunk').join(' ');
      final content = [
        longPrefix,
        '<details type="tool_calls" name="search">',
        '<summary>Tool Executed</summary>',
        '{"q":"cats"}',
      ].join('\n\n');

      expect(
        service.shouldPrepareSynchronously(content, widgetTest: false),
        isFalse,
      );

      final prepared = await service.prepareContent(
        content,
        streaming: true,
        allowSynchronous: true,
        widgetTest: false,
      );

      expect(prepared, contains(longPrefix));
      expect(prepared, isNot(contains('<details type="tool_calls"')));
      expect(
        prepared,
        equals(prepareMarkdownContent(content, streaming: true)),
      );
      expect(executionPath, MarkdownPrepareExecutionPath.asyncBackend);
    },
  );

  test(
    'prepareStreamingContent retains a prepared prefix in the isolate',
    () async {
      final patches = <MarkdownPreparationPatch>[];
      final service = MarkdownCompileService(
        workerManager: WorkerManager(),
        debugOnPreparationPatch: patches.add,
      );
      addTearDown(service.dispose);
      var prepared = const PreparedMarkdownText.empty();

      final first = await service.prepareStreamingContent(
        const MarkdownPreparationRequest(
          sessionId: 'message-1',
          revision: 1,
          expectedBaseRevision: 0,
          content: 'First paragraph.\n\nSecond',
          streaming: true,
          collectMetrics: true,
          verifyParity: true,
        ),
      );
      prepared = prepared.applyPatch(first);
      final second = await service.prepareStreamingContent(
        const MarkdownPreparationRequest(
          sessionId: 'message-1',
          revision: 2,
          expectedBaseRevision: 1,
          content: 'First paragraph.\n\nSecond grows 物語',
          streaming: true,
          collectMetrics: true,
          verifyParity: true,
        ),
      );
      prepared = prepared.applyPatch(second);

      expect(first.mode, MarkdownPreparationMode.full);
      expect(second.mode, MarkdownPreparationMode.incremental);
      expect(
        second.metrics.processedCharacters,
        lessThan(second.metrics.inputCharacters),
      );
      expect(
        second.metrics.inputUtf8Bytes,
        greaterThan(second.metrics.inputCharacters),
      );
      expect(patches, hasLength(2));
      expect(
        prepared.materialize(),
        prepareMarkdownContent(
          'First paragraph.\n\nSecond grows 物語',
          streaming: true,
        ),
      );

      await service.releaseStreamingPreparationSession('message-1');
      final reset = await service.prepareStreamingContent(
        const MarkdownPreparationRequest(
          sessionId: 'message-1',
          revision: 3,
          expectedBaseRevision: 2,
          content: 'First paragraph.\n\nAfter release',
          streaming: true,
          collectMetrics: false,
          verifyParity: true,
        ),
      );
      expect(reset.mode, MarkdownPreparationMode.resetFull);
      expect(reset.fallbackReason, 'missingSession');
    },
  );

  test('prepareContent falls back to sync when the async prepare backend fails', () async {
    MarkdownPrepareExecutionPath? executionPath;
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      debugOnPrepareExecution: (path) => executionPath = path,
      debugPrepareContentOverride: (content, streaming) async {
        throw StateError(
          'prepare backend failed: streaming=$streaming length=${content.length}',
        );
      },
    );
    addTearDown(service.dispose);

    final longPrefix = List<String>.filled(220, 'stream chunk').join(' ');
    final content = [
      longPrefix,
      '<details type="tool_calls" name="search">',
      '<summary>Tool Executed</summary>',
      '{"q":"cats"}',
    ].join('\n\n');

    expect(
      service.shouldPrepareSynchronously(content, widgetTest: false),
      isFalse,
    );

    final prepared = await service.prepareContent(
      content,
      streaming: true,
      allowSynchronous: true,
      widgetTest: false,
    );

    expect(prepared, equals(prepareMarkdownContent(content, streaming: true)));
    expect(executionPath, MarkdownPrepareExecutionPath.fallbackSync);
  });

  test(
    'compilePreparedBatch preserves order and dedupes cache entries',
    () async {
      final service = MarkdownCompileService(workerManager: WorkerManager());
      addTearDown(service.dispose);

      final documents = await service.compilePreparedBatch(
        const <String>['First **entry**', 'Second entry', 'First **entry**'],
        allowSynchronous: true,
        widgetTest: true,
      );

      expect(documents, hasLength(3));
      expect(documents[0].normalizedContent, 'First **entry**');
      expect(documents[1].normalizedContent, 'Second entry');
      expect(documents[2].normalizedContent, 'First **entry**');
      expect(identical(documents[0], documents[2]), isTrue);
      expect(debugCompiledMarkdownCacheSize(), 2);
    },
  );

  test('prewarmPrepared batches uncached markdown slices', () async {
    final service = _RecordingBatchMarkdownCompileService();
    addTearDown(service.dispose);

    service.compilePreparedSynchronously('cached entry');
    service.prewarmPrepared(const <String>[
      'cached entry',
      'first fresh entry',
      '',
      'second fresh entry',
      'first fresh entry',
    ]);

    await Future<void>.delayed(Duration.zero);

    check(service.batchCalls).deepEquals(<List<String>>[
      <String>['first fresh entry', 'second fresh entry'],
    ]);
  });

  test(
    'prewarmContents prepares raw slices before batch compilation',
    () async {
      final service = _RecordingBatchMarkdownCompileService();
      addTearDown(service.dispose);

      const rawInputs = <String>['first **raw**\r\nentry', 'second raw\rentry'];
      final preparedInputs = rawInputs
          .map((value) => prepareMarkdownContent(value, streaming: false))
          .toList(growable: false);
      await service.prewarmContents(rawInputs, streaming: false);

      check(service.preparedInputs).deepEquals(rawInputs);
      check(service.synchronousPreparationInputs).deepEquals([false, false]);
      check(service.batchCalls).deepEquals(<List<String>>[preparedInputs]);
      check(service.events).deepEquals(<String>[
        for (final input in rawInputs) 'prepare:$input',
        'compile:${preparedInputs.join('|')}',
      ]);
    },
  );

  test('widget-test prewarming keeps batch compilation synchronous', () async {
    final service = _RecordingBatchMarkdownCompileService();
    addTearDown(service.dispose);

    await service.prewarmContents(
      const <String>['widget-test markdown'],
      streaming: false,
      widgetTest: true,
    );

    check(service.synchronousBatchInputs).deepEquals([true]);
    check(service.widgetTestBatchInputs).deepEquals([true]);
  });

  test('prewarmContents bounds preparation batches', () async {
    final service = _RecordingBatchMarkdownCompileService();
    addTearDown(service.dispose);
    final contents = List<String>.generate(
      17,
      (index) => 'bounded prewarm entry $index',
    );

    await service.prewarmContents(contents, streaming: false);
    await Future<void>.delayed(Duration.zero);

    check(service.preparedInputs).deepEquals(contents);
    check(service.batchCalls.map((batch) => batch.length))
        .deepEquals([8, 8, 1]);
  });

  test('prewarmContents yields before admitting the next raw batch', () async {
    final firstPreparationStarted = Completer<void>();
    final releaseFirstPreparation = Completer<void>();
    var preparationCalls = 0;
    var admittedInputs = 0;
    final service = MarkdownCompileService(
      workerManager: WorkerManager(),
      debugPrepareContentOverride: (content, streaming) async {
        preparationCalls++;
        if (preparationCalls == 1) {
          firstPreparationStarted.complete();
          await releaseFirstPreparation.future;
        }
        return content;
      },
    );
    addTearDown(service.dispose);
    addTearDown(() {
      if (!releaseFirstPreparation.isCompleted) {
        releaseFirstPreparation.complete();
      }
    });

    Iterable<String> lazyInputs() sync* {
      for (var index = 0; index < 17; index++) {
        admittedInputs++;
        yield 'lazy prewarm entry $index';
      }
    }

    final prewarm = service.prewarmContents(lazyInputs(), streaming: false);
    await firstPreparationStarted.future;

    check(admittedInputs).equals(8);
    releaseFirstPreparation.complete();
    await prewarm;
    check(admittedInputs).equals(17);
  });

  test(
    'prewarmContents waits for each compiled batch before admitting more',
    () async {
      final service = _GatedBatchMarkdownCompileService();
      addTearDown(service.dispose);
      addTearDown(() {
        if (!service.releaseFirstCompile.isCompleted) {
          service.releaseFirstCompile.complete();
        }
      });
      var admittedInputs = 0;

      Iterable<String> lazyInputs() sync* {
        for (var index = 0; index < 17; index++) {
          admittedInputs += 1;
          yield 'compile-gated prewarm entry $index';
        }
      }

      final prewarm = service.prewarmContents(lazyInputs(), streaming: false);
      await service.firstCompileStarted.future;

      check(admittedInputs).equals(8);
      check(service.compileCalls).equals(1);
      service.releaseFirstCompile.complete();
      await prewarm;

      check(admittedInputs).equals(17);
      check(service.compileCalls).equals(3);
    },
  );
}
